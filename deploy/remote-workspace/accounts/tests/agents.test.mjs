import test from 'node:test';
import assert from 'node:assert/strict';
import http from 'node:http';
import { randomUUID } from 'node:crypto';
import { once } from 'node:events';
import { WebSocket } from 'ws';
import { Accounts, workspaceFor } from '../identity.mjs';
import { accountServer } from '../server.mjs';
import {
  MAX_AVATAR_BYTES,
  computeSquareCrop,
  chooseAvatarDimension,
  isSupportedImageFile,
  isValidAvatarDataUrl,
  normalizeAvatarFile,
} from '../web/avatar.js';

const origin = 'https://accounts.example.invalid';
const host = new URL(origin).host;

async function fixture(t, { seedLegacy = false, onBrokerChat } = {}) {
  const accounts = new Accounts(':memory:');
  const brokerCalls = [];
  if (seedLegacy) {
    accounts.db.exec(`
      CREATE TABLE workspace_chats (
        id TEXT PRIMARY KEY, owner TEXT NOT NULL, title TEXT NOT NULL, provider_thread TEXT,
        updated INTEGER NOT NULL, UNIQUE(owner,id)
      );
      CREATE TABLE workspace_turns (
        seq INTEGER PRIMARY KEY, owner TEXT NOT NULL, chat TEXT NOT NULL, request TEXT NOT NULL,
        fingerprint TEXT NOT NULL, prompt TEXT NOT NULL, reply TEXT, error TEXT,
        state TEXT NOT NULL CHECK(state IN ('working','completed','failed','interrupted')),
        UNIQUE(owner,request), FOREIGN KEY(owner,chat) REFERENCES workspace_chats(owner,id)
      );
    `);
    const owner = workspaceFor('alice');
    const legacyId = '11111111-1111-4111-8111-111111111111';
    accounts.db
      .prepare('INSERT INTO workspace_chats(id,owner,title,provider_thread,updated) VALUES(?,?,?,NULL,5)')
      .run(legacyId, owner, 'Legacy Research Chat');
    accounts.db
      .prepare("INSERT INTO workspace_turns(owner,chat,request,fingerprint,prompt,reply,error,state) VALUES(?,?,?,?,?,?,NULL,'completed')")
      .run(owner, legacyId, '22222222-2222-4222-8222-222222222222', 'fp1', 'Hello legacy', 'Hi legacy!');
  }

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
      async call(...args) {
        return { ready: true };
      },
      async chat(ws, payload, append, signal) {
        brokerCalls.push({ ws, payload });
        if (onBrokerChat) return onBrokerChat(ws, payload, append, signal);
        append('Hello ');
        append('from server!');
        return {
          status: 'completed',
          thread: payload.thread || randomUUID(),
          reply: 'Hello from server!',
          model: payload.model || 'gpt-5.4',
        };
      },
      async tool() {
        return { ok: true, output: '' };
      },
    },
  });
  server.listen(0, '127.0.0.1');
  await once(server, 'listening');
  t.after(() => {
    server.closeAllConnections();
    server.close();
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
        },
      );
      req.on('error', reject);
      req.end(data);
    });
  }

  async function signIn(person = 'alice') {
    const first = await request('/auth/google');
    const state = new URL(first.headers.location).searchParams.get('state');
    const loginCookie = first.headers['set-cookie'][0].split(';')[0];
    const cb = await request('/oauth/callback?state=' + state + '&code=' + person, { headers: { cookie: loginCookie } });
    return cb.headers['set-cookie'].find((c) => c.startsWith('__Host-kg_session=')).split(';')[0];
  }

  async function api(cookie, path, { method = 'GET', jsonBody, headers = {} } = {}) {
    const res = await request(path, {
      method,
      headers: {
        cookie,
        ...(method !== 'GET' ? { origin } : {}),
        ...(jsonBody !== undefined ? { 'content-type': 'application/json' } : {}),
        ...headers,
      },
      data: jsonBody !== undefined ? JSON.stringify(jsonBody) : undefined,
    });
    return { status: res.status, json: res.body ? JSON.parse(res.body) : null };
  }

  function openSSE(cookie, path = '/api/agents/events') {
    const events = [];
    const waiters = [];
    const req = http.request({
      host: '127.0.0.1',
      port: server.address().port,
      path,
      method: 'GET',
      headers: { host, cookie },
    });
    let buffer = '';
    const ready = new Promise((resolve, reject) => {
      req.on('error', reject);
      req.on('response', (res) => {
        res.setEncoding('utf8');
        res.on('data', (chunk) => {
          buffer += chunk;
          let idx;
          while ((idx = buffer.indexOf('\n\n')) !== -1) {
            const raw = buffer.slice(0, idx);
            buffer = buffer.slice(idx + 2);
            let event = 'message', data = '';
            for (const line of raw.split('\n')) {
              if (line.startsWith('event:')) event = line.slice(6).trim();
              else if (line.startsWith('data:')) data += line.slice(5).trim();
            }
            if (!data) continue;
            const item = { event, data: JSON.parse(data) };
            events.push(item);
            for (let i = waiters.length - 1; i >= 0; i--) {
              if (waiters[i].pred(item)) {
                waiters[i].resolve(item);
                waiters.splice(i, 1);
              }
            }
          }
        });
        resolve(res);
      });
    });
    req.end();
    const waitFor = (pred, timeoutMs = 4000) => {
      const existing = events.find(pred);
      if (existing) return Promise.resolve(existing);
      return new Promise((resolve, reject) => {
        const timer = setTimeout(() => reject(new Error('SSE timeout waiting for event')), timeoutMs);
        waiters.push({
          pred,
          resolve: (item) => {
            clearTimeout(timer);
            resolve(item);
          },
        });
      });
    };
    return { req, ready, events, waitFor, close: () => req.destroy() };
  }

  return { accounts, request, signIn, api, openSSE, brokerCalls, port: server.address().port };
}

