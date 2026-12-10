import test from 'node:test';
import assert from 'node:assert/strict';
import http from 'node:http';
import { randomUUID } from 'node:crypto';
import { once } from 'node:events';
import { WebSocket } from 'ws';
import { Accounts, workspaceFor } from '../identity.mjs';
import { accountServer } from '../server.mjs';
import { WorkspaceAgents } from '../agents.mjs';
import {
  MAX_AVATAR_BYTES,
  computeSquareCrop,
  chooseAvatarDimension,
  isSupportedImageFile,
  isValidAvatarDataUrl,
  normalizeAvatarFile,
} from '../web/avatar.js';
import {
  MAX_QUEUE_ITEMS,
  normalizeQueuePromptText,
  appendQueueItem,
  editQueueItem,
  moveQueueItem,
  removeQueueItem,
  queueItemStatusLabel,
  queueBannerMessage,
  sanitizeSyncedQueueForWire,
} from '../web/queue.js';
import {
  formatWorkedFor,
  activityLabel,
  agentWorkingPreview,
  normalizeActivityItems,
  shouldShowActivityDisclosure,
} from '../web/activity.js';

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

test('mobile queue helpers normalize, append, edit, reorder, remove, and render status/banners', () => {
  assert.equal(normalizeQueuePromptText('   '), null);
  assert.equal(normalizeQueuePromptText('  Ship mobile queue  '), 'Ship mobile queue');

  let items = appendQueueItem([], 'First follow-up', { id: 'q1', model: 'gpt-5.4' });
  items = appendQueueItem(items, 'Second follow-up', { id: 'q2' });
  assert.equal(items.length, 2);
  assert.equal(items[0].model, 'gpt-5.4');
  assert.equal(items[1].status, 'queued');

  // Reorder down/up and bounds checks
  assert.equal(moveQueueItem(items, 'q1', -1), null);
  const reordered = moveQueueItem(items, 'q1', 1);
  assert.deepEqual(
    reordered.map((x) => x.id),
    ['q2', 'q1'],
  );

  // Edit clears non-uncertain failure back to queued
  const failedItems = [
    { id: 'q1', text: 'Broken', status: 'failed', error: 'Transient error', deliveryUncertain: false },
    { id: 'q2', text: 'Uncertain', status: 'failed', error: 'Restarted', deliveryUncertain: true },
  ];
  const edited = editQueueItem(failedItems, 'q1', 'Fixed prompt');
  assert.equal(edited[0].text, 'Fixed prompt');
  assert.equal(edited[0].status, 'queued');
  assert.equal(edited[0].error, null);
  assert.equal(queueItemStatusLabel(edited[0]), 'Queued');
  assert.equal(queueItemStatusLabel(edited[1]), 'Delivery uncertain');

  // Banners prioritize held > uncertain > failed > paused > working
  assert.match(queueBannerMessage({ items: edited, paused: true, queueHeld: true }), /Server queue is paused/i);
  assert.match(queueBannerMessage({ items: edited, paused: true }), /Delivery is uncertain/i);
  assert.match(queueBannerMessage({ items: [items[0]], paused: false, working: true, workingSource: 'mac' }), /Follow-ups will run automatically/i);
  assert.match(queueBannerMessage({ items: [items[0]], paused: false, working: true, workingSource: 'phone' }), /Follow-ups will run automatically/i);

  // Remove and wire sanitization
  const afterRemove = removeQueueItem(reordered, 'q2');
  assert.deepEqual(
    sanitizeSyncedQueueForWire(afterRemove),
    [{ id: 'q1', text: 'First follow-up', status: 'queued', error: null, deliveryUncertain: false, model: 'gpt-5.4' }],
  );

  // Enforces MAX_QUEUE_ITEMS cap
  const full = Array.from({ length: MAX_QUEUE_ITEMS }, (_, i) => ({ id: 'id-' + i, text: 'msg ' + i, status: 'queued' }));
  assert.throws(() => appendQueueItem(full, 'overflow'), /32 queued messages/i);
});

