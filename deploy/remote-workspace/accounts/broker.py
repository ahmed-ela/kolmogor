"""Local, fixed-operation broker. The account service cannot supply commands or Kubernetes manifests."""
import base64
from contextlib import contextmanager
import select
from concurrent.futures import ThreadPoolExecutor
import pwd
import json
import os
from pathlib import Path
import re
import shlex
import socket
import socketserver
import struct
import subprocess
import sys
import threading
import time
from urllib.parse import parse_qs, urlsplit

ROOT = Path(__file__).resolve().parent
# The systemd service runs Python in isolated mode. Load siblings exclusively
# from the same root-owned install directory as this broker.
sys.path.insert(0, str(ROOT))
import tool_runner
K3S = shlex.split(os.environ.get("KUBECTL_CMD", "/usr/local/bin/k3s kubectl"))
WORKSPACE = ROOT.parent / "k3s" / "workspace"
STATE = Path(os.environ.get("STATE_DIRECTORY", "/var/lib/kolmogor-broker"))
SOCKET = Path(os.environ.get("BROKER_SOCKET", "/run/kolmogor-broker/accounts.sock"))
NAMESPACE = re.compile(r"kolmogor-ws-u-[0-9a-f]{40}")
DEPLOYMENTS = {"codex": "cli", "claude": "claude", "antigravity": "antigravity"}
LOGIN_COMMANDS = {
    "codex": ["codex", "login", "--device-auth"],
    "claude": ["claude", "auth", "login", "--claudeai"],
    "antigravity": ["antigravity-login"],
}
READY_MARKER = "ready-chat-stream-v1"
catalog_status = {}
MAX_WORKSPACES = int(os.environ.get("MAX_WORKSPACES", "4"))
LOCK = threading.RLock()
POOL = ThreadPoolExecutor(max_workers=4)
preparing = {}
logins = {}
starting = set()
# The same page selection runs in the workspace and in the browser regression tests.
BROWSER = (ROOT / "browser-account.cjs").read_text() + """
const pw = require(require.resolve('playwright', {paths: ['/opt/workspace-tools']}));
(async () => {
  const browser = await pw.chromium.connectOverCDP('http://127.0.0.1:9222');
  try {
    const context = browser.contexts()[0];
    if (process.argv[1] === 'authorize') {
      const url = JSON.parse(require('node:fs').readFileSync(0, 'utf8'));
      const page = context.pages().find(p => p.url() === url) ?? await context.newPage();
      if (page.url() !== url) await page.goto(url, {waitUntil:'commit', timeout:15000});
      await page.bringToFront();
    } else {
      console.log(JSON.stringify(await workspaceAccount(context, process.argv[1])));
    }
  } finally {
    await browser.close();
  }
})().catch(() => process.exit(1));
"""
RFB = """
const s=require('node:net').connect(5900,'127.0.0.1');
s.on('error',()=>process.exit(1));s.on('close',()=>process.exit());
process.stdin.pipe(s).pipe(process.stdout);
"""


def run(args, *, data=None, check=True, timeout=25):
    return subprocess.run(args, input=data, text=True, stdout=subprocess.PIPE,
                          stderr=subprocess.DEVNULL, check=check, timeout=timeout)


def kubectl(ns, *args):
    return K3S + ["-n", ns, *args]


def container(ns, provider, *args, interactive=False):
    name = DEPLOYMENTS.get(provider, "browser")
    return kubectl(ns, "exec", *(["-i"] if interactive else []),
                   "deployment/" + name, "-c", name, "--", *args)


def prepare(ns):
    # Allocation files are created before provisioning, survive restart, and bound capacity.
    current = run(K3S + ["get", "namespace", ns, "--ignore-not-found", "-o", "name"]).stdout.strip()
    if not current:
        run(K3S + ["create", "namespace", ns])
    run(kubectl(ns, "apply", "-f", str(ROOT / "limits.yaml")))
    run([str(WORKSPACE), ns, "provision"], timeout=240)
    (STATE / ns / READY_MARKER).touch()


