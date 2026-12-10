import test from 'node:test';
import assert from 'node:assert/strict';
import http from 'node:http';
import { Duplex } from 'node:stream';
import { once } from 'node:events';
import { randomUUID } from 'node:crypto';
import { setTimeout as delay } from 'node:timers/promises';
import { Accounts, workspaceFor } from '../identity.mjs';
import { accountServer } from '../server.mjs';
import { ConnectionProfiles } from '../profiles.mjs';

const origin = 'https://accounts.example.invalid';
const host = new URL(origin).host;

async function startFixture(t, { onCall, onChat }) {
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
      async call(ns, action, provider, code, extra) {
        return onCall(ns, action, provider, code, extra);
      },
      async chat(ns, turn, onDelta) {
        return onChat(ns, turn, onDelta);
      },
      display() {
        return new Duplex({
          read() {},
          write(_, __, done) {
            done();
          },
        });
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

  async function signIn(person) {
    const first = await request('/auth/google');
    const state = new URL(first.headers.location).searchParams.get('state');
    const loginCookie = first.headers['set-cookie'][0].split(';')[0];
    const done = await request('/oauth/callback?state=' + state + '&code=' + person, {
      headers: { cookie: loginCookie },
    });
    return done.headers['set-cookie'].find((c) => c.startsWith('__Host-kg_session=')).split(';')[0];
  }

  async function waitForSettled(cookie, agentId, chatId) {
    for (let i = 0; i < 60; i++) {
      const res = await request(`/api/agents/${agentId}/chats/${chatId}`, { headers: { cookie } });
      const data = JSON.parse(res.body);
      const last = data.chat.turns.at(-1);
      if (last && last.state !== 'working') return data.chat;
      await delay(10);
    }
    throw new Error('Timed out waiting for turn to settle');
  }

  return { request, signIn, waitForSettled, accounts };
}

test('empty agent adopts secondary profile, cross-provider models work cleanly, and threads stay profile-isolated', async (t) => {
  const primaryNs = workspaceFor('alice');
  const chatCalls = [];
  const modelCalls = [];
  const usageCalls = [];

  const { request, signIn, waitForSettled } = await startFixture(t, {
    async onCall(ns, action, provider) {
      if (action === 'chat-models') {
        modelCalls.push({ ns, provider });
        if (provider === 'codex') {
          return {
            account: ns === primaryNs ? 'primary@example.com' : 'work@example.com',
            plan: 'pro',
            models: [{ id: 'gpt-6.2-astra', name: 'GPT-6.2 Astra', isDefault: true }],
          };
        }
        if (provider === 'gemini') {
          return {
            models: [{ id: 'gemini/gemini-4-neon-xhigh', name: 'Gemini 4 Neon (XHigh)' }],
          };
        }
        if (provider === 'claude') {
          return {
            account: 'claude-primary@example.com',
            models: [{ id: 'claude/claude-sonnet-4-6', name: 'Claude Sonnet 4.6' }],
          };
        }
      }
      if (action === 'chat-usage') {
        usageCalls.push({ ns, provider });
        if (provider === 'gemini') {
          return {
            usage: {
              groups: [
                {
                  description: 'Models within this group: gemini-4-neon',
                  buckets: [{ window: '5h', remaining_fraction: 0.75 }],
                },
              ],
            },
          };
        }
        return { account: 'work@example.com', usage: {} };
      }
      return { ready: true };
    },
    async onChat(ns, turn) {
      chatCalls.push({ ns, turn });
      const isCodex = !turn.model?.includes('/');
      return {
        status: 'completed',
        thread: turn.thread || randomUUID(),
        model: turn.model,
        reply: `ok:${turn.model}:${ns === primaryNs ? 'primary' : 'secondary'}`,
        ...(isCodex ? { account: ns === primaryNs ? 'primary@example.com' : 'work@example.com' } : {}),
      };
    },
  });

  const alice = await signIn('alice');
  const bob = await signIn('bob');
  const formHeaders = { origin, cookie: alice, 'content-type': 'application/x-www-form-urlencoded' };
  const jsonHeaders = { origin, cookie: alice, 'content-type': 'application/json' };

  // 1. Add secondary OpenAI account & set it as default for Codex
  const addWork = await request('/api/profiles', {
    method: 'POST',
    headers: formHeaders,
    data: new URLSearchParams({ provider: 'codex', email: 'work@example.com' }).toString(),
  });
  assert.equal(addWork.status, 201);
  const workId = JSON.parse(addWork.body).id;

  const addOther = await request('/api/profiles', {
    method: 'POST',
    headers: formHeaders,
    data: new URLSearchParams({ provider: 'codex', email: 'other@example.com' }).toString(),
  });
  assert.equal(addOther.status, 201);
  const otherCodexId = JSON.parse(addOther.body).id;

  const selectDefault = await request('/api/profiles/select', {
    method: 'POST',
    headers: formHeaders,
    data: new URLSearchParams({ provider: 'codex', profile: workId }).toString(),
  });
  assert.equal(selectDefault.status, 200);

  // 2. Create a new empty agent (pre-creates an empty chat with profile='primary')
  const createdAgentRes = await request('/api/agents', {
    method: 'POST',
    headers: jsonHeaders,
    data: JSON.stringify({ name: 'Mobile Agent' }),
  });
  assert.equal(createdAgentRes.status, 201);
  const agent = JSON.parse(createdAgentRes.body).agent;
  const chatId = agent.activeChatId;

  // 3. Draft /api/chats/models returns ALL 3 providers (Codex via workId, Gemini/Claude via primary)
  const draftModelsRes = await request('/api/chats/models', { headers: { cookie: alice } });
  assert.equal(draftModelsRes.status, 200);
  const draftModels = JSON.parse(draftModelsRes.body);
  assert.deepEqual(
    draftModels.models.map((m) => m.id),
    ['gpt-6.2-astra', 'gemini/gemini-4-neon-xhigh', 'claude/claude-sonnet-4-6'],
  );
  assert.equal(draftModels.providers.codex.profile, workId);
  assert.equal(draftModels.providers.gemini.profile, 'primary');
  assert.equal(draftModels.providers.claude.profile, 'primary');
  assert.equal(draftModels.profilesByProvider.codex.selected, workId);

  // 4. First message on the empty agent adopts workId cleanly (NO 409 "different account profile"!)
  const send1 = await request(`/api/agents/${agent.id}/messages`, {
    method: 'POST',
    headers: jsonHeaders,
    data: JSON.stringify({
      request: randomUUID(),
      prompt: 'first turn on work openai',
      model: 'gpt-6.2-astra',
      profile: workId,
      browserMode: 'model',
    }),
  });
  assert.equal(send1.status, 202);
  const page1 = await waitForSettled(alice, agent.id, chatId);
  assert.equal(page1.turns[0].state, 'completed');
  assert.equal(page1.turns[0].reply, 'ok:gpt-6.2-astra:secondary');
  assert.notEqual(chatCalls[0].ns, primaryNs);
  assert.equal(chatCalls[0].turn.expectedEmail, 'work@example.com');

  // 5. GET /api/chats/models?chat=<id> on this Codex-bound chat STILL lists ALL 3 providers!
  const chatModelsRes = await request(`/api/chats/models?chat=${chatId}`, { headers: { cookie: alice } });
  assert.equal(chatModelsRes.status, 200);
  const chatModels = JSON.parse(chatModelsRes.body);
  assert.deepEqual(
    chatModels.models.map((m) => m.id),
    ['gpt-6.2-astra', 'gemini/gemini-4-neon-xhigh', 'claude/claude-sonnet-4-6'],
  );
  assert.equal(chatModels.profile, workId);
  assert.equal(chatModels.providers.codex.profile, workId);
  assert.equal(chatModels.providers.gemini.profile, 'primary');

  // 6. GET /api/chats/usage?chat=<id>&model=gemini/... succeeds (NO 404 "Account unavailable for this provider")
  const usageRes = await request(`/api/chats/usage?chat=${chatId}&model=${encodeURIComponent('gemini/gemini-4-neon-xhigh')}`, {
    headers: { cookie: alice },
  });
  assert.equal(usageRes.status, 200);
  assert.equal(JSON.parse(usageRes.body).windows[0].remaining, 75);
  assert.equal(usageCalls.at(-1).ns, primaryNs);

  // 7. Cross-provider send (Gemini on a Codex-bound chat) succeeds without 409 and starts fresh thread with context
  const send2 = await request(`/api/agents/${agent.id}/messages`, {
    method: 'POST',
    headers: jsonHeaders,
    data: JSON.stringify({
      request: randomUUID(),
      prompt: 'switch to gemini',
      model: 'gemini/gemini-4-neon-xhigh',
      browserMode: 'model',
    }),
  });
  assert.equal(send2.status, 202);
  const page2 = await waitForSettled(alice, agent.id, chatId);
  assert.equal(page2.turns[1].state, 'completed');
  assert.equal(page2.turns[1].reply, 'ok:gemini/gemini-4-neon-xhigh:primary');
  assert.equal(chatCalls[1].ns, primaryNs);
  assert.equal(chatCalls[1].turn.thread, null);
  assert.equal(JSON.parse(chatCalls[1].turn.context).turns.length, 1);

  // 8. Switching BACK to Codex runs in workId namespace with thread: null & transferred context
  const send3 = await request(`/api/agents/${agent.id}/messages`, {
    method: 'POST',
    headers: jsonHeaders,
    data: JSON.stringify({
      request: randomUUID(),
      prompt: 'back to codex',
      model: 'gpt-6.2-astra',
      browserMode: 'model',
    }),
  });
  assert.equal(send3.status, 202);
  const page3 = await waitForSettled(alice, agent.id, chatId);
  assert.equal(page3.turns[2].state, 'completed');
  assert.equal(page3.turns[2].reply, 'ok:gpt-6.2-astra:secondary');
  assert.notEqual(chatCalls[2].ns, primaryNs);
  assert.equal(chatCalls[2].turn.thread, null);
  assert.equal(chatCalls[2].turn.expectedEmail, 'work@example.com');
  assert.equal(JSON.parse(chatCalls[2].turn.context).turns.length, 2);

  // 9. Explicit conflicting same-provider profile override on non-empty chat is still rejected with 409
  const badOverride = await request(`/api/agents/${agent.id}/messages`, {
    method: 'POST',
    headers: jsonHeaders,
    data: JSON.stringify({
      request: randomUUID(),
      prompt: 'wrong codex profile',
      model: 'gpt-6.2-astra',
      profile: otherCodexId,
      browserMode: 'model',
    }),
  });
  assert.equal(badOverride.status, 409);

  // 10. Owner isolation still holds on /models and /usage
  assert.equal((await request(`/api/chats/models?chat=${chatId}`, { headers: { cookie: bob } })).status, 404);
  assert.equal(
    (await request(`/api/chats/usage?chat=${chatId}&model=gpt-6.2-astra`, { headers: { cookie: bob } })).status,
    404,
  );
});

test('primary account switch and mixed-case emails avoid false identity_mismatch while pinned bindings stay strict', async (t) => {
  const primaryNs = workspaceFor('alice');
  let primaryCodexEmail = 'OldUser@Example.COM';
  let secondaryCodexEmail = 'wrong@example.com';
  const chatCalls = [];

  const { request, signIn, waitForSettled } = await startFixture(t, {
    async onCall(ns, action, provider) {
      if (action === 'chat-models') {
        if (provider === 'codex') {
          return {
            account: ns === primaryNs ? primaryCodexEmail : secondaryCodexEmail,
            models: [{ id: 'gpt-6.2-astra', name: 'GPT-6.2 Astra', isDefault: true }],
          };
        }
        if (provider === 'gemini') {
          return { models: [{ id: 'gemini/gemini-4-neon-xhigh', name: 'Gemini 4 Neon (XHigh)' }] };
        }
        return { models: [] };
      }
      if (action === 'status') {
        return { ready: true, providers: { codex: 'connected', claude: 'disconnected', antigravity: 'disconnected', chrome: 'ready' } };
      }
      if (action === 'identity' && provider === 'codex') {
        return { account: ns === primaryNs ? primaryCodexEmail : secondaryCodexEmail };
      }
      if (action === 'switch' && provider === 'codex') {
        primaryCodexEmail = 'NewUser@Example.COM';
        return { connected: true };
      }
      return { ready: true };
    },
    async onChat(ns, turn) {
      chatCalls.push({ ns, turn });
      const actual = (ns === primaryNs ? primaryCodexEmail : secondaryCodexEmail).toLowerCase();
      if (turn.expectedEmail && actual !== turn.expectedEmail) {
        return { status: 'identity_mismatch' };
      }
      return {
        status: 'completed',
        thread: turn.thread || randomUUID(),
        model: turn.model,
        account: ns === primaryNs ? primaryCodexEmail : secondaryCodexEmail,
        reply: `replied-as:${actual}`,
      };
    },
  });

  const alice = await signIn('alice');
  const formHeaders = { origin, cookie: alice, 'content-type': 'application/x-www-form-urlencoded' };
  const jsonHeaders = { origin, cookie: alice, 'content-type': 'application/json' };

  // Create primary agent and run Turn 1 under mixed-case OldUser@Example.COM
  const agent = JSON.parse(
    (
      await request('/api/agents', {
        method: 'POST',
        headers: jsonHeaders,
        data: JSON.stringify({ name: 'Primary Agent' }),
      })
    ).body,
  ).agent;
  const chatId = agent.activeChatId;

  const t1 = await request(`/api/agents/${agent.id}/messages`, {
    method: 'POST',
    headers: jsonHeaders,
    data: JSON.stringify({ request: randomUUID(), prompt: 'turn 1', model: 'gpt-6.2-astra' }),
  });
  assert.equal(t1.status, 202);
  const p1 = await waitForSettled(alice, agent.id, chatId);
  assert.equal(p1.turns[0].state, 'completed');
  assert.equal(p1.turns[0].reply, 'replied-as:olduser@example.com');

  // Switch primary Codex account via Connections -> NewUser@Example.COM
  const sw = await request('/api/connections/codex/switch', { method: 'POST', headers: formHeaders });
  assert.equal(sw.status, 200);

  // /api/chats/models?chat=<id> must NOT report identity_mismatch on primary!
  const modelsAfterSwitch = JSON.parse(
    (await request(`/api/chats/models?chat=${chatId}`, { headers: { cookie: alice } })).body,
  );
  assert.equal(modelsAfterSwitch.providers.codex.status, 'connected');
  assert.ok(modelsAfterSwitch.models.some((m) => m.id === 'gpt-6.2-astra'));

  // Turn 2 on primary must reset thread to null, transfer history, and complete under newuser@example.com
  const t2 = await request(`/api/agents/${agent.id}/messages`, {
    method: 'POST',
    headers: jsonHeaders,
    data: JSON.stringify({ request: randomUUID(), prompt: 'turn 2', model: 'gpt-6.2-astra' }),
  });
  assert.equal(t2.status, 202);
  const p2 = await waitForSettled(alice, agent.id, chatId);
  assert.equal(p2.turns[1].state, 'completed');
  assert.equal(p2.turns[1].reply, 'replied-as:newuser@example.com');
  assert.equal(chatCalls[1].turn.thread, null);
  assert.equal(JSON.parse(chatCalls[1].turn.context).turns.length, 1);

  // Out-of-band primary switch (without calling /switch or /models): retries once with thread=null & context!
  primaryCodexEmail = 'ThirdUser@Example.COM';
  const t3 = await request(`/api/agents/${agent.id}/messages`, {
    method: 'POST',
    headers: jsonHeaders,
    data: JSON.stringify({ request: randomUUID(), prompt: 'turn 3', model: 'gpt-6.2-astra' }),
  });
  assert.equal(t3.status, 202);
  const p3 = await waitForSettled(alice, agent.id, chatId);
  assert.equal(p3.turns[2].state, 'completed');
  assert.equal(p3.turns[2].reply, 'replied-as:thirduser@example.com');
  // First attempt tried old thread with expectedEmail='newuser@example.com' -> identity_mismatch -> retried fresh
  assert.equal(chatCalls[2].turn.expectedEmail, 'newuser@example.com');
  assert.equal(chatCalls[3].turn.thread, null);
  assert.equal(chatCalls[3].turn.expectedEmail, undefined);
  assert.equal(JSON.parse(chatCalls[3].turn.context).turns.length, 2);

  // Pinned secondary provider_accounts binding STILL enforces strict identity_mismatch!
  const pinnedRes = await request('/api/profiles', {
    method: 'POST',
    headers: formHeaders,
    data: new URLSearchParams({ provider: 'codex', email: 'expected@example.com' }).toString(),
  });
  const pinnedId = JSON.parse(pinnedRes.body).id;
  const connRes = await request(`/api/connections?profile=${pinnedId}`, { headers: { cookie: alice } });
  assert.equal(JSON.parse(connRes.body).providers.codex, 'identity_mismatch');

  const pinnedModels = JSON.parse(
    (await request(`/api/chats/models?profile=${pinnedId}`, { headers: { cookie: alice } })).body,
  );
  assert.equal(pinnedModels.providers.codex.status, 'identity_mismatch');
  assert.ok(!pinnedModels.models.some((m) => m.provider === 'codex'));
  // Even while Codex has a mismatch on pinnedId, Gemini on primary remains selectable!
  assert.ok(pinnedModels.models.some((m) => m.id === 'gemini/gemini-4-neon-xhigh'));

  // Trying to send Codex on pinnedId while signed in as wrong@example.com fails with identity_mismatch
  const pinnedAgent = JSON.parse(
    (
      await request('/api/agents', {
        method: 'POST',
        headers: jsonHeaders,
        data: JSON.stringify({ name: 'Pinned Agent', profile: pinnedId }),
      })
    ).body,
  ).agent;
  await request(`/api/agents/${pinnedAgent.id}/messages`, {
    method: 'POST',
    headers: jsonHeaders,
    data: JSON.stringify({ request: randomUUID(), prompt: 'should fail', model: 'gpt-6.2-astra' }),
  });
  const pinnedPage = await waitForSettled(alice, pinnedAgent.id, pinnedAgent.activeChatId);
  assert.equal(pinnedPage.turns[0].state, 'failed');
  assert.match(pinnedPage.turns[0].error, /differs from the selected email/i);
});

test('a legacy Free conversation can select either owned Pro account and keep its transcript and queued account', async t => {
  const owner = workspaceFor('legacy');
  const astra = 'gpt-6.2-astra', luna = 'gpt-6-luna';
  const identities = new Map([[owner, 'free@example.com']]);
  const calls = [];
  const { request, signIn, waitForSettled, accounts } = await startFixture(t, {
    async onCall(ns, action, provider) {
      const account = identities.get(ns);
      if (provider !== 'codex') return {};
      if (action === 'chat-models') return { account, plan: ns === owner ? 'free' : 'pro',
        models: [{ id: ns === owner ? luna : astra, name: ns === owner ? 'Luna' : 'Astra', isDefault: true }] };
      if (action === 'chat-usage') return { account, usage: { rateLimits: {
        primary: { usedPercent: account === 'b@example.com' ? 100 : 12 }
      } } };
      return {};
    },
    async onChat(ns, turn) {
      calls.push({ ns, turn });
      return { status:'completed', model:turn.model, account:identities.get(ns),
        thread:turn.thread || randomUUID(), reply:'Answer ' + calls.length };
    }
  });
  const cookie = await signIn('legacy');
  const headers = { cookie, origin, 'content-type':'application/json' };
  const write = (path, method, data) => request(path, { method, headers, data:JSON.stringify(data) });
  const read = async path => JSON.parse((await request(path, { headers:{ cookie } })).body);
  const {agent} = JSON.parse((await write('/api/agents','POST',{name:'Old chat'})).body);
  const id = agent.activeChatId, path = '/api/agents/' + agent.id;
  const original = {request:randomUUID(), prompt:'Original question', model:luna};
  assert.equal((await write(path + '/messages','POST',original)).status,202);
  const old = (await waitForSettled(cookie,agent.id,id)).turns[0];
  // Existing rows on a migrated database have no new profile metadata.
  accounts.db.prepare('UPDATE workspace_turns SET effective_profile=NULL WHERE request=?').run(original.request);
  const profiles = new ConnectionProfiles(accounts.db);
  const [a,b] = ['a@example.com','b@example.com'].map(email => {
    const {id} = profiles.addProvider(owner,'codex',email);
    identities.set(profiles.namespace(owner,id),email);
    return id;
  });
  const catalog = () => read('/api/chats/models?accounts=1&chat=' + id);
  const before = await catalog();
  assert.deepEqual(before.codexAccounts.map(c => [c.profile,c.models[0].id,c.models[0].remaining]),
    [['primary',luna,88],[a,astra,88],[b,astra,0]]);
  assert.equal((await write(path,'PATCH',{chatId:id,model:astra,codexProfile:a})).status,200);
  assert.equal((await catalog()).providers.codex.profile,a);
  const msg = {request:randomUUID(),model:astra,codexProfile:a,prompt:'Follow up',browserMode:'primary'};
  assert.equal((await write(path + '/messages','POST',msg)).status,202);
  const after = await waitForSettled(cookie,agent.id,id);
  assert.deepEqual(after.turns[0],old);
  assert.equal(after.id,id);
  assert.equal(after.turns[1].state,'completed');
  assert.equal(after.turns[1].providerEmail,'a@example.com');
  assert.equal(calls[1].turn.expectedEmail,'a@example.com');
  assert.equal(calls[1].turn.thread,null);
  assert.equal(JSON.parse(calls[1].turn.context).turns[0].prompt,original.prompt);
  assert.equal((await write(path + '/messages','POST',msg)).status,202);
  assert.equal((await write(path + '/messages','POST',{...msg,codexProfile:b})).status,409);
  assert.equal((await write(path + '/messages','POST',original)).status,202);
  assert.equal((await write(path,'PATCH',{chatId:id,model:astra,codexProfile:randomUUID()})).status,404);
  assert.equal((await read('/api/chats/models')).providers.codex.profile,'primary');
  const syncPath = path + '/chats/' + id + '/queue';
  const item = {id:randomUUID(),text:'Queued follow-up',model:astra};
  await write(syncPath,'POST',{paused:true,items:[{...item,codexProfile:a,browserMode:'primary'}]});
  await write(syncPath,'POST',{paused:true,items:[item]});
  const queued = (await read(syncPath)).syncedQueue.items[0];
  assert.equal(queued.codexProfile,a);
  assert.equal(queued.browserMode,'primary');
  assert.equal(calls.length,2);
});