test('mobile queue endpoints resolve client_alias, broadcast live queue_updated SSE, and delete server queue items', async (t) => {
  const { accounts, api, request, signIn, openSSE } = await fixture(t);
  const cookie = await signIn('mobile-queue');
  const sse = openSSE(cookie);
  await sse.ready;
  t.after(() => sse.close());

  // 1. Create an agent and bind a model-switched client_alias (just like Mac does)
  const created = await api(cookie, '/api/agents', {
    method: 'POST',
    jsonBody: { name: 'Queue Agent', clientId: 'mac-client-1' },
  });
  assert.equal(created.status, 201);
  const agentId = created.json.agent.id;
  const chatId = created.json.agent.activeChatId;
  const aliasId = randomUUID();
  const rebind = await api(cookie, `/api/agents/${agentId}/chats/${chatId}/rebind`, {
    method: 'POST',
    jsonBody: { aliasId, clientId: 'mac-client-1' },
  });
  assert.equal(rebind.status, 200);

  // 2. Mac pushes a synced queue under its active aliasId via /api/chats/:alias/queue with X-Kolmogor-Client-ID
  const macPush = await api(cookie, `/api/chats/${aliasId}/queue`, {
    method: 'POST',
    headers: { 'x-kolmogor-client-id': 'mac-client-1' },
    jsonBody: {
      paused: true,
      updatedAtMs: 1000,
      items: [
        { id: 'mac-q1', text: 'Deploy staging', status: 'queued' },
        { id: 'mac-q2', text: 'Run smoke tests', status: 'queued' },
      ],
    },
  });
  assert.equal(macPush.status, 200);

  // SSE receives live queue_updated with canonical chatId, alias queueKey, originClientId, and queuedCount
  const macEv = await sse.waitFor(
    (e) => e.event === 'sync' && e.data.kind === 'queue_updated' && e.data.chatId === chatId && e.data.payload.items.length === 2,
  );
  assert.equal(macEv.data.originClientId, 'mac-client-1');
  assert.equal(macEv.data.payload.queueKey, aliasId);
  assert.equal(macEv.data.payload.paused, true);
  assert.equal(macEv.data.payload.queuedCount, 2);

  // GET /api/agents reports activeChat.queuedCount == 2 and conversation read returns syncedQueue
  const listed = await api(cookie, '/api/agents');
  assert.equal(listed.status, 200);
  const listedAgent = listed.json.agents.find((a) => a.id === agentId);
  assert.equal(listedAgent.activeChat.queuedCount, 2);

  const convo = await api(cookie, `/api/agents/${agentId}/chats/${chatId}`);
  assert.equal(convo.status, 200);
  assert.equal(convo.json.chat.syncedQueue.key, aliasId);
  assert.equal(convo.json.chat.syncedQueue.items.length, 2);

  // 3. Mobile edits, reorders, and unpauses via POST /api/agents/:agentId/chats/:chatId/queue
  const mobileEdit = await api(cookie, `/api/agents/${agentId}/chats/${chatId}/queue`, {
    method: 'POST',
    jsonBody: {
      clientId: 'web-phone-1',
      paused: false,
      items: [
        { id: 'mac-q2', text: 'Run smoke tests first', status: 'queued' },
        { id: 'mob-q3', text: 'Notify team', status: 'queued' },
      ],
    },
  });
  assert.equal(mobileEdit.status, 200);
  assert.equal(mobileEdit.json.syncedQueue.key, aliasId);
  assert.equal(mobileEdit.json.syncedQueue.paused, false);
  assert.deepEqual(
    mobileEdit.json.syncedQueue.items.map((x) => x.text),
    ['Run smoke tests first', 'Notify team'],
  );

  // Mac's GET /api/chats/queues sees the updated queue immediately under aliasId
  const queuesForMac = await api(cookie, '/api/chats/queues');
  assert.equal(queuesForMac.status, 200);
  assert.equal(queuesForMac.json.queues[aliasId].paused, false);
  assert.equal(queuesForMac.json.queues[aliasId].items[0].text, 'Run smoke tests first');

  // SSE also broadcasts mobile's edit with originClientId = web-phone-1
  const mobEv = await sse.waitFor(
    (e) => e.event === 'sync' && e.data.kind === 'queue_updated' && e.data.originClientId === 'web-phone-1',
  );
  assert.equal(mobEv.data.payload.paused, false);
  assert.equal(mobEv.data.payload.items[1].id, 'mob-q3');

  // 4. Seed a server-side workspace_prompt_queue row and delete it via DELETE /prompt-queue/:request
  const owner = workspaceFor('mobile-queue');
  const reqId = randomUUID();
  accounts.db
    .prepare('INSERT INTO workspace_prompt_queue(owner, chat, position, request, fingerprint, prompt, model) VALUES(?,?,1,?,?,?,?)')
    .run(owner, chatId, reqId, 'fp-server-queue-1', 'Server queued prompt', 'gpt-5.4');
  accounts.db.prepare('UPDATE workspace_chats SET queue_held=1 WHERE owner=? AND id=?').run(owner, chatId);

  const qRead = await api(cookie, `/api/agents/${agentId}/chats/${chatId}/queue`);
  assert.equal(qRead.status, 200);
  assert.equal(qRead.json.queue.length, 1);
  assert.equal(qRead.json.queueHeld, true);

  const qDel = await api(cookie, `/api/agents/${agentId}/chats/${chatId}/prompt-queue/${reqId}`, {
    method: 'DELETE',
  });
  assert.equal(qDel.status, 200);
  assert.equal(qDel.json.removed, true);
  assert.equal(qDel.json.queue.length, 0);
  assert.equal(qDel.json.queueHeld, false);

  // 5. Mobile UI HTML exposes the docked Up next queue panel controls
  const html = await request('/', { headers: { cookie, 'user-agent': 'KolmogorIOS/1.0' } });
  assert.equal(html.status, 200);
  assert.match(html.body, /id="chat-queue"/);
  assert.match(html.body, /id="queue-count"/);
  assert.match(html.body, /id="queue-toggle-pause"/);
  assert.match(html.body, /id="resume-queue"/);
  assert.match(html.body, /id="queue-disclosure"/);
});

