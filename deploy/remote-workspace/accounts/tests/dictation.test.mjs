import test from 'node:test';
import assert from 'node:assert/strict';
import http from 'node:http';
import { once } from 'node:events';
import { Accounts } from '../identity.mjs';
import { accountServer } from '../server.mjs';
import { dictationProxy } from '../dictation.mjs';

const origin = 'https://accounts.example.invalid';
const host = new URL(origin).host;

async function startFixture(t, { asrHandler, maxBytes = 64 * 1024, rateLimit = 30 } = {}) {
  const upstream = http.createServer(async (req, res) => {
    const chunks = [];
    for await (const chunk of req) chunks.push(chunk);
    const body = Buffer.concat(chunks);
    const reply = await asrHandler(req, body);
    res.writeHead(reply.status, { 'Content-Type': 'application/json' });
    res.end(JSON.stringify(reply.body));
  });
  upstream.listen(0, '127.0.0.1');
  await once(upstream, 'listening');

  const accounts = new Accounts(':memory:');
  const server = accountServer({
    origin,
    accounts,
    google: {
      url: (tx) => 'https://accounts.google.com/?state=' + tx.state,
      verify: async (code, tx) => ({
        sub: code,
        email: code + '@example.invalid',
        email_verified: true,
        nonce: tx.nonce,
      }),
    },
    broker: {
      async call() {
        return { ready: true };
      },
      async chat() {
        return { status: 'completed', thread: 't', reply: 'ok' };
      },
      display() {
        throw Error('unused');
      },
    },
    dictation: dictationProxy({
      baseUrl: `http://127.0.0.1:${upstream.address().port}`,
      maxBytes,
      rateLimit,
    }),
  });
  server.listen(0, '127.0.0.1');
  await once(server, 'listening');
  t.after(() => {
    server.closeAllConnections();
    server.close();
    upstream.closeAllConnections();
    upstream.close();
    accounts.db.close();
  });

  function request(path, { method = 'GET', headers = {}, data } = {}) {
    return new Promise((resolve, reject) => {
      const req = http.request(
        { host: '127.0.0.1', port: server.address().port, path, method, headers: { host, ...headers } },
        (res) => {
          let body = '';
          res.setEncoding('utf8');
          res.on('data', (chunk) => (body += chunk));
          res.on('end', () => resolve({ status: res.statusCode, headers: res.headers, body }));
        }
      );
      req.on('error', reject);
      req.end(data);
    });
  }

  async function sign(person) {
    const first = await request('/auth/google');
    const state = new URL(first.headers.location).searchParams.get('state');
    const loginCookie = first.headers['set-cookie'][0].split(';')[0];
    const done = await request('/oauth/callback?state=' + state + '&code=' + person, {
      headers: { cookie: loginCookie },
    });
    return done.headers['set-cookie']
      .find((cookie) => cookie.startsWith('__Host-kg_session='))
      .split(';')[0];
  }

  return { request, sign };
}

