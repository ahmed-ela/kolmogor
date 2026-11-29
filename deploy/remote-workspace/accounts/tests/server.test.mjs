import test from 'node:test';
import assert from 'node:assert/strict';
import http from 'node:http';
import { Duplex } from 'node:stream';
import { WebSocket } from 'ws';
import { once } from 'node:events';
import { Accounts, opaque, digest, workspaceFor } from '../identity.mjs';
import { accountServer } from '../server.mjs';

const origin = 'https://accounts.example.invalid',
  host = new URL(origin).host;
async function fixture(t, chatWorker) {
  const accounts = new Accounts(':memory:'),
    calls = [];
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
    admit: (claims) => claims.sub !== 'excluded',
    broker: {
      async call(...args) {
        calls.push(args);
        return { ready: true };
      },
      async chat(owner, turn, delta) {
        if (chatWorker) return chatWorker(owner, turn, delta);
        calls.push([owner, 'chat', turn]);
        return {status:'completed', thread:turn.thread || '10000000-0000-4000-8000-000000000001', reply:'hello'};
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
        }
      );
      req.on('error', reject);
      req.end(data);
    });
  }
  async function sign(person, challenge) {
    const first = await request('/auth/google' + (challenge ? '?challenge=' + challenge : ''));
    const state = new URL(first.headers.location).searchParams.get('state');
    const cookie = first.headers['set-cookie'][0].split(';')[0];
    return request('/oauth/callback?state=' + state + '&code=' + person, { headers: { cookie } });
  }
  const session = (reply) =>
    reply.headers['set-cookie'].find((cookie) => cookie.startsWith('__Host-kg_session=')).split(';')[0];
  return { request, sign, session, calls, port: server.address().port };
}

test('pausing a turn requires its owner and a same-origin POST', async t => {
  const { request,sign,session }=await fixture(t);
  const alice=session(await sign('alice')), bob=session(await sign('bob'));
  const key='20000000-0000-4000-8000-000000000012';
  const sent=await request('/api/chats',{method:'POST',headers:{origin,cookie:alice,'content-type':'application/json'},
    data:JSON.stringify({request:key,prompt:'Hi'})});
  assert.equal(sent.status,202);
  const path='/api/chats/'+JSON.parse(sent.body).id+'/turns/'+key+'/pause';
  assert.equal((await request(path,{method:'POST',headers:{origin}})).status,401);
  assert.equal((await request(path,{method:'POST',headers:{origin,cookie:bob}})).status,404);
  assert.equal((await request(path,{method:'POST',headers:{origin:'https://example.invalid',cookie:alice}})).status,403);
  assert.equal((await request(path,{method:'POST',headers:{origin,cookie:alice}})).status,200);
});

