#!/usr/bin/env python3
"""Outbound-polling macOS dev VM runner for Kolmogor remote workspaces.

Runs inside a cloned, per-owner Tart macOS VM (never with inbound ports).
Long-polls POST /api/devices/macos-runner/poll using a per-owner bearer token,
executes each command in $KOLMOGOR_MACOS_WORKSPACE (default ~/dev) with a
process-group timeout and periodic heartbeats, and posts bounded output back
to /api/devices/macos-runner/receipt.
"""
from __future__ import annotations

import json
import os
import platform
import signal
import socket
import subprocess
import sys
import threading
import time
import urllib.error
import urllib.request
from pathlib import Path

MAX_OUTPUT_BYTES = 64_000
HEARTBEAT_INTERVAL_S = 20
POLL_HTTP_TIMEOUT_S = 30
MAX_BACKOFF_S = 30


def truncate_utf8(raw: bytes, max_bytes: int = MAX_OUTPUT_BYTES) -> str:
    if len(raw) <= max_bytes:
        return raw.decode("utf-8", errors="replace")
    note = b"\n... [output truncated] ...\n"
    budget = max(0, max_bytes - len(note))
    head = int(budget * 0.65)
    tail = budget - head
    combined = raw[:head] + note + raw[len(raw) - tail:]
    return combined.decode("utf-8", errors="replace")


def probe_version(cmd: list[str]) -> str | None:
    try:
        out = subprocess.check_output(cmd, stderr=subprocess.STDOUT, timeout=5)
        first = out.decode("utf-8", errors="replace").strip().splitlines()
        return first[0][:140] if first else None
    except Exception:
        return None


def probe_capabilities(workspace: Path) -> dict[str, str]:
    caps: dict[str, str] = {
        "arch": platform.machine(),
        "host": socket.gethostname()[:80],
        "workspace": str(workspace),
    }
    probes = [
        ("os", ["/usr/bin/sw_vers", "-productVersion"]),
        ("build", ["/usr/bin/sw_vers", "-buildVersion"]),
        ("swift", ["swift", "--version"]),
        ("xcode", ["xcodebuild", "-version"]),
        ("node", ["node", "--version"]),
        ("bun", ["bun", "--version"]),
        ("gh", ["gh", "--version"]),
    ]
    for key, cmd in probes:
        val = probe_version(cmd)
        if val:
            caps[key] = val
    return caps


def post_json(url: str, token: str, payload: dict | None, timeout: int = 20) -> tuple[int, dict | None]:
    body = json.dumps(payload).encode("utf-8") if payload is not None else b""
    req = urllib.request.Request(
        url,
        data=body,
        method="POST",
        headers={
            "Authorization": f"Bearer {token}",
            "Content-Type": "application/json",
            "User-Agent": "KolmogorMacOSDevWorker/1",
        },
    )
    try:
        with urllib.request.urlopen(req, timeout=timeout) as resp:
            raw = resp.read(131072)
            return resp.status, json.loads(raw.decode("utf-8")) if raw else None
    except urllib.error.HTTPError as err:
        return err.code, None


def kill_process_group(proc: subprocess.Popen) -> None:
    try:
        os.killpg(proc.pid, signal.SIGTERM)
    except ProcessLookupError:
        return
    except Exception:
        pass
    try:
        proc.wait(timeout=3)
    except subprocess.TimeoutExpired:
        try:
            os.killpg(proc.pid, signal.SIGKILL)
        except Exception:
            pass