test('thinking time and activity disclosure formatters match Desktop semantics', () => {
  assert.equal(formatWorkedFor(0), '0s');
  assert.equal(formatWorkedFor(14.9), '14s');
  assert.equal(formatWorkedFor(83), '1m 23s');
  assert.equal(formatWorkedFor(3665), '1h 1m');

  const now = 1_796_550_025_000;
  assert.equal(activityLabel({ state: 'working', startedAt: now - 14_000 }, now), 'Working for 14s');
  assert.equal(activityLabel({ state: 'working', startedAt: null }, now), 'Working…');
  assert.equal(activityLabel({ state: 'completed', workedForSeconds: 83.2 }, now), 'Worked for 1m 23s');
  assert.equal(agentWorkingPreview({ working: true, workingStartedAt: now - 9_000 }, now), 'Working for 9s');
  assert.equal(agentWorkingPreview({ working: true, workingStartedAt: null }, now), 'Working…');

  const items = normalizeActivityItems([
    { id: 'r1', kind: 'reasoning', title: 'Thinking', body: 'Checking queue sync' },
    { id: 't1', kind: 'tool', title: 'Ran tests', body: 'node --test', status: 'succeeded' },
    { kind: 'invalid', title: 'skip' },
  ]);
  assert.equal(items.length, 2);
  assert.equal(items[1].status, 'succeeded');
  assert.equal(shouldShowActivityDisclosure({ state: 'working' }), true);
  assert.equal(shouldShowActivityDisclosure({ state: 'completed', workedForSeconds: 4.5 }), true);
  assert.equal(shouldShowActivityDisclosure({ state: 'completed', activity: [] }), false);
});

