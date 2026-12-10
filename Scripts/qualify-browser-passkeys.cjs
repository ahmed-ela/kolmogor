#!/usr/bin/env node
// Manual, local WebAuthn qualification for a visible signed Mac browser.
// One ephemeral account, no attestation trust or persistence. Never use for production login.
const http = require("node:http");
const crypto = require("node:crypto");
const { strict: assert } = require("node:assert");
const digest = bytes => crypto.createHash("sha256").update(bytes).digest();
const fresh = () => crypto.randomBytes(32).toString("base64url");
const bytes = text => Buffer.from(text, "base64url");
const user = fresh();
let registered, origin;
const pending = new Map();

function verify(body) {
  const client = JSON.parse(bytes(body.client));
  assert.equal(client.origin, origin);
  assert(!client.crossOrigin);
  const challenge = pending.get(client.challenge);
  pending.delete(client.challenge);
  assert(challenge && challenge.expires > Date.now() && challenge.type === client.type);
  const data = bytes(body.data);
  assert(data.subarray(0, 32).equals(digest("localhost")));
  assert.equal(data[32] & 5, 5, "User presence and verification are required");
  const count = data.readUInt32BE(33);
  if (client.type === "webauthn.create") {
    assert(data[32] & 64);
    const length = data.readUInt16BE(53);
    assert(length > 0 && data.subarray(55, 55 + length).equals(bytes(body.id)));
    const key = crypto.createPublicKey({ key: bytes(body.publicKey), type: "spki", format: "der" });
    assert.equal(key.asymmetricKeyType, "ec");
    registered = { key, count, id: body.id };
    return "Registered a disposable passkey";
  }
  assert.equal(client.type, "webauthn.get");
  assert(registered && body.id === registered.id && body.user === user);
  assert(count > registered.count || (!count && !registered.count));
  const payload = Buffer.concat([data, digest(bytes(body.client))]);
  assert(crypto.verify("sha256", payload, registered.key, bytes(body.signature)));
  registered.count = count;
  return "Authenticated and verified the signature";
}

function page() {
  const create = fresh(), get = fresh();
  pending.clear();
  for (const [key, type] of [[create, "webauthn.create"], [get, "webauthn.get"]]) {
    pending.set(key, { type, expires: Date.now() + 180000 });
  }
  return "<!doctype html><meta charset=utf-8><title>Passkey check</title>" +
    "<style>body{font:16px system-ui;padding:16px}button{padding:8px;margin:3px}li{margin:8px}</style>" +
    "<h2>Website passkey check</h2><p id=info></p>" +
    "<button id=register>Register</button><button id=authenticate>Sign in</button>" +
    "<button id=cancel>Test cancellation</button><ul id=events></ul>" +
    "<p>Use a disposable credential. Reload for fresh challenges.</p><script>(" +
    clientPage.toString() + ")(" + JSON.stringify({ create, get, user }) + ")</script>";
}

function clientPage({ create, get, user }) {
  const el = id => document.getElementById(id);
  const decode = value => Uint8Array.from(atob(value.replace(/-/g, "+").replace(/_/g, "/") + "=".repeat((4 - value.length % 4) % 4)), c => c.charCodeAt(0));
  const encode = bytes => btoa(String.fromCharCode(...new Uint8Array(bytes))).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "");
  const log = msg => {
    const item = document.createElement("li");
    item.textContent = msg;
    el("events").append(item);
  };
  if (!window.PublicKeyCredential) return log("WebAuthn unavailable");
  PublicKeyCredential.isUserVerifyingPlatformAuthenticatorAvailable().then(available => {
    el("info").textContent = "Platform authenticator " + (available ? "available" : "unavailable");
  });
  async function run(kind) {
    try {
      const ac = new AbortController();
      if (kind === "Cancel") setTimeout(() => ac.abort(), 400);
      const credential = kind === "Register"
        ? await navigator.credentials.create({ publicKey: {
          challenge: decode(create), rp: { id: "localhost", name: "Kolmogor browser check" },
          user: { id: decode(user), name: "test-" + user.slice(0, 8), displayName: "Disposable test" },
          pubKeyCredParams: [{ type: "public-key", alg: -7 }], timeout: 45000,
          authenticatorSelection: { residentKey: "required", userVerification: "required" }
        } })
        : await navigator.credentials.get({ signal: ac.signal, publicKey: {
          challenge: decode(get), rpId: "localhost", timeout: 45000, userVerification: "required"
        } });
      if (kind === "Cancel") return log("Cancellation returned a credential, test failed");
      const response = credential.response;
      const fields = kind === "Register"
        ? { data: encode(response.getAuthenticatorData()), publicKey: encode(response.getPublicKey()) }
        : { data: encode(response.authenticatorData), signature: encode(response.signature), user: encode(response.userHandle) };
      const result = await fetch("/verify", { method: "POST", headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ ...fields, client: encode(response.clientDataJSON), id: credential.id }) });
      log(await result.text());
    } catch (e) { log(kind + " — " + e.name); }
  }
  el("register").onclick = () => run("Register");
  el("authenticate").onclick = () => run("Sign in");
  el("cancel").onclick = () => run("Cancel");
}

const server = http.createServer(async (req, res) => {
  res.setHeader("Cache-Control", "no-store");
  res.setHeader("Content-Security-Policy", "default-src 'none'; frame-ancestors 'none'; connect-src 'self'; script-src 'unsafe-inline'; style-src 'unsafe-inline'");
  if ("http://" + req.headers.host !== origin) return res.writeHead(403).end();
  if (req.url === "/" && req.method === "GET") {
    return res.writeHead(200, { "Content-Type": "text/html; charset=utf-8" }).end(page());
  }
  if (req.url !== "/verify" || req.method !== "POST" || req.headers.origin !== origin ||
      req.headers["content-type"] !== "application/json") return res.writeHead(403).end();
  try {
    let text = "";
    for await (const chunk of req) { text += chunk; assert(text.length <= 32768); }
    const status = verify(JSON.parse(text));
    console.log(status);
    res.writeHead(200).end(status);
  } catch { res.writeHead(400).end("Verification failed"); }
});
server.listen(0, "127.0.0.1", () => {
  origin = "http://localhost:" + server.address().port;
  console.log(origin + "/");
});