test('legacy workspace_chats migrate cleanly into workspace_agents with all turns preserved', async (t) => {
  const { signIn, api } = await fixture(t, { seedLegacy: true });
  const cookie = await signIn('alice');
  const res = await api(cookie, '/api/agents?includeTurns=1');
  assert.equal(res.status, 200);
  assert.equal(res.json.agents.length, 1);
  const agent = res.json.agents[0];
  assert.equal(agent.id, '11111111-1111-4111-8111-111111111111');
  assert.equal(agent.name, 'Legacy Research Chat');
  assert.equal(agent.activeChatId, '11111111-1111-4111-8111-111111111111');
  assert.equal(agent.activeChat.turns.length, 1);
  assert.equal(agent.activeChat.turns[0].prompt, 'Hello legacy');
  assert.equal(agent.activeChat.turns[0].reply, 'Hi legacy!');
});

test('agent CRUD, CSRF origin checks, start-fresh history, and tombstoned delete work end-to-end', async (t) => {
  const { request, signIn, api } = await fixture(t);
  const cookie = await signIn('alice');

  // Mutating verbs require matching Origin
  const agentId = randomUUID();
  const badPut = await request('/api/agents/' + agentId, {
    method: 'PUT',
    headers: { cookie, 'content-type': 'application/json', origin: 'https://evil.invalid' },
    data: JSON.stringify({ name: 'Bad' }),
  });
  assert.equal(badPut.status, 403);

  // Create agent
  const created = await api(cookie, '/api/agents', {
    method: 'POST',
    jsonBody: { name: 'Researcher', instructions: 'Always cite sources.', clientId: 'phone-1' },
  });
  assert.equal(created.status, 201);
  const a = created.json.agent;
  assert.equal(a.name, 'Researcher');
  assert.equal(a.instructions, 'Always cite sources.');
  assert.ok(a.activeChatId);

  // Patch rename + avatar
  const pngDataUrl = 'data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=';
  const patched = await api(cookie, '/api/agents/' + a.id, {
    method: 'PATCH',
    jsonBody: { name: 'Senior Researcher', avatarDataUrl: pngDataUrl, clientId: 'mac-1' },
  });
  assert.equal(patched.status, 200);
  assert.equal(patched.json.agent.name, 'Senior Researcher');
  assert.equal(patched.json.agent.avatarDataUrl, pngDataUrl);

  // Start fresh preserves profile & archives previous chat
  const freshChatId = randomUUID();
  const fresh = await api(cookie, '/api/agents/' + a.id + '/start-fresh', {
    method: 'POST',
    jsonBody: { newChatId: freshChatId, clientId: 'mac-1' },
  });
  assert.equal(fresh.status, 200);
  assert.equal(fresh.json.previousChatId, a.activeChatId);
  assert.equal(fresh.json.activeChatId, freshChatId);
  assert.equal(fresh.json.agent.name, 'Senior Researcher');
  assert.equal(fresh.json.agent.instructions, 'Always cite sources.');
  assert.equal(fresh.json.agent.history.length, 1);
  assert.equal(fresh.json.agent.history[0].id, a.activeChatId);

  // Delete tombstones agent and ignores older upsert resurrection
  const del = await api(cookie, '/api/agents/' + a.id, { method: 'DELETE', headers: { 'x-kolmogor-client-id': 'phone-1' } });
  assert.equal(del.status, 200);
  assert.equal(del.json.deleted, true);

  const resurrectAttempt = await api(cookie, '/api/agents/' + a.id, {
    method: 'PUT',
    jsonBody: { name: 'Stale Mac Copy', updatedAt: 1000 },
  });
  assert.equal(resurrectAttempt.status, 200);
  assert.equal(resurrectAttempt.json.skippedDeleted, true);

  const list = await api(cookie, '/api/agents');
  assert.equal(list.json.agents.length, 0);
});