test('live thinking time, activity items, and unified synced queue drain work identically across Mac and Phone', async (t) => {
  let releaseFirstTurn;
  const firstTurnGate = new Promise((resolve) => { releaseFirstTurn = resolve; });
  let brokerTurnIndex = 0;

  const { api, signIn, openSSE } = await fixture(t, {
    onBrokerChat: async (_ws, payload, append) => {
      brokerTurnIndex += 1;
      const idx = brokerTurnIndex;
      if (idx === 1) {
        await firstTurnGate;
      }
      append(`Reply #${idx}: ${payload.prompt}`);
      return {
        status: 'completed',
        thread: payload.thread || randomUUID(),
        reply: `Reply #${idx}: ${payload.prompt}`,
        model: payload.model || 'gpt-5.4',
      };
    },
  });

  const cookie = await signIn('parity-user');
  const sse = openSSE(cookie);
  await sse.ready;
  t.after(() => sse.close());

  // 1. Create an agent and mirror a live Mac turn with startedAt + reasoning/tool activity + workedForSeconds
  const created = await api(cookie, '/api/agents', {
    method: 'POST',
    jsonBody: { name: 'Parity Agent', clientId: 'mac-1' },
  });
  assert.equal(created.status, 201);
  const agentId = created.json.agent.id;
  const chatId = created.json.agent.activeChatId;
  const macReq = randomUUID();
  const macStartedAt = Date.now() - 12_000;

  const mStart = await api(cookie, `/api/agents/${agentId}/chats/${chatId}/turns/mirror`, {
    method: 'POST',
    jsonBody: {
      request: macReq,
      prompt: 'Check status',
      state: 'working',
      model: 'gpt-5.4',
      source: 'mac',
      startedAt: macStartedAt,
      clientId: 'mac-1',
    },
  });
  assert.equal(mStart.status, 200);

  const startEv = await sse.waitFor((e) => e.event === 'sync' && e.data.kind === 'turn_started' && e.data.request === macReq);
  assert.equal(startEv.data.payload.startedAt, macStartedAt);

  // Agents list exposes workingStartedAt while Mac turn is working
  const listWorking = await api(cookie, '/api/agents');
  const workingAgent = listWorking.json.agents.find((a) => a.id === agentId);
  assert.equal(workingAgent.activeChat.working, true);
  assert.equal(workingAgent.activeChat.workingStartedAt, macStartedAt);

  // Mac mirrors live reasoning + tool activity while working
  const mAct = await api(cookie, `/api/agents/${agentId}/chats/${chatId}/turns/${macReq}/mirror`, {
    method: 'PATCH',
    jsonBody: {
      state: 'working',
      startedAt: macStartedAt,
      activity: [
        { id: 'r1', kind: 'reasoning', title: 'Thinking', body: 'Inspecting deployment' },
        { id: 't1', kind: 'tool', title: 'kubectl get pods', body: 'kolmogor-control', status: 'running' },
      ],
      clientId: 'mac-1',
    },
  });
  assert.equal(mAct.status, 200);
  const deltaEv = await sse.waitFor(
    (e) => e.event === 'sync' && e.data.kind === 'turn_delta' && e.data.request === macReq && Array.isArray(e.data.payload.activity),
  );
  assert.equal(deltaEv.data.payload.activity.length, 2);
  assert.equal(deltaEv.data.payload.activity[0].body, 'Inspecting deployment');

  // Mac settles turn with workedForSeconds + final activity
  const mEnd = await api(cookie, `/api/agents/${agentId}/chats/${chatId}/turns/${macReq}/mirror`, {
    method: 'PATCH',
    jsonBody: {
      state: 'completed',
      reply: 'All pods healthy.',
      workedForSeconds: 18.4,
      activity: [
        { id: 'r1', kind: 'reasoning', title: 'Thinking', body: 'Inspecting deployment' },
        { id: 't1', kind: 'tool', title: 'kubectl get pods', body: 'kolmogor-control', status: 'succeeded' },
      ],
      clientId: 'mac-1',
    },
  });
  assert.equal(mEnd.status, 200);
  const settleEv = await sse.waitFor((e) => e.event === 'sync' && e.data.kind === 'turn_settled' && e.data.request === macReq);
  assert.equal(settleEv.data.payload.workedForSeconds, 18.4);
  assert.equal(settleEv.data.payload.activity[1].status, 'succeeded');

  // Conversation read persists startedAt, workedForSeconds, and activity
  const convAfterMac = await api(cookie, `/api/agents/${agentId}/chats/${chatId}`);
  const macTurn = convAfterMac.json.chat.turns.find((x) => x.request === macReq);
  assert.equal(macTurn.startedAt, macStartedAt);
  assert.equal(macTurn.workedForSeconds, 18.4);
  assert.equal(macTurn.activity.length, 2);

  // 2. Phone starts a server turn; while it runs, add/edit in the unified syncedQueue and verify server auto-drains it next!
  const phoneReq1 = randomUUID();
  const send1 = await api(cookie, `/api/agents/${agentId}/messages`, {
    method: 'POST',
    jsonBody: { request: phoneReq1, prompt: 'First phone turn', model: 'gpt-5.4', source: 'phone', queue: true },
  });
  assert.equal(send1.status, 202);
  const phoneStartEv = await sse.waitFor((e) => e.event === 'sync' && e.data.kind === 'turn_started' && e.data.request === phoneReq1);
  assert.ok(typeof phoneStartEv.data.payload.startedAt === 'number' && phoneStartEv.data.payload.startedAt > 0);

  // Queue two items in the unified syncedQueue while phone turn #1 is running
  const qPush = await api(cookie, `/api/agents/${agentId}/chats/${chatId}/queue`, {
    method: 'POST',
    jsonBody: {
      paused: false,
      items: [
        { id: 'u1', text: 'Queued follow-up one', status: 'queued', model: 'gpt-5.4' },
        { id: 'u2', text: 'Queued follow-up two', status: 'queued', model: 'gpt-5.4' },
      ],
    },
  });
  assert.equal(qPush.status, 200);

  // Edit item #1 from Desktop/Mobile before turn #1 finishes
  const qEdit = await api(cookie, `/api/agents/${agentId}/chats/${chatId}/queue`, {
    method: 'POST',
    jsonBody: {
      paused: false,
      items: [
        { id: 'u1', text: 'Edited follow-up one', status: 'queued', model: 'gpt-5.4' },
      ],
    },
  });
  assert.equal(qEdit.status, 200);

  // Release turn #1 -> server settles turn #1 with workedForSeconds, pops 'u1', broadcasts empty queue_updated, and runs 'Edited follow-up one'!
  releaseFirstTurn();
  const phone1Settled = await sse.waitFor((e) => e.event === 'sync' && e.data.kind === 'turn_settled' && e.data.request === phoneReq1);
  assert.equal(phone1Settled.data.payload.state, 'completed');
  assert.ok(typeof phone1Settled.data.payload.workedForSeconds === 'number' && phone1Settled.data.payload.workedForSeconds >= 0);

  const drainedQueueEv = await sse.waitFor(
    (e) => e.event === 'sync' && e.data.kind === 'queue_updated' && e.data.originClientId === 'server-queue-drain' && e.data.payload.items.length === 0,
  );
  assert.equal(drainedQueueEv.data.payload.items.length, 0);

  const followUpSettled = await sse.waitFor(
    (e) => e.event === 'sync' && e.data.kind === 'turn_settled' && e.data.payload.prompt === 'Edited follow-up one',
  );
  assert.equal(followUpSettled.data.payload.state, 'completed');
  assert.match(followUpSettled.data.payload.reply, /Edited follow-up one/);
});