test('owner is determined on the server at every provider and workspace route', async (t) => {
  const { request, sign, session, calls } = await fixture(t);
  for (const who of ['alice', 'bob']) {
    const cookie = session(await sign(who));
    for (const path of ['/api/workspace?workspace=other', '/api/connections/claude/start']) {
      const reply = await request(path, {
        method: 'POST',
        headers: { origin, cookie },
        data: 'workspace=other',
      });
      assert.equal(reply.status, 200);
      assert.equal(calls.at(-1)[0], workspaceFor(who));
    }
  }
  assert.equal(calls.length, 4);
  assert.equal((await request('/api/workspace', { method: 'POST', headers: { origin } })).status, 401);
  assert.equal((await sign('excluded')).status, 403);
});
test('requests with a different origin or host cannot change a session', async (t) => {
  const { request, sign, session, calls } = await fixture(t),
    reply = await sign('alice'),
    cookie = session(reply);
  assert.match(reply.headers['set-cookie'][1], /HttpOnly; SameSite=Lax;.*Secure/);
  for (const bad of ['https://another.example', undefined]) {
    assert.equal(
      (
        await request('/auth/logout', {
          method: 'POST',
          headers: { cookie, ...(bad && { origin: bad }) },
        })
      ).status,
      403
    );
  }
  assert.equal(
    (await request('/api/me', { headers: { host: 'unrelated.example', cookie } })).status,
    421
  );
  assert.equal(
    (
      await request('/api/display', {
        headers: {
          cookie,
          origin: 'https://another.example',
          connection: 'Upgrade',
          upgrade: 'websocket',
        },
      })
    ).status,
    403
  );
  assert.equal(
    (await request('/api/me', { headers: { cookie } })).body,
    '{"email":"alice@example.invalid"}'
  );
  assert.equal(
    (await request('/auth/logout', { method: 'POST', headers: { origin, cookie } })).status,
    200
  );
  assert.equal((await request('/api/me', { headers: { cookie } })).body, '{"email":null}');
  assert.equal(calls.length, 0);
});
test('native return gives the app one proof-bound session without leaking the website session', async (t) => {
  const { request, sign } = await fixture(t);
  const verifier = opaque(),
    reply = await sign('alice', digest(verifier));
  const location = new URL(reply.headers.location);
  assert.equal(location.protocol, 'kolmogor-account:');
  assert.equal(reply.headers['set-cookie'].length, 1);
  const ticket = location.searchParams.get('ticket');
  const redeem = (v, from) =>
    request('/auth/redeem', {
      method: 'POST',
      headers: from ? { origin: from } : {},
      data: new URLSearchParams({ ticket, verifier: v }).toString(),
    });
  assert.equal((await redeem(verifier, 'https://elsewhere.example')).status, 403);
  assert.equal((await redeem(opaque())).status, 401);
  assert.equal((await redeem(verifier)).status, 303);
  assert.equal((await redeem(verifier)).status, 401);
});

test('signing out closes an already-open workspace screen', async (t) => {
  const { request, sign, session, port } = await fixture(t);
  const cookie = session(await sign('alice'));
  const ws = new WebSocket('ws://127.0.0.1:' + port + '/api/display', {
    headers: { host, origin, cookie },
  });
  await once(ws, 'open');
  const closed = once(ws, 'close', { signal: AbortSignal.timeout(4000) });
  await request('/auth/logout', { method: 'POST', headers: { origin, cookie } });
  await closed;
  assert.equal(ws.readyState, WebSocket.CLOSED);
});

test('repeated new sign-ins from one client yield a bounded retry, while another client can sign in', async (t) => {
  const { request } = await fixture(t);
  for (let i = 0; i < 12; i++)
    assert.equal(
      (await request('/auth/google', { headers: { 'cf-connecting-ip': '192.0.2.1' } })).status,
      303
    );
  const limited = await request('/auth/google', { headers: { 'cf-connecting-ip': '192.0.2.1' } });
  assert.equal(limited.status, 429);
  assert.equal(limited.headers['retry-after'], '300');
  assert.equal(
    (await request('/auth/google', { headers: { 'cf-connecting-ip': '192.0.2.2' } })).status,
    303
  );
});

test('private chat HTTP routes enforce the owner and origin before dispatching', async t => {
  const {request,sign,session,calls}=await fixture(t);
  const alice=session(await sign('alice')),bob=session(await sign('bob'));
  const message=JSON.stringify({request:'10000000-0000-4000-8000-000000000002',prompt:'hello',owner:'bob',thread:'untrusted'});
  const send=(path,cookie,site)=>request(path,{method:'POST',headers:{origin:site,cookie,'content-type':'application/json'},data:message});
  assert.equal((await request('/api/chats')).status,401);
  assert.equal((await request('/api/chats/models')).status,401);
  assert.equal((await send('/api/chats',alice,'https://elsewhere.invalid')).status,403);
  assert.equal(calls.length,0);
  const created=await send('/api/chats',alice,origin);
  assert.equal(created.status,202);
  const path='/api/chats/'+JSON.parse(created.body).id;
  assert.equal(calls[0][0],workspaceFor('alice'));assert.equal(calls[0][2].thread,null);
  assert.equal((await request(path,{headers:{cookie:bob}})).status,404);
  assert.equal((await send(path,bob,origin)).status,404);
  assert.equal((await request(path,{headers:{cookie:alice}})).status,200);
  assert.equal(JSON.parse((await request('/api/chats',{headers:{cookie:bob}})).body).chats.length,0);
  assert.equal(calls.length,1);
});