test('Mac->Server->Phone live mirror streams over SSE, then Phone->Server->Mac runs CLI with instructions + Mac context and streams over WS', async (t) => {
  const { signIn, api, openSSE, brokerCalls, port } = await fixture(t);
  const cookie = await signIn('alice');

  // 1. Phone subscribes to live SSE
  const sse = openSSE(cookie, '/api/agents/events');
  t.after(() => sse.close());
  await sse.ready;
  await sse.waitFor((e) => e.event === 'ready');

  // 2. Mac subscribes to live WebSocket
  const ws = new WebSocket('ws://127.0.0.1:' + port + '/api/agents/sync?since=0', {
    headers: { host, origin, cookie },
  });
  t.after(() => ws.close());
  const wsFrames = [];
  const wsWaiters = [];
  ws.on('message', (raw) => {
    const frame = JSON.parse(String(raw));
    wsFrames.push(frame);
    for (let i = wsWaiters.length - 1; i >= 0; i--) {
      if (wsWaiters[i].pred(frame)) {
        wsWaiters[i].resolve(frame);
        wsWaiters.splice(i, 1);
      }
    }
  });
  const wsWaitFor = (pred, timeoutMs = 4000) => {
    const hit = wsFrames.find(pred);
    if (hit) return Promise.resolve(hit);
    return new Promise((resolve, reject) => {
      const timer = setTimeout(() => reject(new Error('WS timeout waiting for frame')), timeoutMs);
      wsWaiters.push({
        pred,
        resolve: (f) => {
          clearTimeout(timer);
          resolve(f);
        },
      });
    });
  };
  await wsWaitFor((f) => f.type === 'ready');

  // 3. Mac creates agent with standing instructions
  const agentId = randomUUID();
  const chatId = randomUUID();
  const up = await api(cookie, '/api/agents/' + agentId, {
    method: 'PUT',
    jsonBody: {
      name: 'Ops Agent',
      instructions: 'Reply in haiku.',
      activeChatId: chatId,
      clientId: 'mac-client-1',
    },
  });
  assert.equal(up.status, 200);
  const sseAgentEv = await sse.waitFor((e) => e.event === 'sync' && e.data.kind === 'agent_upserted' && e.data.agentId === agentId);
  assert.equal(sseAgentEv.data.payload.agent.name, 'Ops Agent');

  // 4. Mac mirrors an in-flight turn -> delta -> completed; Phone sees all 3 live on SSE!
  const macReq = randomUUID();
  const startRes = await api(cookie, `/api/agents/${agentId}/chats/${chatId}/turns/mirror`, {
    method: 'POST',
    jsonBody: {
      request: macReq,
      prompt: 'Check server disk from Mac',
      model: 'gpt-5.4',
      state: 'working',
      source: 'mac',
      clientId: 'mac-client-1',
    },
  });
  assert.equal(startRes.status, 200);
  const sseStarted = await sse.waitFor((e) => e.event === 'sync' && e.data.kind === 'turn_started' && e.data.request === macReq);
  assert.equal(sseStarted.data.payload.prompt, 'Check server disk from Mac');
  assert.equal(sseStarted.data.payload.source, 'mac');

  const deltaRes = await api(cookie, `/api/agents/${agentId}/chats/${chatId}/turns/${macReq}/mirror`, {
    method: 'PATCH',
    jsonBody: { delta: 'Disk is ', reply: 'Disk is ', state: 'working', clientId: 'mac-client-1' },
  });
  assert.equal(deltaRes.status, 200);
  const sseDelta = await sse.waitFor((e) => e.event === 'sync' && e.data.kind === 'turn_delta' && e.data.request === macReq);
  assert.equal(sseDelta.data.payload.text, 'Disk is ');

  const doneRes = await api(cookie, `/api/agents/${agentId}/chats/${chatId}/turns/${macReq}/mirror`, {
    method: 'PATCH',
    jsonBody: { reply: 'Disk is 80% free.', state: 'completed', model: 'gpt-5.4', clientId: 'mac-client-1' },
  });
  assert.equal(doneRes.status, 200);
  const sseSettled = await sse.waitFor((e) => e.event === 'sync' && e.data.kind === 'turn_settled' && e.data.request === macReq);
  assert.equal(sseSettled.data.payload.reply, 'Disk is 80% free.');

  // 5. Phone sends a follow-up message on the SAME agent -> K3s CLI runs with instructions + Mac turn context -> streams live to Mac over WS!
  const phoneReq = randomUUID();
  const phoneSend = await api(cookie, `/api/agents/${agentId}/messages`, {
    method: 'POST',
    jsonBody: {
      request: phoneReq,
      prompt: 'Great, what about RAM?',
      model: 'gpt-5.4',
      source: 'phone',
      clientId: 'phone-client-1',
    },
  });
  assert.equal(phoneSend.status, 202);
  assert.equal(phoneSend.json.id, chatId);

  const macSeenStart = await wsWaitFor((f) => f.type === 'event' && f.kind === 'turn_started' && f.request === phoneReq);
  assert.equal(macSeenStart.payload.prompt, 'Great, what about RAM?');
  assert.equal(macSeenStart.originClientId, 'phone-client-1');

  const macSeenDelta = await wsWaitFor((f) => f.type === 'event' && f.kind === 'turn_delta' && f.request === phoneReq);
  assert.ok(macSeenDelta.payload.delta.length > 0);

  const macSeenSettled = await wsWaitFor((f) => f.type === 'event' && f.kind === 'turn_settled' && f.request === phoneReq);
  assert.equal(macSeenSettled.payload.state, 'completed');
  assert.equal(macSeenSettled.payload.reply, 'Hello from server!');

  // Verify broker received BOTH agentInstructions AND the Mac turn history!
  assert.equal(brokerCalls.length, 1);
  const ctx = JSON.parse(brokerCalls[0].payload.context);
  assert.equal(ctx.agentInstructions, 'Reply in haiku.');
  assert.equal(ctx.turns.length, 1);
  assert.equal(ctx.turns[0].prompt, 'Check server disk from Mac');
  assert.equal(ctx.turns[0].reply, 'Disk is 80% free.');

  // 6. Verify chat alias rebinding + idempotent backfill
  const threadAlias = randomUUID();
  const rebindRes = await api(cookie, `/api/agents/${agentId}/chats/${chatId}/rebind`, {
    method: 'POST',
    jsonBody: { aliasId: threadAlias },
  });
  assert.equal(rebindRes.status, 200);
  const backfillReq = randomUUID();
  const bf1 = await api(cookie, `/api/agents/${agentId}/chats/${threadAlias}/turns/backfill`, {
    method: 'POST',
    jsonBody: {
      turns: [{ request: backfillReq, prompt: 'Older mac prompt', reply: 'Older mac reply', state: 'completed' }],
    },
  });
  assert.equal(bf1.status, 200);
  assert.equal(bf1.json.inserted, 1);
  const bf2 = await api(cookie, `/api/agents/${agentId}/chats/${threadAlias}/turns/backfill`, {
    method: 'POST',
    jsonBody: {
      turns: [{ request: backfillReq, prompt: 'Older mac prompt', reply: 'Older mac reply', state: 'completed' }],
    },
  });
  assert.equal(bf2.status, 200);
  assert.equal(bf2.json.inserted, 0);

  // 7. Reconnect catch-up with since=0 replays missed events & logout closes WS
  const ws2 = new WebSocket('ws://127.0.0.1:' + port + '/api/agents/sync?since=0', {
    headers: { host, origin, cookie },
  });
  const caughtUp = [];
  const seenTurnSettled = new Promise((resolve) => {
    ws2.on('message', (raw) => {
      const f = JSON.parse(String(raw));
      caughtUp.push(f);
      if (f.type === 'event' && f.kind === 'turn_settled' && f.request === phoneReq) resolve(f);
    });
  });
  await seenTurnSettled;
  assert.ok(caughtUp.some((f) => f.type === 'ready'));
  assert.ok(caughtUp.some((f) => f.kind === 'agent_upserted'));

  const closedPromise = once(ws2, 'close', { signal: AbortSignal.timeout(4000) });
  await api(cookie, '/auth/logout', { method: 'POST' });
  await closedPromise;
  assert.equal(ws2.readyState, WebSocket.CLOSED);
});