test('Mac-mirrored working turns in other chats do not block mobile drain, and stale Mac turns auto-retire', async (t) => {
  const { api, signIn, openSSE, accounts } = await fixture(t, {
    onBrokerChat: async (_ns, turn) => ({
      status: 'completed',
      thread: randomUUID(),
      model: turn.model || 'gemini/gemini-4-neon-xhigh',
      reply: `Server answered: ${turn.prompt}`,
    }),
  });
  const cookie = await signIn('queue-user');
  const sse = openSSE(cookie);
  await sse.ready;
  t.after(() => sse.close());

  // Create 3 separate agents
  const a1 = (await api(cookie, '/api/agents', { method: 'POST', jsonBody: { name: 'Mac Chat 1' } })).json.agent;
  const a2 = (await api(cookie, '/api/agents', { method: 'POST', jsonBody: { name: 'Mac Chat 2' } })).json.agent;
  const a3 = (await api(cookie, '/api/agents', { method: 'POST', jsonBody: { name: 'Mobile Chat 3' } })).json.agent;

  // Start 2 active Mac-mirrored working turns in Agent 1 and Agent 2 (simulating 2 concurrent Mac turns / zombie Mac turn)
  const macReq1 = randomUUID();
  const macReq2 = randomUUID();
  assert.equal(
    (await api(cookie, `/api/agents/${a1.id}/chats/${a1.activeChatId}/turns/mirror`, {
      method: 'POST',
      jsonBody: { request: macReq1, prompt: 'Mac turn 1', state: 'working', source: 'mac', model: 'gemini/gemini-4-neon-xhigh' },
    })).status,
    200,
  );
  assert.equal(
    (await api(cookie, `/api/agents/${a2.id}/chats/${a2.activeChatId}/turns/mirror`, {
      method: 'POST',
      jsonBody: { request: macReq2, prompt: 'Mac turn 2', state: 'working', source: 'mac', model: 'gemini/gemini-4-neon-xhigh' },
    })).status,
    200,
  );

  // Now send a mobile message to idle Agent 3: must NOT get stuck in workspace_prompt_queue!
  const mobileReq = randomUUID();
  const sendRes = await api(cookie, `/api/agents/${a3.id}/messages`, {
    method: 'POST',
    jsonBody: { request: mobileReq, prompt: 'Hello from phone', model: 'gemini/gemini-4-neon-xhigh', source: 'phone', queue: true },
  });
  assert.equal(sendRes.status, 202);

  const settled = await sse.waitFor(
    (e) => e.event === 'sync' && e.data.kind === 'turn_settled' && e.data.request === mobileReq,
  );
  assert.equal(settled.data.payload.state, 'completed');
  assert.equal(settled.data.payload.reply, 'Server answered: Hello from phone');

  // Verify a mobile send on Agent 1 while Mac turn 1 is ACTIVE waits, then drains automatically once Mac turn 1 settles
  const queuedReq = randomUUID();
  assert.equal(
    (await api(cookie, `/api/agents/${a1.id}/messages`, {
      method: 'POST',
      jsonBody: { request: queuedReq, prompt: 'After Mac finishes', model: 'gemini/gemini-4-neon-xhigh', source: 'phone', queue: true },
    })).status,
    202,
  );
  const convBefore = await api(cookie, `/api/agents/${a1.id}/chats/${a1.activeChatId}`);
  assert.equal(convBefore.json.chat.queue.length, 1);

  assert.equal(
    (await api(cookie, `/api/agents/${a1.id}/chats/${a1.activeChatId}/turns/${macReq1}/mirror`, {
      method: 'PATCH',
      jsonBody: { state: 'completed', reply: 'Mac done', model: 'gemini/gemini-4-neon-xhigh' },
    })).status,
    200,
  );
  const drained = await sse.waitFor(
    (e) => e.event === 'sync' && e.data.kind === 'turn_settled' && e.data.request === queuedReq,
  );
  assert.equal(drained.data.payload.state, 'completed');
  assert.equal(drained.data.payload.reply, 'Server answered: After Mac finishes');

  // Age Mac turn 2 past staleMacMirrorMs (4 minutes ago) and verify listing agents auto-retires it
  const staleTs = Date.now() - 4 * 60_000;
  accounts.db.prepare('UPDATE workspace_turns SET updated_at=? WHERE request=?').run(staleTs, macReq2);
  // Also backdate in-memory heartbeat by calling GET /api/agents after forcing timestamp check via a fresh turn query:
  // Note: in-memory macLiveUpdated still holds recent timestamp in the same process, so simulate restart/stale read on a newly inserted stale turn:
  const staleReq = randomUUID();
  const a4 = (await api(cookie, '/api/agents', { method: 'POST', jsonBody: { name: 'Stale Mac Chat' } })).json.agent;
  accounts.db
    .prepare(
      `INSERT INTO workspace_turns(owner, chat, request, fingerprint, prompt, state, source, started_at, updated_at)
       VALUES(?, ?, ?, 'fp-stale', 'Orphaned Mac turn', 'working', 'mac', ?, ?)`,
    )
    .run(workspaceFor('queue-user'), a4.activeChatId, staleReq, staleTs, staleTs);
  const listRes = await api(cookie, '/api/agents');
  assert.equal(listRes.status, 200);
  const staleAgent = listRes.json.agents.find((ag) => ag.id === a4.id);
  assert.equal(staleAgent.activeChat.working, false);
});