test('only the owner can subscribe to a turn and sign-out stops further preview delivery', async (t) => {
  const finish = Promise.withResolvers();
  let append;
  const {request,sign,session,port} = await fixture(t, async (_owner, _turn, onDelta) => {
    append = onDelta;
    append('already generated');
    await finish.promise;
    return {status:'interrupted'};
  });
  const alice = session(await sign('alice')), bob = session(await sign('bob'));
  const key = crypto.randomUUID();
  const receipt = await request('/api/chats',{method:'POST',headers:{cookie:alice,origin,'content-type':'application/json'},data:JSON.stringify({request:key,prompt:'Hi'})});
  const path = '/api/chats/'+JSON.parse(receipt.body).id+'/turns/'+key+'/events';
  assert.equal((await request(path,{headers:{cookie:bob}})).status,404);
  assert.equal((await request(path)).status,401);
  const stream = await new Promise((resolve,reject) => http.get(
    {host:'127.0.0.1',port,path,headers:{host,cookie:alice}},resolve).on('error',reject));
  const first = await once(stream,'data');
  assert.match(first[0].toString(),/event: snapshot/);
  assert.match(first[0].toString(),/already generated/);
  const next = once(stream,'data');
  append(' live text');
  assert.match((await next)[0].toString(),/event: delta/);
  await request('/auth/logout',{method:'POST',headers:{origin,cookie:alice}});
  let leaked = '';
  stream.on('data', chunk => { leaked += chunk; });
  const ended = once(stream,'end');
  append('private post-logout output');
  await ended;
  assert.equal(leaked,'');
  finish.resolve();
});
test('only the workspace owner can manage, view, or use a provider account', async t => {
  const {request,sign,session,calls}=await fixture(t);
  const alice=session(await sign('alice')), bob=session(await sign('bob'));
  const post=(path,cookie,form) => request(path,{method:'POST',headers:{origin,cookie},data:new URLSearchParams(form).toString()});
  const get=(path,cookie) => request(path,{headers:{cookie}});
  const created=await post('/api/profiles',alice,{label:'Work'});
  assert.equal(created.status,201);
  const {id}=JSON.parse(created.body);
  assert.equal((await post('/api/profiles',alice,{label:'work'})).status,409);
  assert.equal((await post('/api/profiles',alice,{label:'\u202eBad'})).status,400);
  assert.equal((await request('/api/profiles',{method:'POST',headers:{cookie:alice},data:'label=Other'})).status,403);
  assert.deepEqual(JSON.parse((await get('/api/profiles',bob)).body).profiles,[{id:'primary',label:'Primary'}]);
  assert.equal((await post('/api/profiles/select',bob,{profile:id})).status,404);
  for(const path of ['/api/connections','/api/chats/models'])
    assert.equal((await get(path+'?profile='+id,bob)).status,404);
  for(const path of ['/api/workspace','/api/connections/chrome/start','/api/connections/claude/authorize'])
    assert.equal((await post(path+'?profile='+id,bob,{})).status,404);
  assert.equal((await request('/api/chats/usage?model=fixture')).status,401);
  assert.equal((await get('/api/chats/usage?model=fixture&profile='+id,bob)).status,404);
  const ws=await request('/api/display?profile='+id,{headers:{cookie:bob,origin,connection:'Upgrade',upgrade:'websocket'}});
  assert.equal(ws.status,403);
  assert.equal(calls.length,0);
  assert.equal((await post('/api/profiles/select',alice,{profile:id})).status,200);
  assert.equal(JSON.parse((await get('/api/chats/models',alice)).body).profile,id);
  const target=calls[0][0];
  assert.match(target,/^kolmogor-ws-u-[a-f0-9]{40}$/);
  assert.notEqual(target,workspaceFor('alice'));
  for(const path of ['/api/workspace','/api/connections/antigravity/authorize']){
    assert.equal((await post(path+'?profile='+id,alice,{})).status,200);
    assert.equal(calls.at(-1)[0],target);
  }
});