test('backfillTurns orders older history chronologically before newer mirrored turns, deduplicates by content, and truncates oversized fields', async (t) => {
  const { signIn, api } = await fixture(t);
  const cookie = await signIn('alice');
  const agentId = randomUUID();
  const chatId = randomUUID();

  // 1. Live-mirrored turn #3 arrives first (simulating live turn mirrored before old history backfills).
  const t3 = Date.now();
  const req3 = randomUUID();
  const m3 = await api(cookie, `/api/agents/${agentId}/chats/${chatId}/turns/mirror`, {
    method: 'POST',
    jsonBody: {
      request: req3,
      prompt: 'Third prompt (newest)',
      reply: 'Third reply',
      state: 'completed',
      model: 'gpt-5.4',
      source: 'mac',
      agentName: 'HistoryBot',
      updatedAt: t3,
    },
  });
  assert.equal(m3.status, 200);

  // 2. Backfill older turns #1 and #2, plus a duplicate of #3 with a DIFFERENT request UUID, plus a >262KB reply!
  const hugeReply = 'A'.repeat(300_000);
  const bf = await api(cookie, `/api/agents/${agentId}/chats/${chatId}/turns/backfill`, {
    method: 'POST',
    jsonBody: {
      title: 'HistoryBot',
      turns: [
        { request: randomUUID(), prompt: 'First prompt (oldest)', reply: 'First reply', state: 'completed', updatedAt: t3 - 120_000 },
        { request: randomUUID(), prompt: 'Second prompt (middle)', reply: hugeReply, state: 'completed', updatedAt: t3 - 60_000 },
        { request: randomUUID(), prompt: 'Third prompt (newest)', reply: 'Third reply', state: 'completed', updatedAt: t3 },
      ],
    },
  });
  assert.equal(bf.status, 200);
  assert.equal(bf.json.inserted, 2);
  assert.equal(bf.json.total, 3);
  assert.equal(bf.json.reordered, true);

  // 3. Reading the conversation returns exact chronological order [#1, #2, #3] with zero duplicates and truncated #2!
  const read = await api(cookie, `/api/agents/${agentId}/chats/${chatId}`);
  assert.equal(read.status, 200);
  assert.deepEqual(
    read.json.chat.turns.map((x) => x.prompt),
    ['First prompt (oldest)', 'Second prompt (middle)', 'Third prompt (newest)'],
  );
  assert.ok(read.json.chat.turns[0].seq < read.json.chat.turns[1].seq);
  assert.ok(read.json.chat.turns[1].seq < read.json.chat.turns[2].seq);
  assert.ok(read.json.chat.turns[1].reply.endsWith('…[truncated]'));
  assert.ok(Buffer.byteLength(read.json.chat.turns[1].reply) <= 262_144);
});