def run_command(
    command: str,
    workspace: Path,
    timeout_seconds: int | None,
    base_url: str,
    token: str,
    job_id: str,
) -> tuple[bool, int, str]:
    workspace.mkdir(parents=True, exist_ok=True)
    env = dict(os.environ)
    env["PATH"] = f"/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin:{env.get('PATH', '')}"
    env.setdefault("HOME", str(Path.home()))
    env.setdefault("TERM", "dumb")

    proc = subprocess.Popen(
        ["/bin/bash", "-lc", command],
        cwd=str(workspace),
        env=env,
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
        start_new_session=True,
    )

    chunks: list[bytes] = []
    captured = 0
    max_capture = MAX_OUTPUT_BYTES * 8

    def reader() -> None:
        nonlocal captured
        assert proc.stdout is not None
        while True:
            buf = proc.stdout.read(8192)
            if not buf:
                break
            if captured < max_capture:
                chunks.append(buf)
                captured += len(buf)
            else:
                # Keep a rolling tail buffer so final error messages are never lost.
                chunks.append(buf)
                while sum(len(c) for c in chunks) > max_capture and len(chunks) > 2:
                    chunks.pop(1)

    read_thread = threading.Thread(target=reader, daemon=True)
    read_thread.start()

    stop_hb = threading.Event()
    cancelled = threading.Event()

    def heartbeat_loop() -> None:
        hb_url = f"{base_url}/api/devices/macos-runner/heartbeat"
        while not stop_hb.wait(HEARTBEAT_INTERVAL_S):
            try:
                status, data = post_json(hb_url, token, {"id": job_id}, timeout=15)
                if status == 409 or (isinstance(data, dict) and data.get("aborted")):
                    cancelled.set()
                    kill_process_group(proc)
                    return
            except Exception:
                pass

    hb_thread = threading.Thread(target=heartbeat_loop, daemon=True)
    hb_thread.start()

    timed_out = False
    try:
        if timeout_seconds is None:
            rc = proc.wait()
        else:
            rc = proc.wait(timeout=max(5, int(timeout_seconds)))
    except subprocess.TimeoutExpired:
        timed_out = True
        kill_process_group(proc)
        rc = -1
    finally:
        stop_hb.set()
        hb_thread.join(timeout=2)
        read_thread.join(timeout=2)

    raw_output = b"".join(chunks)
    text = truncate_utf8(raw_output, MAX_OUTPUT_BYTES)
    if cancelled.is_set():
        return False, -1, (text + "\n[command cancelled]").strip()
    if timed_out:
        return False, -1, (text + f"\n[command timed out after {timeout_seconds}s]").strip()
    if not text.strip():
        text = f"(exit {rc})"
    return rc == 0, rc, text


def main() -> int:
    base_url = os.environ.get("KOLMOGOR_ACCOUNTS_URL", "https://accounts.kolmogor.com").rstrip("/")
    token_file = Path(
        os.environ.get(
            "KOLMOGOR_MACOS_RUNNER_TOKEN_FILE",
            str(Path.home() / ".config" / "kolmogor-macos-runner" / "token"),
        )
    )
    workspace = Path(os.environ.get("KOLMOGOR_MACOS_WORKSPACE", str(Path.home() / "dev")))
    os.environ["PATH"] = f"/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin:{os.environ.get('PATH', '')}"

    if not token_file.exists():
        print(f"Token file not found: {token_file}", file=sys.stderr, flush=True)
        return 1
    token = token_file.read_text(encoding="utf-8").strip()
    if len(token) != 43:
        print("Invalid macOS runner token format.", file=sys.stderr, flush=True)
        return 1

    workspace.mkdir(parents=True, exist_ok=True)
    caps = probe_capabilities(workspace)
    poll_url = f"{base_url}/api/devices/macos-runner/poll"
    receipt_url = f"{base_url}/api/devices/macos-runner/receipt"
    print(f"Kolmogor macOS dev worker started ({base_url}, caps={json.dumps(caps)})", flush=True)

    backoff = 1.0
    last_probe = time.monotonic()
    while True:
        if time.monotonic() - last_probe > 300:
            caps = probe_capabilities(workspace)
            last_probe = time.monotonic()
        try:
            status, job = post_json(poll_url, token, {"capabilities": caps}, timeout=POLL_HTTP_TIMEOUT_S)
            if status == 403:
                print("Runner token rejected (403); backing off.", file=sys.stderr, flush=True)
                time.sleep(min(MAX_BACKOFF_S, backoff))
                backoff = min(MAX_BACKOFF_S, backoff * 2)
                continue
            if status == 409:
                # Duplicate poll still closing on server; brief retry.
                time.sleep(2)
                continue
            if status != 200:
                time.sleep(min(MAX_BACKOFF_S, backoff))
                backoff = min(MAX_BACKOFF_S, backoff * 2)
                continue
            backoff = 1.0
            if not isinstance(job, dict) or not job.get("id") or not isinstance(job.get("command"), str):
                continue
            job_id = str(job["id"])
            raw_timeout = job.get("timeoutSeconds")
            timeout_s = int(raw_timeout) if isinstance(raw_timeout, (int, float)) and raw_timeout > 0 else None
            ok, rc, output = run_command(job["command"], workspace, timeout_s, base_url, token, job_id)
            for attempt in range(3):
                try:
                    r_status, _ = post_json(
                        receipt_url,
                        token,
                        {"id": job_id, "ok": ok, "exitCode": rc, "output": output},
                        timeout=20,
                    )
                    if r_status in (200, 409):
                        break
                except Exception:
                    pass
                time.sleep(1 + attempt)
        except KeyboardInterrupt:
            return 0
        except Exception as exc:
            print(f"Poll error: {exc}", file=sys.stderr, flush=True)
            time.sleep(min(MAX_BACKOFF_S, backoff))
            backoff = min(MAX_BACKOFF_S, backoff * 2)


if __name__ == "__main__":
    raise SystemExit(main())