test('dictation routes require session, origin, audio/wav, and enforce size and rate limits', async (t) => {
  const seen = [];
  const { request, sign } = await startFixture(t, {
    maxBytes: 128,
    rateLimit: 2,
    asrHandler: async (req, body) => {
      seen.push({ url: req.url, bytes: body.length });
      if (req.url === '/health') {
        return {
          status: 200,
          body: { ok: true, ready: true, model: 'parakeet-tdt-0.6b-v2-int8', language: 'en' },
        };
      }
      return {
        status: 200,
        body: {
          text: 'Ship the dictation feature.',
          model: 'parakeet-tdt-0.6b-v2-int8',
          language: 'en',
          durationMs: 1200,
          inferenceMs: 95,
        },
      };
    },
  });

  // Unauthenticated blocked.
  assert.equal((await request('/api/dictation/status')).status, 401);
  assert.equal(
    (
      await request('/api/dictation/transcribe', {
        method: 'POST',
        headers: { origin, 'content-type': 'audio/wav' },
        data: Buffer.from('RIFF'),
      })
    ).status,
    401
  );

  const cookie = await sign('alice');

  // Status works when signed in.
  const status = await request('/api/dictation/status', { headers: { cookie } });
  assert.equal(status.status, 200);
  assert.deepEqual(JSON.parse(status.body).available, true);

  // Wrong origin rejected by accountServer CSRF check.
  assert.equal(
    (
      await request('/api/dictation/transcribe', {
        method: 'POST',
        headers: { cookie, origin: 'https://evil.example', 'content-type': 'audio/wav' },
        data: Buffer.from('RIFF'),
      })
    ).status,
    403
  );

  // Wrong content-type -> 415.
  assert.equal(
    (
      await request('/api/dictation/transcribe', {
        method: 'POST',
        headers: { cookie, origin, 'content-type': 'application/json' },
        data: '{}',
      })
    ).status,
    415
  );

  // Valid WAV upload succeeds.
  const ok = await request('/api/dictation/transcribe', {
    method: 'POST',
    headers: { cookie, origin, 'content-type': 'audio/wav' },
    data: Buffer.alloc(64, 1),
  });
  assert.equal(ok.status, 200);
  assert.equal(JSON.parse(ok.body).text, 'Ship the dictation feature.');

  // Oversized upload -> 413 (counts as 2nd request in rate window).
  const big = await request('/api/dictation/transcribe', {
    method: 'POST',
    headers: { cookie, origin, 'content-type': 'audio/wav' },
    data: Buffer.alloc(200, 1),
  });
  assert.equal(big.status, 413);

  // 3rd request hits rate limit -> 429.
  const limited = await request('/api/dictation/transcribe', {
    method: 'POST',
    headers: { cookie, origin, 'content-type': 'audio/wav' },
    data: Buffer.alloc(64, 1),
  });
  assert.equal(limited.status, 429);
  assert.equal(seen.filter((entry) => entry.url === '/transcribe').length, 1);
});

test('dictationProxy refuses non-loopback upstream URLs', () => {
  assert.throws(() => dictationProxy({ baseUrl: 'https://example.com' }), /loopback/);
  assert.throws(() => dictationProxy({ baseUrl: 'http://10.0.0.5:8787' }), /loopback/);
});