test('server restart leaves active mac-mirrored turns working and completion clears stale errors', async (t) => {
  const { api, signIn, accounts } = await fixture(t);
  const cookie = await signIn('mac-restart');
  const agentId = randomUUID();
  const macChatId = randomUUID();
  const serverChatId = randomUUID();
  const macReq = randomUUID();
  const serverReq = randomUUID();

  // Start a Mac-mirrored working turn
  const macStart = await api(cookie, `/api/agents/${agentId}/chats/${macChatId}/turns/mirror`, {
    method: 'POST',
    jsonBody: { request: macReq, prompt: 'Keep deploying from Mac', state: 'working', source: 'mac', clientId: 'mac-1' },
  });
  assert.equal(macStart.status, 200);

  // Seed a server-owned working turn in another chat
  const owner = accounts.db.prepare('SELECT owner FROM workspace_turns WHERE request=?').get(macReq).owner;
  accounts.db
    .prepare("INSERT INTO workspace_chats(id,owner,title,updated,agent_id) VALUES(?,?,?,100,?)")
    .run(serverChatId, owner, 'Server Chat', agentId);
  accounts.db
    .prepare("INSERT INTO workspace_turns(owner,chat,request,fingerprint,prompt,reply,error,state,source,updated_at) VALUES(?,?,?,?,?,NULL,NULL,'working','server',?)")
    .run(owner, serverChatId, serverReq, 'fp-server', 'Run on server', Date.now());

  // Simulate accounts pod restart by instantiating a fresh accountServer on the same SQLite DB
  accountServer({
    origin,
    accounts,
    google: { url: () => '', verify: async () => ({}) },
    broker: { async call() { return { ready: true }; }, async chat() { return { status: 'completed', reply: 'ok' }; } },
  });

  const macRow = accounts.db.prepare('SELECT state, error FROM workspace_turns WHERE request=?').get(macReq);
  const serverRow = accounts.db.prepare('SELECT state, error FROM workspace_turns WHERE request=?').get(serverReq);
  assert.equal(macRow.state, 'working', 'Mac-owned turn must stay working across server pod restart');
  assert.equal(macRow.error, null, 'Mac-owned turn must not receive a server-restart Workspace error');
  assert.equal(serverRow.state, 'interrupted', 'Server-owned working turn must still be marked interrupted on pod restart');
  assert.match(serverRow.error, /chat service restarted/i);

  // Even if a prior error existed on a mirrored turn, settling to completed with error omitted clears it
  accounts.db.prepare("UPDATE workspace_turns SET error='Stale prior error' WHERE request=?").run(macReq);
  const done = await api(cookie, `/api/agents/${agentId}/chats/${macChatId}/turns/${macReq}/mirror`, {
    method: 'PATCH',
    jsonBody: { state: 'completed', reply: 'Finished cleanly on Mac', clientId: 'mac-1' },
  });
  assert.equal(done.status, 200);
  const completedRow = accounts.db.prepare('SELECT state, reply, error FROM workspace_turns WHERE request=?').get(macReq);
  assert.equal(completedRow.state, 'completed');
  assert.equal(completedRow.reply, 'Finished cleanly on Mac');
  assert.equal(completedRow.error, null, 'Completing a mirrored turn must clear any stale error');
});

