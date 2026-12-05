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
