// Local UI smoke test. The server never receives credentials or any page content.
const http = require("node:http");
const page = String.raw`<!doctype html><meta charset="utf-8">
<title>Passkey compatibility check</title>
<style>body{margin:48px;font:18px system-ui}button{font:inherit;padding:10px}pre{white-space:pre-wrap}</style>
<h2>Check the phone prompt</h2>
<p>Use Cancel in the QR dialog. No credential is needed.</p>
<button id="check">Check sign-in options</button> <a href="https://example.invalid/">Test navigation block</a>
<pre id="result"></pre>
<script>
document.getElementById("check").onclick = async function () {
  const label = document.getElementById("result");
  this.disabled = true;
  label.textContent = "Waiting for the browser…";
  try {
    await navigator.credentials.get({publicKey:{
      challenge:crypto.getRandomValues(new Uint8Array(32)), rpId:"localhost",
      userVerification:"required", hints:["hybrid","security-key"], timeout:75000
    }});
    label.textContent = "Unexpected credential discarded.";
  } catch (error) {
    label.textContent = error.name === "NotAllowedError" ? "Dismissed. No credential returned." : error.name;
  } finally { this.disabled = false; }
};
</script>`;
const server = http.createServer((req, res) => {
  if (req.headers.host !== "localhost:" + server.address().port ||
      req.method !== "GET" || req.url !== "/") return res.writeHead(403).end();
  res.writeHead(200, {
    "Content-Type":"text/html; charset=utf-8", "Cache-Control":"no-store",
    "Content-Security-Policy":"default-src 'none'; script-src 'unsafe-inline'; style-src 'unsafe-inline'; frame-ancestors 'none'"
  }).end(page);
});
server.listen(0, "127.0.0.1", () => console.log("KP_LOOPBACK_PORT=" + server.address().port));