test('mobile avatar helpers crop, compress under 256 KB, and reject invalid files', async () => {
  assert.deepEqual(computeSquareCrop(4032, 3024), { sx: 504, sy: 0, side: 3024 });
  assert.deepEqual(computeSquareCrop(1080, 1920), { sx: 0, sy: 420, side: 1080 });
  assert.equal(chooseAvatarDimension(3024), 256);
  assert.equal(chooseAvatarDimension(96), 96);

  assert.equal(isSupportedImageFile({ name: 'IMG_001.HEIC', type: '' }), true);
  assert.equal(isSupportedImageFile({ name: 'avatar.png', type: 'image/png' }), true);
  assert.equal(isSupportedImageFile({ name: 'notes.txt', type: 'text/plain' }), false);

  const smallPng = 'data:image/png;base64,' + Buffer.from('tiny-png').toString('base64');
  const hugePng = 'data:image/png;base64,' + 'A'.repeat(MAX_AVATAR_BYTES + 100);
  const compactJpeg = 'data:image/jpeg;base64,' + Buffer.from('compact-jpeg').toString('base64');
  assert.equal(isValidAvatarDataUrl(smallPng), true);
  assert.equal(isValidAvatarDataUrl(hugePng), false);

  // Prefers 256x256 PNG when it fits
  let closed = false;
  const attempts1 = [];
  const pngOut = await normalizeAvatarFile(
    { name: 'photo.jpg', type: 'image/jpeg', size: 120_000 },
    {
      decode: async () => ({ source: 'bmp', width: 800, height: 600, close: () => { closed = true; } }),
      encodeCanvas: (_src, crop, size, mime, quality) => {
        attempts1.push({ crop, size, mime, quality });
        return smallPng;
      },
    },
  );
  assert.equal(pngOut, smallPng);
  assert.equal(closed, true);
  assert.deepEqual(attempts1, [{ crop: { sx: 100, sy: 0, side: 600 }, size: 256, mime: 'image/png', quality: undefined }]);

  // Falls back cleanly to JPEG when PNG exceeds 256 KB
  const attempts2 = [];
  const jpegOut = await normalizeAvatarFile(
    { name: 'noisy.heic', type: 'image/heic', size: 4_000_000 },
    {
      decode: async () => ({ source: 'bmp', width: 4032, height: 3024, close: () => {} }),
      encodeCanvas: (_src, _crop, size, mime, quality) => {
        attempts2.push({ size, mime, quality });
        return mime === 'image/jpeg' ? compactJpeg : hugePng;
      },
    },
  );
  assert.equal(jpegOut, compactJpeg);
  assert.equal(attempts2.at(-1).mime, 'image/jpeg');

  await assert.rejects(
    () => normalizeAvatarFile({ name: 'doc.pdf', type: 'application/pdf', size: 1000 }),
    /PNG, JPEG, HEIC, WebP, GIF, or SVG/i,
  );
  await assert.rejects(
    () => normalizeAvatarFile({ name: 'huge.png', type: 'image/png', size: 20 * 1024 * 1024 }),
    /15 MB/i,
  );
});