test('dictation stream WebSocket enforces auth/origin and relays binary audio + JSON partials/final', async (t) => {
  const { WebSocketServer, default: WebSocket } = await import('ws');
  const upstreamWsServer = http.createServer((req, res) => {
    if (req.url === '/health') {
      res.writeHead(200, { 'Content-Type': 'application/json' });
      res.end(JSON.stringify({ ready: true, streaming: true, model: 'nemotron-0.6b', chunkMs: 560, language: 'en' }));
      return;
    }
    res.writeHead(404);
    res.end();
  });
  const mockAsrWss = new WebSocketServer({ server: upstreamWsServer, path: '/stream' });
  mockAsrWss.on('connection', (ws) => {
    ws.send(JSON.stringify({ type: 'ready', model: 'nemotron-0.6b', sampleRate: 16000, chunkMs: 560 }));
    let bytes = 0;
    ws.on('message', (data, isBinary) => {
      if (isBinary) {
        bytes += data.length;
        ws.send(JSON.stringify({ type: 'partial', text: 'Live stream ' + bytes, seq: 1, durationMs: 160 }));
      } else {
        const msg = JSON.parse(data.toString('utf8'));
        if (msg.type === 'finish') {
          ws.send(JSON.stringify({ type: 'final', text: 'Live stream complete.', durationMs: 320, inferenceMs: 42 }));
          ws.close(1000);
        }
      }
    });
  });
  upstreamWsServer.listen(0, '127.0.0.1');
  await once(upstreamWsServer, 'listening');
  t.after(() => {
    mockAsrWss.close();
    upstreamWsServer.closeAllConnections();
    upstreamWsServer.close();
  });

  const accounts = new Accounts(':memory:');
  const server = accountServer({
    origin,
    accounts,
    google: {
      url: (tx) => 'https://accounts.google.com/?state=' + tx.state,
      verify: async (code, tx) => ({
        sub: code,
        email: code + '@example.invalid',
        email_verified: true,
        nonce: tx.nonce,
      }),
    },
    broker: {
      async call() { return { ready: true }; },
      async chat() { return { status: 'completed', thread: 't', reply: 'ok' }; },
      display() { throw Error('unused'); },
    },
    dictation: dictationProxy({
      baseUrl: `http://127.0.0.1:${upstreamWsServer.address().port}`,
      streamUrl: `http://127.0.0.1:${upstreamWsServer.address().port}`,
    }),
  });
  server.listen(0, '127.0.0.1');
  await once(server, 'listening');
  t.after(() => {
    server.closeAllConnections();
    server.close();
    accounts.db.close();
  });

  const port = server.address().port;
  function req(path, headers = {}) {
    return new Promise((resolve, reject) => {
      const r = http.request({ host: '127.0.0.1', port, path, headers: { host, ...headers } }, (res) => {
        let body = '';
        res.on('data', (c) => (body += c));
        res.on('end', () => resolve({ status: res.statusCode, headers: res.headers, body }));
      });
      r.on('error', reject);
      r.end();
    });
  }

  // 1. Unauthenticated upgrade rejected with 403
  await assert.rejects(
    () =>
      new Promise((resolve, reject) => {
        const ws = new WebSocket(`ws://127.0.0.1:${port}/api/dictation/stream`, {
          headers: { host, origin },
        });
        ws.on('open', () => resolve());
        ws.on('unexpected-response', (_req, res) => reject(new Error('HTTP_' + res.statusCode)));
        ws.on('error', reject);
      }),
    /HTTP_403/
  );

  // Sign in
  const first = await req('/auth/google');
  const state = new URL(first.headers.location).searchParams.get('state');
  const loginCookie = first.headers['set-cookie'][0].split(';')[0];
  const done = await req('/oauth/callback?state=' + state + '&code=bob', { cookie: loginCookie });
  const sessionCookie = done.headers['set-cookie'].find((c) => c.startsWith('__Host-kg_session=')).split(';')[0];

  // 2. Wrong origin rejected with 403
  await assert.rejects(
    () =>
      new Promise((resolve, reject) => {
        const ws = new WebSocket(`ws://127.0.0.1:${port}/api/dictation/stream`, {
          headers: { host, origin: 'https://evil.example', cookie: sessionCookie },
        });
        ws.on('open', () => resolve());
        ws.on('unexpected-response', (_req, res) => reject(new Error('HTTP_' + res.statusCode)));
        ws.on('error', reject);
      }),
    /HTTP_403/
  );

  // 3. Authenticated stream relays PCM binary -> partial -> finish -> final
  const messages = await new Promise((resolve, reject) => {
    const seen = [];
    const ws = new WebSocket(`ws://127.0.0.1:${port}/api/dictation/stream`, {
      headers: { host, origin, cookie: sessionCookie },
    });
    ws.on('error', reject);
    ws.on('message', (data) => {
      const parsed = JSON.parse(data.toString('utf8'));
      seen.push(parsed);
      if (parsed.type === 'ready') {
        ws.send(Buffer.alloc(3200, 1));
      } else if (parsed.type === 'partial') {
        ws.send(JSON.stringify({ type: 'finish' }));
      } else if (parsed.type === 'final') {
        ws.close(1000);
        resolve(seen);
      }
    });
  });

  assert.equal(messages[0].type, 'ready');
  assert.equal(messages[1].type, 'partial');
  assert.equal(messages[1].text, 'Live stream 3200');
  assert.equal(messages[2].type, 'final');
  assert.equal(messages[2].text, 'Live stream complete.');

  // 4. Status reflects streaming=true
  const statusRes = await req('/api/dictation/status', { cookie: sessionCookie });
  assert.equal(statusRes.status, 200);
  const st = JSON.parse(statusRes.body);
  assert.equal(st.available, true);
  assert.equal(st.streaming, true);
  assert.equal(st.streamingModel, 'nemotron-0.6b');

  // 5. Non-loopback streamUrl rejected by default; *.svc.cluster.local allowed only when opted in
  assert.throws(() => dictationProxy({ streamUrl: 'http://10.0.0.5:8788' }), /loopback/);
  assert.throws(
    () => dictationProxy({ streamUrl: 'http://asr-stream.kolmogor-asr.svc.cluster.local:8788' }),
    /loopback/
  );
  assert.doesNotThrow(() =>
    dictationProxy({
      baseUrl: 'http://asr-batch.kolmogor-asr.svc.cluster.local:8787',
      streamUrl: 'http://asr-stream.kolmogor-asr.svc.cluster.local:8788',
      allowClusterInternal: true,
    })
  );
  assert.throws(
    () => dictationProxy({ baseUrl: 'http://10.0.0.5:8787', allowClusterInternal: true }),
    /loopback/
  );
});