test('mid-turn model switch is preserved across turn completion and honored by auto-drained queued follow-ups', async (t) => {
  let releaseFirst;
  const firstGate = new Promise((resolve) => { releaseFirst = resolve; });
  const receivedTurns = [];

  const { api, signIn, openSSE } = await fixture(t, {
    onBrokerChat: async (_ws, payload) => {
      receivedTurns.push({ prompt: payload.prompt, model: payload.model });
      if (receivedTurns.length === 1) {
        await firstGate;
      }
      return {
        status: 'completed',
        thread: payload.thread || randomUUID(),
        reply: `Answered (${payload.model}): ${payload.prompt}`,
        model: payload.model,
      };
    },
  });

  const cookie = await signIn('mid-turn-switch-user');
  const sse = openSSE(cookie);
  await sse.ready;
  t.after(() => sse.close());

  const created = await api(cookie, '/api/agents', {
    method: 'POST',
    jsonBody: { name: 'Switch Agent', model: 'gpt-5.4' },
  });
  assert.equal(created.status, 201);
  const agentId = created.json.agent.id;
  const chatId = created.json.agent.activeChatId;

  // 1. Start Turn 1 on gpt-5.4
  const req1 = randomUUID();
  const send1 = await api(cookie, `/api/agents/${agentId}/messages`, {
    method: 'POST',
    jsonBody: { request: req1, prompt: 'First turn', model: 'gpt-5.4', source: 'phone', queue: true },
  });
  assert.equal(send1.status, 202);
  await sse.waitFor((e) => e.event === 'sync' && e.data.kind === 'turn_started' && e.data.request === req1);

  // 2. Mid-turn, switch the agent/chat model to gemini/gemini-4-neon-xhigh
  const patch = await api(cookie, `/api/agents/${agentId}`, {
    method: 'PATCH',
    jsonBody: { model: 'gemini/gemini-4-neon-xhigh', chatId },
  });
  assert.equal(patch.status, 200);
  assert.equal(patch.json.agent.model, 'gemini/gemini-4-neon-xhigh');
  assert.equal(patch.json.agent.activeChat.model, 'gemini/gemini-4-neon-xhigh');

  // 3. Queue a follow-up while Turn 1 is still running (without item.model so fallback uses switched chat.model)
  const qRes = await api(cookie, `/api/agents/${agentId}/chats/${chatId}/queue`, {
    method: 'POST',
    jsonBody: {
      paused: false,
      items: [{ id: 'q-switch-1', text: 'Follow up on Gemini', status: 'queued' }],
    },
  });
  assert.equal(qRes.status, 200);
  assert.equal(receivedTurns.length, 1, 'Queued message must not run while Turn 1 is still in flight');

  // 4. Release Turn 1 -> settling Turn 1 must preserve the switched model and auto-drain follow-up on Gemini!
  releaseFirst();
  await sse.waitFor((e) => e.event === 'sync' && e.data.kind === 'turn_settled' && e.data.request === req1);
  const followUpSettled = await sse.waitFor(
    (e) => e.event === 'sync' && e.data.kind === 'turn_settled' && e.data.payload.prompt === 'Follow up on Gemini',
  );
  assert.equal(followUpSettled.data.payload.state, 'completed');
  assert.equal(followUpSettled.data.payload.model, 'gemini/gemini-4-neon-xhigh');
  assert.deepEqual(receivedTurns, [
    { prompt: 'First turn', model: 'gpt-5.4' },
    { prompt: 'Follow up on Gemini', model: 'gemini/gemini-4-neon-xhigh' },
  ]);

  const finalAgent = await api(cookie, `/api/agents/${agentId}`);
  assert.equal(finalAgent.json.agent.model, 'gemini/gemini-4-neon-xhigh');
  assert.equal(finalAgent.json.agent.activeChat.model, 'gemini/gemini-4-neon-xhigh');
});