def allocation(ns, ensure=False):
    directory = STATE / ns
    with LOCK:
        if not directory.exists():
            if not ensure:
                raise ValueError("Workspace is not allocated.")
            if sum(p.is_dir() and NAMESPACE.fullmatch(p.name) is not None for p in STATE.iterdir()) >= MAX_WORKSPACES:
                raise ValueError("This server has reached its workspace capacity.")
            directory.mkdir(mode=0o700)
        if (directory / READY_MARKER).is_file():
            return True
        if ensure:
            future = preparing.get(ns)
            if future and future.done():
                del preparing[ns]
                future.result()  # Surface a failed attempt before allowing the next retry.
            if ns not in preparing:
                preparing[ns] = POOL.submit(prepare, ns)
        return False


def provider_state(ns, provider):
    replicas = run(kubectl(ns, "get", "deployment", DEPLOYMENTS[provider], "-o", "jsonpath={.status.readyReplicas}")).stdout
    if replicas != "1":
        return False
    if provider == "antigravity":
        # agy models checks the live account catalog. Avoid a Google request on every UI refresh.
        with LOCK:
            until, signed = catalog_status.get(ns, (0, False))
        if time.monotonic() < until:
            return signed
        signed = run(container(ns, provider, "antigravity-login", "status"), check=False).returncode == 0
        with LOCK:
            catalog_status[ns] = (time.monotonic() + (90 if signed else 5), signed)
        return signed
    if provider == "codex":
        proc = subprocess.run(container(ns, provider, "codex", "login", "status"), capture_output=True, text=True, timeout=15)
        return proc.returncode == 0 and "logged in" in (proc.stdout + proc.stderr).lower()
    proc = run(container(ns, provider, "claude", "auth", "status", "--json"), check=False, timeout=15)
    try:
        return proc.returncode == 0 and json.loads(proc.stdout).get("loggedIn") is True
    except (ValueError, AttributeError):
        return False


def browser_account(ns, action):
    proc = run(container(ns, "chrome", "node", "-e", BROWSER, action))
    return json.loads(proc.stdout) is True


def viewer(ns):
    secret = run(kubectl(ns, "get", "secret", "browser-viewer", "-o", "jsonpath={.data.password}")).stdout
    return {"password": base64.b64decode(secret).decode()}


def sign_in_details(provider, output):
    output = re.sub(r"\x1b\[[0-9;?]*[ -/]*[@-~]", "", output)
    endpoints = {
        "codex": {("auth.openai.com", "/codex/device"), ("chatgpt.com", "/codex/device")},
        "claude": {("claude.ai", "/oauth/authorize")},
        "antigravity": {("accounts.google.com", "/o/oauth2/auth")},
    }
    url = None
    for candidate in re.findall(r"(https://[^\s<>\x00-\x1f]+)(?=\s)", output):
        try:
            target = urlsplit(candidate)
            allowed = (target.hostname, target.path) in endpoints[provider]
            if provider == "antigravity" and allowed:
                params = parse_qs(target.query)
                allowed = (params.get("client_id") == ["1071006060591-tmhssin2h21lcre235vtolojh4g403ep.apps.googleusercontent.com"]
                           and params.get("redirect_uri") == ["https://antigravity.google/oauth-callback"]
                           and params.get("code_challenge_method") == ["S256"]
                           and params.get("response_type") == ["code"]
                           and len(params.get("code_challenge", [])) == len(params.get("state", [])) == 1)
            if allowed and target.username is None and target.password is None and target.port in (None, 443):
                url = candidate
                break
        except ValueError:
            continue
    if not url:
        return {"message": "Waiting for the provider’s sign-in page…"}
    if provider == "antigravity":
        return {"url": url, "acceptsCode": True, "message": "Sign in to Antigravity with Google and enter the code from its confirmation page."}
    if provider == "claude":
        return {"url": url, "acceptsCode": True, "message": "Open Claude, approve this connection, and enter the code Claude gives you."}
    match = re.search(r"(?<![A-Za-z0-9])([A-Z0-9]{4,6}-[A-Z0-9]{4,6})(?![A-Za-z0-9])", output)
    if not match:
        return {"message": "Waiting for the Codex device code…"}
    return {"url": url, "userCode": match[1], "message": f"Open the Codex device page and enter {match[1]}."}


