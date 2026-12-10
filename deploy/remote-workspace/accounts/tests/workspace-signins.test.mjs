import test from 'node:test';
import assert from 'node:assert/strict';
import { once } from 'node:events';
import http from 'node:http';
import { Accounts, opaque, digest, workspaceFor } from '../identity.mjs';
import { accountServer } from '../server.mjs';

test('two verified logins share the primary workspace only after explicit review; unlink restores the original workspace', async t => {
  const accounts = new Accounts(':memory:');
  const calls = [];
  const origin = 'https://accounts.example.invalid';
  const server = accountServer({origin,accounts,
    admit: c => c.sub !== 'excluded',
    broker: {call: async owner => { calls.push(owner); return {}; }},
    google: {url: tx => 'https://accounts.google.com/?state='+tx.state,
      verify: async (code,tx) => ({sub:code,email:code+'@example.invalid',email_verified:true,nonce:tx.nonce})}
  });
  server.listen(0,'127.0.0.1'); await once(server,'listening');
  t.after(() => { server.closeAllConnections(); server.close(); accounts.db.close(); });
  const base = 'http://127.0.0.1:'+server.address().port;
  const req = (path,cookie='',method='GET',body,site=origin) => new Promise((resolve,reject) => {
    const request = http.request(base+path,{method,headers:{host:new URL(origin).host,origin:site,cookie}},res => {
      let text=''; res.setEncoding('utf8'); res.on('data',chunk => text+=chunk);
      res.on('end',() => resolve({status:res.statusCode,text:async()=>text,headers:{
        get:key=>res.headers[key],getSetCookie:()=>res.headers['set-cookie']??[]
      }}));
    });
    request.on('error',reject); request.end(body?.toString());
  });
  const field = (r,n) => r.headers.getSetCookie().find(c => c.startsWith('__Host-kg_'+n+'=')).split(';')[0];
  const callback = (state,code,cookies) => req('/oauth/callback?state='+state+'&code='+code,cookies);
  async function login(who,challenge) {
    const r = await req('/auth/google'+(challenge?'?challenge='+challenge:''));
    return callback(new URL(r.headers.get('location')).searchParams.get('state'),who,field(r,'login'));
  }
  const primary = field(await login('primary'),'session');
  const old = field(await login('other'),'session');
  const start = () => req('/sign-ins/start',primary,'POST');
  assert.equal((await req('/sign-ins',primary)).headers.get('referrer-policy'),'same-origin');
  assert.equal((await req('/sign-ins/start',primary,'POST',undefined,'null')).status,403);
  async function verify(r,who,cookie=primary) {
    const state = (await r.text()).match(/state=([A-Za-z0-9_-]+)/)[1];
    return callback(state,who,cookie+'; '+field(r,'login'));
  }
  const workspace = async cookie => {
    assert.equal((await req('/api/workspace',cookie,'POST')).status,200); return calls.at(-1);
  };
  assert.equal(await workspace(old),workspaceFor('other'));
  assert.equal((await req('/sign-ins/start',primary,'POST',undefined,'https://unrelated.invalid')).status,403);
  assert.equal((await verify(await start(),'other')).status,409);
  assert.equal((await verify(await start(),'primary',old)).status,403);
  assert.equal((await verify(await verify(await start(),'primary'),'excluded')).status,403);
  const review = await verify(await verify(await start(),'primary'),'other');
  const html = await review.text();
  assert.match(html,/No chats or connections will be moved/);
  const proof = 'proof='+html.match(/name="proof" value="([A-Za-z0-9_-]+)"/)[1];
  assert.equal(await workspace(old),workspaceFor('other'));
  assert.equal((await req('/sign-ins/confirm',old,'POST',proof)).status,409);
  assert.equal((await req('/sign-ins/confirm',primary,'POST',proof)).status,303);
  assert.equal((await req('/sign-ins/confirm',primary,'POST',proof)).status,409);
  assert.equal((await req('/api/workspace',old,'POST')).status,401);
  const other = field(await login('other'),'session');
  assert.equal(await workspace(other),workspaceFor('primary'));
  const verifier = opaque(), native = await login('other',digest(verifier));
  const ticket = new URL(native.headers.get('location')).searchParams.get('ticket');
  const redeemed = await req('/auth/redeem','','POST',new URLSearchParams({ticket,verifier}));
  assert.equal(await workspace(field(redeemed,'session')),workspaceFor('primary'));
  assert.equal((await req('/sign-ins/start',other,'POST')).status,403);
  assert.equal((await req('/sign-ins/remove',primary,'POST','alternate=other')).status,303);
  assert.equal((await req('/api/workspace',other,'POST')).status,401);
  assert.equal(await workspace(field(await login('other'),'session')),workspaceFor('other'));
});