test('Mac mirror update revives a prematurely retired turn and keeps server sends queued while heartbeats avoid delta noise', async (t) => {
  const brokerCalls = [];
  const { api, signIn, openSSE, accounts } = await fixture(t, {
    onBrokerChat: async (_ws, payload) => {
      brokerCalls.push(payload.prompt);
      return {
        status: 'completed',
        thread: payload.thread || randomUUID(),
        reply: `Server reply: ${payload.prompt}`,
        model: payload.model || 'gpt-5.4',
      };
    },
  });

  const cookie = await signIn('revive-mac-user');
  const sse = openSSE(cookie);
  await sse.ready;
  t.after(() => sse.close());

  const created = await api(cookie, '/api/agents', {
    method: 'POST',
    jsonBody: { name: 'Mac Live Agent', model: 'gemini/gemini-4-neon-xhigh' },
  });
  const agentId = created.json.agent.id;
  const chatId = created.json.agent.activeChatId;
  const macReq = randomUUID();

  // Seed a Mac-mirrored turn whose last update is older than staleMacMirrorMs (simulating >3 min quiet build)
  const staleTs = Date.now() - 4 * 60_000;
  accounts.db
    .prepare(
      `INSERT INTO workspace_turns(owner, chat, request, fingerprint, prompt, state, requested_model, model, source, started_at, updated_at)
       VALUES(?, ?, ?, 'fp-revive-mac', 'Long Mac task', 'working', 'gemini/gemini-4-neon-xhigh', 'gemini/gemini-4-neon-xhigh', 'mac', ?, ?)`,
    )
    .run(workspaceFor('revive-mac-user'), chatId, macReq, staleTs, staleTs);
  const retiredRead = await api(cookie, `/api/agents/${agentId}/chats/${chatId}`);
  assert.equal(retiredRead.json.chat.turns.at(-1).state, 'interrupted');

  // Mac resumes streaming -> server revives turn back to working and publishes turn_started + turn_delta
  const revived = await api(cookie, `/api/agents/${agentId}/chats/${chatId}/turns/${macReq}/mirror`, {
    method: 'PATCH',
    jsonBody: {
      state: 'working',
      reply: 'Still running on Mac…',
      clientId: 'mac-1',
    },
  });
  assert.equal(revived.status, 200);
  const revivedStart = await sse.waitFor(
    (e) => e.event === 'sync' && e.data.kind === 'turn_started' && e.data.request === macReq && e.data.payload.reply === 'Still running on Mac…',
  );
  assert.equal(revivedStart.data.payload.state, 'working');

  const convAfterRevive = await api(cookie, `/api/agents/${agentId}/chats/${chatId}`);
  assert.equal(convAfterRevive.json.chat.turns.at(-1).state, 'working');
  assert.equal(convAfterRevive.json.chat.turns.at(-1).error, null);

  // Pure keepalive heartbeat updates updated_at without breaking working state
  const beforeHb = accounts.db.prepare('SELECT updated_at FROM workspace_turns WHERE request=?').get(macReq).updated_at;
  const hb = await api(cookie, `/api/agents/${agentId}/chats/${chatId}/turns/${macReq}/mirror`, {
    method: 'PATCH',
    jsonBody: { state: 'working', clientId: 'mac-1' },
  });
  assert.equal(hb.status, 200);
  const afterHb = accounts.db.prepare('SELECT updated_at FROM workspace_turns WHERE request=?').get(macReq).updated_at;
  assert.ok(afterHb >= beforeHb);

  // A follow-up sent via /messages while revived Mac turn is working must queue, NOT run immediately
  const followReq = randomUUID();
  const followSend = await api(cookie, `/api/agents/${agentId}/messages`, {
    method: 'POST',
    jsonBody: { request: followReq, prompt: 'Wait for revived Mac turn', model: 'gpt-5.4', source: 'phone', queue: true },
  });
  assert.equal(followSend.status, 202);
  assert.equal(brokerCalls.length, 0, 'Follow-up must stay queued while revived Mac turn is still working');

  // Finish Mac turn -> follow-up drains now
  const finished = await api(cookie, `/api/agents/${agentId}/chats/${chatId}/turns/${macReq}/mirror`, {
    method: 'PATCH',
    jsonBody: { state: 'completed', reply: 'Mac finished!', clientId: 'mac-1' },
  });
  assert.equal(finished.status, 200);
  const followSettled = await sse.waitFor(
    (e) => e.event === 'sync' && e.data.kind === 'turn_settled' && e.data.request === followReq,
  );
  assert.equal(followSettled.data.payload.state, 'completed');
  assert.deepEqual(brokerCalls, ['Wait for revived Mac turn']);
});

test('sync retries and a synthetic agent cannot restore or take a deleted chat', async t => {
  const { signIn, api } = await fixture(t, { seedLegacy: true });
  const cookie = await signIn('alice');
  const [original] = (await api(cookie, '/api/agents')).json.agents;
  const id = original.id, chat = original.activeChatId, alias = randomUUID();
  const put = (id, data) => api(cookie, '/api/agents/' + id, { method: 'PUT', jsonBody: data });
  assert.equal((await put(id, { activeChatId: chat, activeChatAlias: alias })).status, 200);
  const before = (await api(cookie, '/api/chats/' + chat)).json.turns;
  await api(cookie, '/api/agents/' + id, { method: 'DELETE' });
  assert.equal((await put(id, { force: true, updatedAt: Date.now() + 86_400_000 })).json.skippedDeleted, true);
  for (const activeChatId of [chat, alias]) {
    assert.equal((await put(randomUUID(), { activeChatId })).status, 409);
  }
  assert.equal((await api(cookie, '/api/agents', { method: 'POST', jsonBody: { id, name: 'retry' } })).status, 409);
  assert.deepEqual((await api(cookie, '/api/agents')).json.agents, []);
  assert.deepEqual((await api(cookie, '/api/chats/' + chat)).json.turns, before);
});

test('startup retires only the synthetic duplicate and retains its transcript across restarts', async t => {
  const { accounts, signIn, api } = await fixture(t, { seedLegacy: true });
  const cookie = await signIn('alice'), owner = workspaceFor('alice');
  const db = accounts.db;
  const [live] = (await api(cookie,'/api/agents')).json.agents;
  const phantom = (await api(cookie,'/api/agents',{method:'POST',jsonBody:{name:'[KOLMOGOR_MODEL_SWITCH_HANDOFF_V1] old'}})).json.agent;
  const original = (await api(cookie,'/api/agents',{method:'POST',jsonBody:{name:'Old agent'}})).json.agent;
  await api(cookie,'/api/agents/'+original.id,{method:'DELETE'});
  db.prepare('UPDATE workspace_agents SET active_chat_id=? WHERE owner=? AND id=?').run(phantom.activeChatId,owner,original.id);
  db.prepare('INSERT INTO workspace_turns(owner,chat,request,fingerprint,prompt,reply,state) VALUES(?,?,?,?,?,?,?)')
    .run(owner,phantom.activeChatId,randomUUID(),'seed','Saved question','Saved answer','completed');
  const turns = () => db.prepare('SELECT * FROM workspace_turns WHERE owner=? ORDER BY seq').all(owner);
  const before = turns();
  for (let i=0; i<2; i++) {
    new WorkspaceAgents(db, {});
    assert.deepEqual((await api(cookie,'/api/agents')).json.agents.map(a=>a.id),[live.id]);
    assert.deepEqual(turns(),before);
  }
});