class Login:
    def __init__(self, ns, provider):
        self.provider = provider
        self.output = b""
        self.lock = threading.Lock()
        self.written = False
        args = LOGIN_COMMANDS[provider]
        self.proc = subprocess.Popen(container(ns, provider, *args, interactive=True), stdin=subprocess.PIPE,
                                     stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
        self.expire = threading.Timer(600, self.stop)
        self.expire.daemon = True
        self.expire.start()
        threading.Thread(target=self.read, daemon=True).start()

    def stop(self):
        if self.proc.poll() is None:
            self.proc.kill()

    def read(self):
        try:
            while chunk := self.proc.stdout.read1(4096):
                with self.lock:
                    self.output = (self.output + chunk)[-16_384:]
        finally:
            self.proc.wait()
            self.proc.stdout.close()
            self.proc.stdin.close()
            self.expire.cancel()
            with self.lock:
                self.output = b""

    def details(self):
        with self.lock:
            return sign_in_details(self.provider, self.output.decode(errors="replace"))

    def code(self, value):
        if self.provider not in ("claude", "antigravity") or not isinstance(value, str) or not re.fullmatch(r"[A-Za-z0-9._~#/+=%-]{8,2048}", value):
            raise ValueError("Invalid authorization code.")
        with self.lock:
            if self.written or self.proc.poll() is not None:
                raise ValueError("Start a new sign-in.")
            self.proc.stdin.write(value.encode() + b"\n")
            self.proc.stdin.flush()
            self.written = True


CHAT_WORKER = (ROOT / "codex-chat.cjs").read_text()
CLAUDE_WORKER = (ROOT / "claude-chat.cjs").read_text()
GEMINI_WORKER = (ROOT / "gemini-chat.cjs").read_text()
THREAD_ID = re.compile(r"[a-f0-9]{8}-(?:[a-f0-9]{4}-){3}[a-f0-9]{12}")


def gemini_models(ns):
    proc = run(container(ns, "antigravity", "agy", "models"), check=False, timeout=15)
    if proc.returncode:
        return {"models": [], "status": "disconnected"}
    models = {}
    for line in proc.stdout.splitlines():
        slug, _, name = line.partition("\t")
        if re.fullmatch(r"gemini-[a-z0-9][a-z0-9.-]{0,110}", slug) and name.strip():
            models[slug] = {"id": "gemini/" + slug, "name": name.strip()[:120]}
    return {"models": list(models.values())}


TURN_INPUT = ("const workspaceMcpSource = " + json.dumps((ROOT / "workspace-mcp.cjs").read_text()) + ";\n" +
              (ROOT / "turn-input.cjs").read_text())


@contextmanager
def watch_chat_peer(peer, proc, native=False, on_tool_result=None):
    # Only the account service owns this socket. Closing an iPhone's SSE stream
    # does not touch it. Wake the watcher on normal completion as well.
    if peer is None:
        yield
        return
    done, wake = socket.socketpair()
    def watch():
        buffered = bytearray()
        try:
            while True:
                readable, _, _ = select.select([peer, done], [], [])
                if done in readable:
                    return
                chunk = peer.recv(8192) if native else b""
                if not chunk:
                    break
                buffered.extend(chunk)
                if len(buffered) > 131072:
                    break
                while b"\n" in buffered:
                    line, _, rest = buffered.partition(b"\n")
                    buffered = bytearray(rest)
                    frame = json.loads(line)
                    if not isinstance(frame, dict) or set(frame) != {"id", "toolResult"} or not THREAD_ID.fullmatch(str(frame["id"])):
                        raise ValueError("Unexpected native continuation")
                    if on_tool_result is not None:
                        on_tool_result()
                    proc.stdin.write(line + b"\n")
                    proc.stdin.flush()
        except (ValueError, OSError):
            pass
        try:
            proc.stdin.write(b"pause\n")
            proc.stdin.flush()
        except (ValueError, OSError):
            pass
    with done, wake:
        watcher = threading.Thread(target=watch, daemon=True)
        watcher.start()
        try:
            yield
        finally:
            wake.sendall(b"x")
            watcher.join()


ALLOWED_IMAGE_MIMES = {"image/jpeg", "image/png", "image/webp", "image/gif"}
MAX_TURN_IMAGES = 4
MAX_IMAGE_BINARY_BYTES = 1024 * 1024
MAX_TURN_IMAGES_TOTAL_BYTES = 4 * 1024 * 1024
MAX_CHAT_ENVELOPE_BYTES = 8 * 1024 * 1024


def _matches_image_magic(mime_type, raw):
    if mime_type == "image/jpeg":
        return len(raw) >= 3 and raw[:3] == b"\xff\xd8\xff"
    if mime_type == "image/png":
        return len(raw) >= 8 and raw[:8] == b"\x89PNG\r\n\x1a\n"
    if mime_type == "image/gif":
        return len(raw) >= 6 and raw[:6] in (b"GIF87a", b"GIF89a")
    if mime_type == "image/webp":
        return len(raw) >= 12 and raw[:4] == b"RIFF" and raw[8:12] == b"WEBP"
    return False


def validate_turn_images(images):
    if not isinstance(images, list) or not (1 <= len(images) <= MAX_TURN_IMAGES):
        raise ValueError("Invalid chat images.")
    total_bytes = 0
    cleaned = []
    for item in images:
        if not isinstance(item, dict) or not (set(item) <= {"id", "mimeType", "data", "filename"}):
            raise ValueError("Invalid chat image.")
        img_id = item.get("id")
        mime_type = item.get("mimeType")
        data = item.get("data")
        filename = item.get("filename", "")
        if (not isinstance(img_id, str) or not THREAD_ID.fullmatch(img_id)
                or not isinstance(mime_type, str) or mime_type not in ALLOWED_IMAGE_MIMES
                or not isinstance(data, str) or not data
                or len(data) > ((MAX_IMAGE_BINARY_BYTES * 4) // 3) + 4
                or not isinstance(filename, str) or len(filename.encode()) > 128):
            raise ValueError("Invalid chat image.")
        try:
            raw = base64.b64decode(data, validate=True)
        except Exception as exc:
            raise ValueError("Invalid chat image encoding.") from exc
        if not (1 <= len(raw) <= MAX_IMAGE_BINARY_BYTES) or not _matches_image_magic(mime_type, raw):
            raise ValueError("Invalid chat image payload.")
        total_bytes += len(raw)
        if total_bytes > MAX_TURN_IMAGES_TOTAL_BYTES:
            raise ValueError("Chat images exceed size limit.")
        safe_name = re.sub(r"[^A-Za-z0-9._ -]", "_", os.path.basename(filename)).strip()[:80]
        cleaned.append({"id": img_id, "mimeType": mime_type, "data": data, "filename": safe_name or "image"})
    return cleaned


def chat_reply(ns, turn, on_delta, peer=None):
    fields = {"thread", "prompt", "images", "model", "context", "previousSignIn", "toolResult",
              "workspaceTools", "expectedEmail", "imessage", "contacts", "macosRunner"}
    if (not isinstance(turn, dict) or "thread" not in turn or not set(turn) <= fields
            or ("prompt" in turn) == ("toolResult" in turn)):
        raise ValueError("Invalid chat turn.")
    if "images" in turn and "toolResult" in turn:
        raise ValueError("Invalid chat turn.")
    if "model" in turn and (not isinstance(turn["model"], str) or
                            not re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9._:/-]{0,119}", turn["model"])):
        raise ValueError("Invalid chat model.")
    if "expectedEmail" in turn and (not isinstance(turn["expectedEmail"], str) or len(turn["expectedEmail"]) > 254):
        raise ValueError("Invalid provider identity.")
    thread, prompt = turn["thread"], turn.get("prompt")
    if thread is not None and (not isinstance(thread, str) or not THREAD_ID.fullmatch(thread)):
        raise ValueError("Invalid chat thread.")
    if "prompt" in turn and (not isinstance(prompt, str) or not prompt.strip() or len(prompt.encode()) > 8192):
        raise ValueError("Invalid chat message.")
    context = turn.get("context")
    if "context" in turn and (not isinstance(context, str) or len(context.encode()) > 32768 or thread is not None):
        raise ValueError("Invalid chat context.")
    if "toolResult" in turn:
        receipt = turn["toolResult"]
        if (thread is None or not isinstance(receipt, dict) or not isinstance(receipt.get("tool"), str)
                or type(receipt.get("ok")) is not bool or not isinstance(receipt.get("output"), str)
                or len(json.dumps(receipt, ensure_ascii=False).encode()) > 65536):
            raise ValueError("Invalid tool result.")
    if "previousSignIn" in turn:
        ref = turn["previousSignIn"]
        if (not isinstance(ref, dict) or set(ref) != {"tab", "url"} or not isinstance(ref["tab"], str)
                or not re.fullmatch(r"[0-9a-fA-F]{32}", ref["tab"]) or not isinstance(ref["url"], str)
                or len(ref["url"]) > 4096):
            raise ValueError("Invalid browser context.")
    model = turn.get("model", "")
    gemini = model.startswith("gemini/")
    claude = model.startswith("claude/")
    provider = "antigravity" if gemini else "claude" if claude else "codex"
    if not provider_state(ns, provider):
        return {"status": "disconnected"}
    turn = dict(turn)
    if "images" in turn:
        turn["images"] = validate_turn_images(turn["images"])
    if gemini or claude:
        turn["model"] = model.split("/",1)[1]
    tools_enabled = turn.pop("workspaceTools", False)
    imessage = turn.pop("imessage", False)
    contacts = turn.pop("contacts", False)
    macos_runner = turn.pop("macosRunner", False)
    if type(contacts) is not bool or (contacts and not imessage):
        raise ValueError("Invalid Contacts mode.")
    if type(imessage) is not bool or (imessage and not tools_enabled):
        raise ValueError("Invalid Messages mode.")
    if type(macos_runner) is not bool or (macos_runner and not tools_enabled):
        raise ValueError("Invalid macOS runner mode.")
    if type(tools_enabled) is not bool or (tools_enabled and not model):
        raise ValueError("Invalid tool mode.")
    native = claude and tools_enabled
    if native:
        if "toolResult" in turn:
            raise ValueError("Claude receipts belong to the active tool call.")
        turn["nativeTools"] = True
    if "toolResult" in turn:
        receipt = dict(turn.pop("toolResult"))
        if "image" in receipt:
            image = receipt.pop("image")
            if (receipt["tool"] != "browser_screenshot" or not receipt["ok"] or
                    not isinstance(image, str) or len(image) > 56000 or not re.fullmatch(r"/9j/[A-Za-z0-9+/]*={0,2}", image)):
                raise ValueError("Invalid screenshot receipt.")
            turn["image"] = image
        turn["prompt"] = json.dumps({"toolResult": receipt}, ensure_ascii=False)
    if "previousSignIn" in turn:
        metadata = {"previousSignIn": turn.pop("previousSignIn")}
        if context:
            metadata["history"] = json.loads(context)
        turn["context"] = json.dumps(metadata, ensure_ascii=False)
    if tools_enabled:
        dev_runner = tool_runner.dev_runner_enabled(ns, kubectl, run)
        turn["tools"] = {
            "imessage": imessage,
            "contacts": contacts,
            **({"devRunner": True} if dev_runner else {}),
            **({"macosRunner": True} if macos_runner else {}),
        }
    # User input is stdin data. Neither the executable nor its arguments come from the HTTP client.
    if peer is not None and select.select([peer], [], [], 0)[0]:
        return {"status": "paused"}
    worker = GEMINI_WORKER if gemini else CLAUDE_WORKER if claude else CHAT_WORKER
    cmd = container(ns, provider, "node", "-e", worker + "\n" + TURN_INPUT, "workspace-chat", interactive=True)
    with subprocess.Popen(cmd, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                          stderr=subprocess.DEVNULL) as proc:
        # Rolling per-step watchdog for native Claude turns (no total turn wall-clock cap):
        # resets on each delta, extends while a tool/approval is in flight, and resets when
        # the tool result arrives. Non-native workers already run one step per invocation.
        deadline_lock = threading.Lock()
        deadline_holder = [None]

        def reset_deadline(seconds):
            with deadline_lock:
                if deadline_holder[0] is not None:
                    deadline_holder[0].cancel()
                t = threading.Timer(seconds, proc.kill)
                t.daemon = True
                deadline_holder[0] = t
                t.start()

        def cancel_deadline():
            with deadline_lock:
                if deadline_holder[0] is not None:
                    deadline_holder[0].cancel()
                    deadline_holder[0] = None

        def forward_tool(request):
            if (not native or peer is None or not isinstance(request, dict) or
                    request.get("model") != turn["model"] or not THREAD_ID.fullmatch(str(request.get("id"))) or
                    not THREAD_ID.fullmatch(str(request.get("thread"))) or (thread and request["thread"] != thread) or
                    (turn.get("expectedEmail") and request.get("account") != turn["expectedEmail"])):
                raise ValueError("Invalid native request.")
            reset_deadline(960)
            frame = {"toolRequest": dict(request, model=model)}
            peer.sendall(json.dumps(frame).encode() + b"\n")

        def handle_delta(text):
            if native:
                reset_deadline(150)
            on_delta(text)

        reset_deadline(150 if native else 125)
        try:
            proc.stdin.write(json.dumps(turn).encode() + b"\n")
            proc.stdin.flush()
            with watch_chat_peer(peer, proc, native, on_tool_result=(lambda: reset_deadline(150)) if native else None):
                result = read_chat_frames(proc, handle_delta, forward_tool)
            if proc.wait() == 0 and isinstance(result, dict) and "status" in result:
                if native and result.get("status") == "action":
                    return {"status": "interrupted"}
                if (gemini or claude) and result.get("status") in ("completed", "action"):
                    if result.get("model") != turn["model"]:
                        return {"status": "interrupted"}
                    result["model"] = model
                return result
            return {"status": "interrupted"}
        finally:
            cancel_deadline()
            if proc.poll() is None:
                proc.kill()


def read_chat_frames(proc, on_delta, on_tool=None):
    result = None
    size = 0
    while line := proc.stdout.readline(640 * 1024 + 1):
        if len(line) > 640 * 1024 or not line.endswith(b"\n") or result is not None:
            raise ValueError("Invalid chat response.")
        frame = json.loads(line)
        if isinstance(frame, dict) and set(frame) == {"delta"} and isinstance(frame["delta"], str):
            size += len(frame["delta"].encode())
            if size > 98304:
                raise ValueError("Chat response too large.")
            on_delta(frame["delta"])
        elif isinstance(frame, dict) and set(frame) == {"toolRequest"} and on_tool and len(line) <= 65536:
            on_tool(frame["toolRequest"])
        else:
            result = frame
    return result


def dispatch(ns, action, provider=None, code=None, turn=None, on_delta=lambda _text: None, peer=None):
    if not isinstance(ns, str) or not NAMESPACE.fullmatch(ns):
        raise ValueError("Invalid workspace.")
    if (action == "switch" and provider not in ("codex", "claude")) or (action == "authorize" and provider not in DEPLOYMENTS):
        raise ValueError("Unknown workspace operation.")
    if action not in ("ensure", "status", "start", "switch", "code", "authorize", "display", "chat", "chat-models", "chat-usage", "identity", "tool", "browser-sign-in", "browser-sign-in-status", "browser-view-size", "saved-login-status", "saved-login-prepare", "saved-login-submit") or (
            action in ("start", "code") and provider not in (*DEPLOYMENTS, "chrome")):
        raise ValueError("Unknown workspace operation.")
    ready = allocation(ns, ensure=action == "ensure")
    if action == "browser-view-size":
        if (not ready or not isinstance(turn, dict) or set(turn) != {"view","width","height"} or
                not isinstance(turn["view"], str) or not re.fullmatch(r"[a-f0-9-]{36}",turn["view"]) or
                type(turn["width"]) is not int or not 240 <= turn["width"] <= 800 or
                type(turn["height"]) is not int or not 140 <= turn["height"] <= 900):
            return {"ready":False}
        resize = """const net=require('net');const c=net.connect('/tmp/kolmogor-size-'+process.argv[1]+'.sock');
c.setTimeout(1800,()=>c.destroy());c.on('error',()=>{});c.on('connect',()=>c.end(process.argv[2]));
c.on('data',b=>process.stdout.write(b));"""
        proc = run(container(ns,"chrome","node","-e",resize,turn["view"],str(turn["width"])+"x"+str(turn["height"])),timeout=5)
        return {"ready":proc.stdout == "1"}
    if action in ("saved-login-status", "saved-login-prepare", "saved-login-submit"):
        shape = {"tab", "url"}
        if action != "saved-login-status":
            shape.add("ticket")
        if action == "saved-login-submit":
            shape.update(("document", "account"))
        if not ready or not isinstance(turn, dict) or set(turn) != shape or any(not isinstance(v, str) for v in turn.values()):
            return {"ready": False}
        if (not re.fullmatch(r"[A-F0-9]{32}", turn["tab"]) or len(turn["url"]) > 2048
                or ("ticket" in turn and not re.fullmatch(r"[a-f0-9]{64}", turn["ticket"]))
                or ("document" in turn and not re.fullmatch(r"[A-F0-9]{32}", turn["document"]))
                or ("account" in turn and len(turn["account"]) > 254)):
            return {"ready": False}
        operation = {"saved-login-status": "inspect_saved_login", "saved-login-prepare": "prepare_saved_login",
                     "saved-login-submit": "submit_saved_login"}[action]
        proc = run(container(ns, "chrome", "node", "-e", tool_runner.BROWSER_RUNNER, interactive=True),
                   data=json.dumps({"tool":operation, **turn}), timeout=25)
        reply = json.loads(proc.stdout)
        return {"ready": reply.get("ok") is True, "status": reply.get("status")}
    if action in ("browser-sign-in", "browser-sign-in-status"):
        if not ready or not isinstance(turn, dict) or set(turn) != {"tab", "url"}:
            return {"ready": False}
        result = run(container(ns, "chrome", "node", "-e", tool_runner.BROWSER_RUNNER, interactive=True),
                     data=json.dumps({"tool": "inspect_sign_in" if action == "browser-sign-in-status" else "focus_sign_in", **turn}), timeout=25)
        receipt = json.loads(result.stdout)
        if action == "browser-sign-in-status":
            return {"ready": True, "status": receipt["status"]} if receipt.get("ok") and receipt.get("status") else {"ready": False}
        if not receipt.get("ok"):
            return {"ready": False}
        return {"ready": True, **viewer(ns), "inset":receipt.get("inset")}
    if action == "tool":
        if not ready:
            raise ValueError("Workspace is not ready.")
        return tool_runner.execute(ns,turn,kubectl=kubectl,run=run,container=container,status=lambda:dispatch(ns,"status"))
    if action == "chat-usage" and provider == "gemini":
        if not ready:
            return {}
        proc = run(container(ns, "antigravity", "agy", "-p", "/usage", "--output-format", "json"), check=False, timeout=20)
        if proc.returncode:
            return {}
        reply = json.loads(proc.stdout)
        command = reply.get("command") or {}
        if reply.get("status") == "SUCCESS" and reply.get("num_turns") == 0 and command.get("name") == "usage":
            return {"usage": {"groups": command.get("data", {}).get("groups", [])}}
        return {}
    if action in ("identity", "chat-usage") or (action == "chat-models" and provider == "claude"):
        if provider not in ("codex","claude") or not ready or not provider_state(ns,provider):
            return {"status":"disconnected","models":[]}
        worker = CLAUDE_WORKER if provider == "claude" else CHAT_WORKER
        op = {"identity": "account", "chat-usage": "usage", "chat-models": "models"}[action]
        proc = run(container(ns,provider,"node","-e",worker,interactive=True),data=json.dumps({"operation":op}))
        return json.loads(proc.stdout)
    if action == "chat-models":
        if provider == "gemini":
            return gemini_models(ns) if ready else {"models": [], "status": "capacity"}
        if provider not in (None, "codex"):
            raise ValueError("Unknown workspace operation.")
        if not ready or not provider_state(ns, "codex"):
            return {"models": [], "status": "disconnected" if ready else "capacity"}
        process = run(container(ns, "codex", "node", "-e", CHAT_WORKER, interactive=True),
                      data=json.dumps({"operation": "models"}))
        return json.loads(process.stdout)
    if action == "chat":
        return chat_reply(ns, turn, on_delta, peer) if ready else {"status": "capacity"}
    if action == "ensure" or not ready:
        return {"ready": ready}
    if action == "display":
        return None
    if action == "status":
        result = {}
        for p in DEPLOYMENTS:
            with LOCK:
                login = logins.get((ns, p))
                pending = (ns, p) in starting or login and login.proc.poll() is None
            result[p] = "pending" if pending else ("connected" if provider_state(ns, p) else "disconnected")
        result["chrome"] = "connected" if browser_account(ns, "status") else "ready"
        return {"ready": True, "providers": result}
    if provider == "chrome":
        if action != "start":
            raise ValueError("Use Chrome’s own sign-in page.")
        browser_account(ns, "start")
        return viewer(ns)
    key = (ns, provider)
    if action == "authorize":
        with LOCK:
            login = logins.get(key)
            url = login.details().get("url") if login and login.proc.poll() is None else None
        if not url:
            raise ValueError("Start a new sign-in.")
        run(container(ns, "chrome", "node", "-e", BROWSER, "authorize", interactive=True), data=json.dumps(url))
        return viewer(ns)
    with LOCK:
        login = logins.get(key)
        if action == "code":
            if not login:
                raise ValueError("Start a new sign-in.")
            login.code(code)
            return {"submitted": True}
        if login and login.proc.poll() is None:
            return login.details()
        if key in starting:
            return {"message": "Starting the workspace provider…"}
        starting.add(key)
    try:
        run([str(WORKSPACE), ns, "start", provider], timeout=140)
        if action != "switch" and provider_state(ns, provider):
            return {"connected": True}
        login = Login(ns, provider)
        with LOCK:
            logins[key] = login
        deadline = time.monotonic() + 6
        while time.monotonic() < deadline and login.proc.poll() is None:
            result = login.details()
            if result.get("url"):
                return result
            time.sleep(.15)
        if login.proc.poll() is not None:
            raise ValueError("The provider could not start sign-in.")
        return login.details()
    finally:
        with LOCK:
            starting.discard(key)


class Handler(socketserver.StreamRequestHandler):
    def handle(self):
        self.request.settimeout(12)
        try:
            # The broker's private chat envelope can include bounded history and up to 4 compressed images.
            line = self.rfile.readline(MAX_CHAT_ENVELOPE_BYTES + 1)
            if len(line) > MAX_CHAT_ENVELOPE_BYTES or not line.endswith(b"\n"):
                return
            msg = json.loads(line)
            if msg.get("action") == "tool" and len(line) > 32768:
                return
            if msg.get("action") not in ("chat","tool") and len(line) > 4096:
                return
            def delta(text):
                self.wfile.write(json.dumps({"delta": text}, ensure_ascii=False).encode() + b"\n")

            result = dispatch(msg.get("workspace"), msg.get("action"), msg.get("provider"),
                              msg.get("code"), msg.get("turn"), on_delta=delta, peer=self.request)
            if msg.get("action") == "display" and result is None:
                self.wfile.write(b'{"display":true}\n')
                layout = msg.get("turn")
                command = [RFB] if layout is None else [tool_runner.BROWSER_RUNNER, "mobile-display", json.dumps(layout)]
                subprocess.run(container(msg["workspace"], "chrome", "node", "-e", *command, interactive=True),
                               stdin=self.request, stdout=self.request, stderr=subprocess.DEVNULL, timeout=900)
                return
            self.wfile.write(json.dumps(result, ensure_ascii=False).encode() + b"\n")
        except ValueError as exc:
            # Only known, user-safe messages may cross this boundary.
            message = str(exc) if type(exc) is ValueError and str(exc) in SAFE_ERRORS else "Invalid workspace request."
            self.wfile.write(json.dumps({"error": message}).encode() + b"\n")
        except (OSError, subprocess.SubprocessError, TypeError, AttributeError):
            self.wfile.write(b'{"error":"The workspace service is unavailable."}\n')


SAFE_ERRORS = {"This server has reached its workspace capacity.", "Start a new sign-in.",
               "Invalid authorization code.", "The provider could not start sign-in."}


class Server(socketserver.ThreadingUnixStreamServer):
    daemon_threads = True
    gate = threading.BoundedSemaphore(24)

    def verify_request(self, request, client_address):
        # The socket path alone is insufficient to identify its caller.
        credentials = request.getsockopt(socket.SOL_SOCKET, socket.SO_PEERCRED, struct.calcsize("3i"))
        _pid, uid, _gid = struct.unpack("3i", credentials)
        return uid == self.account_uid

    def process_request(self, request, client_address):
        if not self.gate.acquire(blocking=False):
            request.close()
            return
        super().process_request(request, client_address)

    def process_request_thread(self, request, client_address):
        try:
            super().process_request_thread(request, client_address)
        finally:
            self.gate.release()


if __name__ == "__main__":
    os.umask(0o077)
    SOCKET.parent.mkdir(parents=True, exist_ok=True)
    SOCKET.unlink(missing_ok=True)
    with Server(str(SOCKET), Handler) as server:
        peer_uid_env = os.environ.get("BROKER_PEER_UID")
        if peer_uid_env is not None:
            server.account_uid = int(peer_uid_env)
            os.chmod(SOCKET, 0o600)
        else:
            account = pwd.getpwnam("kolmogor-accounts")
            server.account_uid = account.pw_uid
            os.chown(SOCKET, account.pw_uid, account.pw_gid)
            os.chmod(SOCKET, 0o600)
        server.serve_forever()