test('the installed native Google chooser can link a non-pilot identity without granting it a workspace session',async t => {
  const {request,sign,session}=await fixture(t);
  const alice=session(await sign('alice')),bob=session(await sign('bob'));
  const get=(path,cookie)=>request(path,{headers:{cookie}});
  const marker=JSON.parse((await get('/api/profiles',alice)).body).connectMarker;
  const withMarker=cookie=>cookie+'; __Host-kg_connect='+marker;
  const proof=async()=>{
    const verifier=opaque(), response=await sign('excluded',digest(verifier));
    return {verifier,ticket:new URL(response.headers.location).searchParams.get('ticket')};
  };
  const redeem=(form,cookie)=>request('/auth/redeem',{method:'POST',headers:{origin,...(cookie && {cookie})},data:new URLSearchParams(form).toString()});
  assert.equal((await redeem(await proof())).status,403);
  assert.equal((await redeem(await proof(),alice)).status,409);
  assert.equal((await redeem(await proof(),withMarker(bob))).status,403);
  assert.equal((await get('/auth/google?connect=1',alice)).status,403);
  const challenge=await proof();
  assert.equal((await redeem({...challenge,verifier:opaque()},withMarker(alice))).status,401);
  const linked=await redeem(challenge,withMarker(alice));
  assert.equal(linked.status,303);
  assert.match(linked.headers.location,/^\/\?connected=[a-f\d-]{36}$/);
  assert.ok(linked.headers['set-cookie'].every(value=>!value.startsWith('__Host-kg_session=')));
  assert.equal((await redeem(challenge,withMarker(alice))).status,401);
  assert.equal((await redeem(await proof(),withMarker(alice))).headers.location,linked.headers.location);
  const profiles=JSON.parse((await get('/api/profiles',alice)).body);
  assert.deepEqual(profiles.profiles.map(row=>row.label),['Primary','excluded@example.invalid']);
  assert.equal(profiles.selected,'primary');
  assert.equal(JSON.parse((await get('/api/me',alice)).body).email,'alice@example.invalid');
  assert.equal(JSON.parse((await get('/api/profiles',bob)).body).profiles.length,1);
  assert.equal((await sign('excluded')).status,403);
});

test('ordinary browser linking requires the initiating session at the callback',async t=>{
  const {request,sign,session}=await fixture(t);
  const alice=session(await sign('alice')),bob=session(await sign('bob'));
  const read=(path,cookie)=>request(path,{headers:{cookie}});
  const marker=JSON.parse((await read('/api/profiles',alice)).body).connectMarker;
  const connect='; __Host-kg_connect='+marker;
  const begin=async()=>{
    const login=await read('/auth/google?connect=1',alice+connect);
    const state=new URL(login.headers.location).searchParams.get('state');
    return {path:'/oauth/callback?code=excluded&state='+state,login:'; '+login.headers['set-cookie'][0].split(';')[0]};
  };
  let attempt=await begin();
  assert.equal((await read(attempt.path,bob+connect+attempt.login)).status,403);
  attempt=await begin();
  assert.equal((await read(attempt.path,alice+attempt.login)).status,403);
  attempt=await begin();
  assert.equal((await read(attempt.path,alice+connect+attempt.login)).status,303);
  assert.equal(JSON.parse((await read('/api/profiles',alice)).body).profiles.length,2);
});