test('background imports preserve the active chat and suppress standalone model-switch replays', async t => {
  const { signIn, api, accounts } = await fixture(t);
  const cookie = await signIn('alice');
  const made = (await api(cookie,'/api/agents',{method:'POST',jsonBody:{name:'Real agent'}})).json.agent;
  const other = randomUUID(), alias = randomUUID();
  const put = (id,body) => api(cookie,'/api/agents/'+id,{method:'PUT',jsonBody:body});
  await put(made.id,{activeChatId:made.activeChatId,activeChatAlias:alias});
  const updated = await put(made.id,{activeChatId:other,name:'Real agent',force:true});
  assert.equal(updated.json.agent.activeChatId,made.activeChatId);
  assert.ok(updated.json.agent.history.some(h=>h.id===other));
  const generated = '[KOLMOGOR_MODEL_SWITCH_HANDOFF_V1]\nThe user switched models mid-conversation';
  const synthetic = randomUUID();
  assert.equal((await put(synthetic,{activeChatId:synthetic,name:generated})).status,409);
  const legacy = (await api(cookie,'/api/agents',{method:'POST',jsonBody:{id:synthetic,activeChatId:synthetic,name:'Legacy replay'}})).json.agent;
  accounts.db.prepare('UPDATE workspace_agents SET name=? WHERE id=?').run(generated,legacy.id);
  const owner = workspaceFor('alice');
  const db = accounts.db;
  db.prepare('UPDATE workspace_agents SET active_chat_id=? WHERE owner=? AND id=?').run(other,owner,made.id);
  for (const chat of [made.activeChatId,other]) {
    db.prepare("INSERT INTO workspace_agent_events(owner,kind,agent_id,chat_id,payload,created_at) VALUES(?,'agent_upserted',?,?,?,?)")
      .run(owner,made.id,chat,JSON.stringify({agent:{activeChatId:chat}}),Date.now());
  }
  new WorkspaceAgents(db,{readQueue: () => ({updatedAtMs:0,items:[],paused:false})});
  const list = (await api(cookie,'/api/agents?includeDeleted=1')).json.agents;
  assert.equal(list.find(a=>a.id===legacy.id).deleted,true);
  assert.equal(list.find(a=>a.id===made.id).activeChatId,made.activeChatId);
  assert.equal((await api(cookie,'/api/chats/'+synthetic)).status,200);
});

test('runtime ownership survives renamed threads, alias rotations, restart and stale imports', async t => {
  const { accounts, signIn, api } = await fixture(t, { seedLegacy: true });
  const cookie = await signIn('alice');
  const [agent] = (await api(cookie, '/api/agents')).json.agents;
  const agentID = agent.id, chatID = agent.activeChatId;
  const origin = { agentID, chatID };
  const row = await api(cookie, '/api/chats/' + chatID);
  const [first, second] = [randomUUID(), randomUUID()];
  const write = (path, method, jsonBody) => api(cookie, '/api/agents' + path, { method, jsonBody });
  for (const aliasId of [first, second, first, second]) {
    assert.equal((await write('/' + agentID + '/chats/' + chatID + '/rebind', 'POST', { aliasId })).status, 200);
  }
  new WorkspaceAgents(accounts.db, {});
  const title = 'A completely different generated title';
  for (const alias of [first, second]) {
    const bogus = randomUUID();
    assert.equal((await write('/' + bogus, 'PUT', { activeChatId: alias, name: title })).status, 409);
    assert.equal((await write('', 'POST', { id: bogus, activeChatId: alias, name: title })).status, 409);
    assert.equal((await write('/' + bogus + '/chats/' + alias + '/turns/backfill', 'POST', { turns: [] })).status, 409);
  }
  const runtime = randomUUID(), wrong = '/' + runtime + '/chats/' + runtime;
  const handoff = { handoffOrigin: origin, title, agentName: title };
  assert.equal((await write('', 'POST', { ...handoff, name: title })).status, 409);
  assert.equal((await write('/' + runtime, 'PUT', { ...handoff, activeChatId: runtime })).status, 409);
  assert.equal((await write(wrong + '/turns/mirror', 'POST', { ...handoff, request: randomUUID(), prompt: 'continued' })).status, 409);
  assert.equal((await write(wrong + '/turns/backfill', 'POST', { ...handoff, turns: [] })).status, 409);
  assert.equal((await write('/' + agentID, 'PUT', { ...handoff, activeChatId: chatID, activeChatAlias: second })).status, 200);
  assert.equal((await write('/' + agentID, 'PUT', { handoffOrigin: {}, activeChatId: chatID })).status, 400);
  assert.deepEqual((await api(cookie, '/api/agents')).json.agents.map(a => a.id), [agentID]);
  const removed = await api(cookie, '/api/agents/' + agentID, { method: 'DELETE' });
  assert.ok(removed.json.chatIds.includes(first) && removed.json.chatIds.includes(second));
  assert.equal((await write('/' + runtime, 'PUT', { activeChatId: first })).status, 409);
  assert.deepEqual((await api(cookie, '/api/chats/' + chatID)).json.turns, row.json.turns);
});
