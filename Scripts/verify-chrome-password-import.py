#!/usr/bin/env python3
"""Check Kolmogor's direct Chrome password import against the installed Google Chrome.

Run from Terminal on a Mac that is logged in at the console:

    python3 Scripts/verify-chrome-password-import.py

The script never opens your existing Chrome profiles. It
1. starts the installed Chrome with a throwaway --user-data-dir,
2. saves one synthetic login through Chrome's own Password Manager API, then quits Chrome,
3. checks that Chrome encrypted the password with its Keychain key ("v11" for a custom profile folder), and
4. runs ChromePasswordSourceTests/testReadsLoginSavedByInstalledChrome against that throwaway profile.

Step 4 reads the "Chrome Safe Storage" Keychain item, so macOS asks you to allow access. Choose Allow
(not Always Allow) to keep future imports gated by the same approval. The throwaway profile is deleted at the end.
"""

import base64
import json
import os
import shutil
import socket
import sqlite3
import subprocess
import sys
import tempfile
import time
import urllib.request

CHROME = "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome"
REPO = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
URL = "https://kolmogor-import-check.example.invalid/login"
USERNAME = "synthetic-user@example.invalid"
PASSWORD = "Synthetic-" + base64.urlsafe_b64encode(os.urandom(9)).decode() + "-é🔒"


class DevTools:
    """Minimal DevTools websocket client so the script needs only the Python standard library."""

    def __init__(self, ws_url):
        host_port, path = ws_url.split("ws://", 1)[1].split("/", 1)
        host, port = host_port.split(":")
        self.sock = socket.create_connection((host, int(port)), timeout=15)
        key = base64.b64encode(os.urandom(16)).decode()
        self.sock.sendall((f"GET /{path} HTTP/1.1\r\nHost: {host_port}\r\nUpgrade: websocket\r\n"
                           f"Connection: Upgrade\r\nSec-WebSocket-Key: {key}\r\nSec-WebSocket-Version: 13\r\n\r\n").encode())
        response = b""
        while b"\r\n\r\n" not in response:
            response += self.sock.recv(4096)
        self.next_id = 0

    def _exact(self, count):
        data = b""
        while len(data) < count:
            chunk = self.sock.recv(count - len(data))
            if not chunk:
                raise EOFError("DevTools connection closed")
            data += chunk
        return data

    def call(self, method, params=None):
        self.next_id += 1
        payload = json.dumps({"id": self.next_id, "method": method, "params": params or {}}).encode()
        mask = os.urandom(4)
        header = bytearray([0x81])
        if len(payload) < 126:
            header.append(0x80 | len(payload))
        else:
            header.append(0x80 | 126)
            header.extend(len(payload).to_bytes(2, "big"))
        header.extend(mask)
        self.sock.sendall(bytes(header) + bytes(b ^ mask[i % 4] for i, b in enumerate(payload)))
        while True:
            _, second = self._exact(2)
            length = second & 0x7F
            if length == 126:
                length = int.from_bytes(self._exact(2), "big")
            elif length == 127:
                length = int.from_bytes(self._exact(8), "big")
            message = json.loads(self._exact(length))
            if message.get("id") == self.next_id:
                return message


def free_port():
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        return sock.getsockname()[1]


def save_synthetic_login(user_data_dir):
    port = free_port()
    chrome = subprocess.Popen([CHROME, f"--user-data-dir={user_data_dir}", "--no-first-run", "--no-default-browser-check",
                               "--disable-sync", "--headless=new", f"--remote-debugging-port={port}", "about:blank"],
                              stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    try:
        page = None
        for _ in range(100):
            time.sleep(0.2)
            try:
                targets = json.loads(urllib.request.urlopen(f"http://127.0.0.1:{port}/json", timeout=2).read())
                page = next((t for t in targets if t.get("type") == "page"), None)
                if page:
                    break
            except OSError:
                pass
        if not page:
            sys.exit("Chrome did not start")
        tools = DevTools(page["webSocketDebuggerUrl"])
        tools.call("Page.navigate", {"url": "chrome://password-manager/passwords"})
        time.sleep(2)
        script = ("chrome.passwordsPrivate.addPassword(" + json.dumps(
            {"url": URL, "username": USERNAME, "password": PASSWORD, "note": "", "useAccountStore": False}) + ").then(() => true)")
        result = tools.call("Runtime.evaluate", {"expression": script, "awaitPromise": True, "returnByValue": True})
        if result.get("result", {}).get("result", {}).get("value") is not True:
            sys.exit(f"Chrome did not save the synthetic login: {result}")
        time.sleep(1)
    finally:
        chrome.terminate()
        try:
            chrome.wait(timeout=15)
        except subprocess.TimeoutExpired:
            chrome.kill()


def main():
    if not os.path.exists(CHROME):
        sys.exit("Google Chrome is not installed in /Applications")
    root = tempfile.mkdtemp(prefix="kolmogor-chrome-password-check-")
    try:
        save_synthetic_login(root)
        profile = os.path.join(root, "Default")
        db = sqlite3.connect(os.path.join(profile, "Login Data"))
        rows = db.execute("SELECT origin_url, substr(password_value, 1, 3) FROM logins").fetchall()
        db.close()
        print("Chrome saved:", [(url, bytes(tag).decode()) for url, tag in rows])
        # Chrome 158 uses "v10" for its default profile folder and "v11" for a custom --user-data-dir.
        if len(rows) != 1 or bytes(rows[0][1]) not in (b"v10", b"v11"):
            sys.exit("Expected exactly one login encrypted with Chrome's Keychain key")
        print("Running the importer. Approve the macOS Keychain prompt for “Chrome Safe Storage”…")
        env = dict(os.environ, KOLMOGOR_TEST_CHROME_KEYCHAIN="1", KOLMOGOR_TEST_CHROME_PROFILE=profile,
                   KOLMOGOR_TEST_CHROME_URL=URL, KOLMOGOR_TEST_CHROME_USERNAME=USERNAME, KOLMOGOR_TEST_CHROME_PASSWORD=PASSWORD)
        # Optional limit, in seconds, for unattended runs where nobody can answer the Keychain prompt.
        limit = int(os.environ.get("KOLMOGOR_VERIFY_TIMEOUT", "0")) or None
        test = subprocess.Popen(["swift", "test", "--filter", "ChromePasswordSourceTests/testReadsLoginSavedByInstalledChrome"],
                                cwd=REPO, env=env, start_new_session=True)
        try:
            sys.exit(test.wait(timeout=limit))
        except subprocess.TimeoutExpired:
            os.killpg(test.pid, 15)
            test.wait()
            sys.exit("Timed out waiting for the Keychain approval")
    finally:
        shutil.rmtree(root, ignore_errors=True)


if __name__ == "__main__":
    main()
