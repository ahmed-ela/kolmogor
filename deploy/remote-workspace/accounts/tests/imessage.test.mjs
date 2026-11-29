import test from 'node:test';
import assert from 'node:assert/strict';
import { createServer } from 'node:http';
import { randomUUID } from 'node:crypto';
import { DatabaseSync } from 'node:sqlite';
import { setTimeout as delay } from 'node:timers/promises';
import { WorkspaceChats } from '../chats.mjs';

async function fixture(t, model = 'gemini/test', repeat = false) {
  const db = new DatabaseSync(':memory:'), thread = randomUUID();
  const action = {tool:'imessage_send',recipient:'self',text:'Test from my workspace'};
  const chats = new WorkspaceChats(db, async (_profile, turn) => {
    if (!turn.thread || repeat) return {status:'action', model, thread, action};
    assert.equal(turn.imessage,true);
    assert.match(turn.prompt,/Delivery has not been verified/);
    return {status:'completed',model,thread,reply:'Submitted to Messages.'};
  }, ()=>assert.fail('Messages must never be routed to a CLI or terminal'));
  const bridge = chats.messages;
  const a = bridge.enroll('a'), b = bridge.enroll('b');
  const server = createServer((req,res)=>bridge.route(req.url,req,res,(code,data)=>{
    res.writeHead(code); res.end(JSON.stringify(data));
  }));
  await new Promise(resolve=>server.listen(0,'127.0.0.1',resolve));
  t.after(()=>{ server.closeAllConnections(); server.close(); db.close(); });
  const post = (op,token,body,headers) => fetch('http://127.0.0.1:'+server.address().port+'/api/devices/imessage/'+op,{
    method:'POST',headers:{authorization:'Bearer '+token,...headers},body:body && JSON.stringify(body)
  });
  const poll = async () => {
    const response = post('poll',a).then(r=>r.json());
    while (!bridge.waiting.has('a')) await delay(1);
    return {response};
  };
  return {chats,db,action,a,b,bridge,post,poll};
}

for (const model of ['gpt-test','gemini/test','claude/test']) {
  test(model+' sends the approved exact iMessage to the owner’s guest once', async t => {
    const {chats,action,a,b,post,poll} = await fixture(t,model);
    const {response} = await poll();
    const request=randomUUID(), {id} = chats.send('a',null,request,'Send a self-message.',model);
    const read = ()=>chats.read('a',id,Number.MAX_SAFE_INTEGER).turns[0];
    await delay(5);
    const pending=read().actions[0];
    assert.deepEqual(pending.action,action);
    assert.equal(pending.state,'pending');
    assert.equal(chats.actions.decide('b',id,request,pending.id,true),false);
    assert.equal(chats.actions.decide('a',id,request,pending.id,true),true);
    const job = await response;
    assert.deepEqual(Object.keys(job).sort(),['id','recipient','text']);
    assert.equal(job.text,action.text); assert.equal(job.recipient,'self');
    const receipt={id:job.id,status:'accepted'};
    assert.equal((await post('receipt',b,receipt)).status,409);
    assert.equal((await post('receipt',a,receipt)).status,200);
    assert.equal((await post('receipt',a,receipt)).status,409);
    await delay(5);
    assert.equal(read().state,'completed');
    assert.equal(read().reply,'Submitted to Messages.');
  });
}
test('unconfirmed sends stop without replay, other owners and revoked devices cannot claim', async t=>{
  const {bridge,a,b,poll,post,chats,db,action} = await fixture(t);
  bridge.receiptTimeout=40;
  assert.equal((await post('poll','wrong')).status,403);
  assert.equal((await post('poll',a,undefined,{origin:'https://example.org'})).status,403);
  const {response} = await poll();
  assert.equal((await bridge.send('b',action)).ok,false);
  assert.equal((await post('poll',a)).status,409);
  chats.actions.setMode('a','full');
  const {id}=chats.send('a',null,randomUUID(),'Send a self-message.','gemini/test');
  const job=await response;
  await delay(60);
  const [turn]=chats.read('a',id,Number.MAX_SAFE_INTEGER).turns;
  assert.equal(turn.actions.length,1); assert.equal(turn.actions[0].state,'unconfirmed');
  assert.equal((await post('receipt',a,{id:job.id,status:'accepted'})).status,409);
  assert.equal((await post('receipt',b,{id:job.id,status:'accepted'})).status,409);
  const old=await poll();
  try {
    db.prepare('DELETE FROM imessage_devices WHERE owner=?').run('a');
    bridge.enroll('a');
    assert.equal((await bridge.send('a',action)).ok,false);
    assert.equal((await post('poll',a)).status,403);
  } finally {bridge.waiting.get('a').finish(null); await old.response;}
});
test('an unpaired workspace cannot request a Messages send', async t=>{
  const {chats}=await fixture(t);
  const {id}=chats.send('unpaired',null,randomUUID(),'Send a self-message.','gemini/test');
  await delay(5);
  const [turn]=chats.read('unpaired',id,Number.MAX_SAFE_INTEGER).turns;
  assert.equal(turn.actions.length,0);assert.match(turn.error,/no paired/);
});
test('a repeated model request after acceptance cannot send a second copy',async t=>{
  const {chats,a,poll,post,bridge}=await fixture(t,'gpt-test',true);
  const {response}=await poll();
  assert.match(bridge.status('a').output,/connected and waiting/);
  assert.doesNotMatch(bridge.status('b').output,/connected and waiting/);
  chats.actions.setMode('a','full');
  const {id}=chats.send('a',null,randomUUID(),'Send once.','gpt-test');
  const job=await response;
  assert.equal((await post('receipt',a,{id:job.id,status:'accepted'})).status,200);
  await delay(5);
  const [turn]=chats.read('a',id,Number.MAX_SAFE_INTEGER).turns;
  assert.equal(turn.actions.length,1);assert.match(turn.error,/No second send/);
});