test('mobile PFP create, update, removal propagate over SSE and mobile UI serves avatar controls', async (t) => {
  const { api, request, signIn, openSSE } = await fixture(t);
  const cookie = await signIn('mobile-pfp');
  const sse = openSSE(cookie);
  await sse.ready;
  t.after(() => sse.close());

  const png1 = 'data:image/png;base64,' + Buffer.from('mobile-pfp-1').toString('base64');
  const png2 = 'data:image/png;base64,' + Buffer.from('mobile-pfp-2').toString('base64');

  // 1. Create agent with initial PFP from phone
  const created = await api(cookie, '/api/agents', {
    method: 'POST',
    jsonBody: { name: 'Photo Agent', avatarDataUrl: png1, clientId: 'web-phone-1' },
  });
  assert.equal(created.status, 201);
  assert.equal(created.json.agent.avatarDataUrl, png1);
  const agentId = created.json.agent.id;

  // 2. Replace PFP via PATCH -> SSE emits agent_upserted with png2
  const updated = await api(cookie, `/api/agents/${agentId}`, {
    method: 'PATCH',
    jsonBody: { avatarDataUrl: png2, clientId: 'web-phone-1' },
  });
  assert.equal(updated.status, 200);
  assert.equal(updated.json.agent.avatarDataUrl, png2);
  const upEv = await sse.waitFor(
    (e) => e.event === 'sync' && e.data.kind === 'agent_upserted' && e.data.agentId === agentId && e.data.payload.agent.avatarDataUrl === png2,
  );
  assert.equal(upEv.data.payload.agent.avatarDataUrl, png2);

  // 3. Remove PFP via PATCH { avatarDataUrl: null } -> SSE emits agent_upserted with null
  const removed = await api(cookie, `/api/agents/${agentId}`, {
    method: 'PATCH',
    jsonBody: { avatarDataUrl: null, clientId: 'web-phone-1' },
  });
  assert.equal(removed.status, 200);
  assert.equal(removed.json.agent.avatarDataUrl, null);
  const rmEv = await sse.waitFor(
    (e) => e.event === 'sync' && e.data.kind === 'agent_upserted' && e.data.agentId === agentId && e.data.payload.agent.avatarDataUrl === null,
  );
  assert.equal(rmEv.data.payload.agent.avatarDataUrl, null);

  // 4. Mobile UI HTML exposes PFP picker & remove controls in both New Agent and Agent Settings dialogs
  const html = await request('/', { headers: { cookie, 'user-agent': 'KolmogorIOS/1.0' } });
  assert.equal(html.status, 200);
  assert.match(html.body, /id="new-agent-avatar-file"/);
  assert.match(html.body, /id="agent-avatar-file"/);
  assert.match(html.body, /id="agent-avatar-remove"/);
  assert.match(html.body, /id="draft-agent-avatar"/);
});