test('chat import HTTP endpoints enforce auth, origin, validation and per-workspace deduplication', async (t) => {
  const { request, sign, session, calls } = await fixture(t);
  const alice = session(await sign('alice'));
  const bob = session(await sign('bob'));
  const sourceOwner = 'c'.repeat(64);
  const sourceThread = '20000000-0000-4000-8000-000000000001';
  const payload = JSON.stringify({
    sourceOwner,
    sourceThread,
    title: 'Imported via HTTP',
    model: 'gpt-5.4',
    turns: [{ prompt: 'hello from codex', reply: 'saved on server', model: 'gpt-5.4' }],
  });

  assert.equal((await request('/api/chats/imports?sourceOwner=' + sourceOwner)).status, 401);
  assert.equal(
    (await request('/api/chats/import', { method: 'POST', headers: { origin, 'content-type': 'application/json' }, data: payload })).status,
    401,
  );
  assert.equal(
    (await request('/api/chats/import', { method: 'POST', headers: { origin: 'https://elsewhere.invalid', cookie: alice, 'content-type': 'application/json' }, data: payload })).status,
    403,
  );
  assert.equal(
    (await request('/api/chats/import', { method: 'POST', headers: { origin, cookie: alice, 'content-type': 'text/plain' }, data: payload })).status,
    415,
  );
  assert.equal((await request('/api/chats/imports?sourceOwner=bad', { headers: { cookie: alice } })).status, 400);

  const created = await request('/api/chats/import', {
    method: 'POST',
    headers: { origin, cookie: alice, 'content-type': 'application/json' },
    data: payload,
  });
  assert.equal(created.status, 201);
  const imported = JSON.parse(created.body);
  assert.equal(imported.created, true);

  const duplicate = await request('/api/chats/import', {
    method: 'POST',
    headers: { origin, cookie: alice, 'content-type': 'application/json' },
    data: payload,
  });
  assert.equal(duplicate.status, 200);
  assert.deepEqual(JSON.parse(duplicate.body), { id: imported.id, created: false });

  assert.deepEqual(
    JSON.parse((await request('/api/chats/imports?sourceOwner=' + sourceOwner, { headers: { cookie: alice } })).body),
    { threads: [sourceThread] },
  );
  assert.deepEqual(
    JSON.parse((await request('/api/chats/imports?sourceOwner=' + sourceOwner, { headers: { cookie: bob } })).body),
    { threads: [] },
  );
  assert.equal((await request('/api/chats/' + imported.id, { headers: { cookie: bob } })).status, 404);
  assert.equal(calls.length, 0);
});

test('chat queue sync HTTP endpoints enforce auth, origin, validation and per-owner isolation', async (t) => {
  const { request, sign, session } = await fixture(t);
  const alice = session(await sign('alice'));
  const bob = session(await sign('bob'));
  const chatKey = '30000000-0000-4000-8000-000000000001';
  const syncBody = JSON.stringify({
    paused: true,
    updatedAtMs: 5000,
    items: [{ id: 'q1', text: 'Persist across crash', status: 'queued' }],
  });

  assert.equal((await request('/api/chats/queues')).status, 401);
  assert.equal((await request('/api/chats/' + chatKey + '/queue', { method: 'POST', headers: { origin, 'content-type': 'application/json' }, data: syncBody })).status, 401);
  assert.equal((await request('/api/chats/' + chatKey + '/queue', { method: 'POST', headers: { origin: 'https://elsewhere.invalid', cookie: alice, 'content-type': 'application/json' }, data: syncBody })).status, 403);
  assert.equal((await request('/api/chats/' + chatKey + '/queue', { method: 'POST', headers: { origin, cookie: alice, 'content-type': 'text/plain' }, data: syncBody })).status, 415);
  assert.equal((await request('/api/chats/' + chatKey + '/queue', { method: 'POST', headers: { origin, cookie: alice, 'content-type': 'application/json' }, data: JSON.stringify({ paused: true, items: [{ id: 'x', text: '   ' }] }) })).status, 400);

  const synced = await request('/api/chats/' + chatKey + '/queue', {
    method: 'POST',
    headers: { origin, cookie: alice, 'content-type': 'application/json' },
    data: syncBody,
  });
  assert.equal(synced.status, 200);
  assert.equal(JSON.parse(synced.body).applied, true);
  assert.equal(JSON.parse((await request('/api/chats/queues', { headers: { cookie: alice } })).body).queues[chatKey].items[0].text, 'Persist across crash');
  assert.equal(JSON.parse((await request('/api/chats/' + chatKey + '/queue', { headers: { cookie: alice } })).body).items[0].text, 'Persist across crash');
  assert.deepEqual(JSON.parse((await request('/api/chats/queues', { headers: { cookie: bob } })).body).queues, {});
});
