import test from 'node:test';
import assert from 'node:assert/strict';
import { randomUUID } from 'node:crypto';
import { DatabaseSync } from 'node:sqlite';
import { setImmediate as tick } from 'node:timers/promises';
import { WorkspaceChats } from '../chats.mjs';

const model = 'gemini/test-model', command = {tool:'terminal',command:'printf fixture'};
function setup({mismatch=false,failTool=false}={}) {
  const db=new DatabaseSync(':memory:'), calls=[], actions=[], thread=randomUUID();
  const chats=new WorkspaceChats(db, async (owner,turn) => {
    calls.push(turn);
    if (!turn.prompt.startsWith('Kolmogor tool result')) return {status:'action',thread,model:mismatch?'gemini/other':model,action:command};
    assert.equal(turn.thread,thread);
    assert.ok(turn.prompt.includes('fixture-output'));
    return {status:'completed',thread,model,reply:'verified'};
  }, async (owner,action) => {
    assert.equal(owner,'alice'); actions.push(action);
    if (failTool) throw Error('Socket lost');
    return {ok:true,output:'fixture-output'};
  });
  return {chats,db,calls,actions};
}
function send(chats) {
  const request=randomUUID(), {id}=chats.send('alice',null,request,'run a command',model);
  const read=()=>chats.read('alice',id,Number.MAX_SAFE_INTEGER).turns[0];
  return {id,request,read};
}
test('restricted decisions bind the owner, chat, turn, exact pending action and single execution',async()=>{
  const {chats,actions}=setup(), {id,request,read}=send(chats);
  await tick();
  const [pending]=read().actions;
  assert.equal(pending.state,'pending'); assert.deepEqual(pending.action,command);
  for(const args of [['bob',id,request],['alice',randomUUID(),request],['alice',id,randomUUID()]])
    assert.equal(chats.actions.decide(...args,pending.id,true),false);
  chats.actions.setMode('alice','full'); // Existing approvals are never silently upgraded.
  assert.deepEqual(actions,[]);
  assert.equal(chats.actions.decide('alice',id,request,pending.id,true),true);
  assert.equal(chats.actions.decide('alice',id,request,pending.id,true),false);
  await tick();
  assert.deepEqual(actions,[command]);
  assert.equal(read().reply,'verified'); assert.equal(read().actions[0].state,'completed');
});
test('denial and expiry stop without dispatch or reprompt; full access is saved per workspace',async()=>{
  const {chats,actions,db}=setup();
  for(const deny of [true,false]) {
    chats.actions.timeout=deny?3000:10;
    const {id,request,read}=send(chats);
    await tick();
    if(deny) chats.actions.decide('alice',id,request,read().actions[0].id,false);
    else await new Promise(resolve=>setTimeout(resolve,25));
    await tick();
    assert.equal(read().state,'failed'); assert.equal(read().actions[0].state,deny?'denied':'expired');
    assert.deepEqual(actions,[]);
  }
  assert.equal(chats.actions.setMode('alice','anything'),false);
  chats.actions.setMode('alice','full');
  const reopened=new WorkspaceChats(db,chats.run,chats.actions.dispatch);
  assert.equal(reopened.actions.mode('alice'),'full'); assert.equal(reopened.actions.mode('bob'),'restricted');
  const {read}=send(reopened); await tick();
  assert.equal(read().reply,'verified'); assert.equal(actions.length,1);
});
test('mismatched model never dispatches; an uncertain side effect is not retried',async()=>{
  for (const options of [{mismatch:true},{failTool:true}]) {
    const {chats,actions,calls}=setup(options);chats.actions.setMode('alice','full');
    const {read}=send(chats); await tick();
    assert.equal(calls.length,1); assert.equal(actions.length,options.mismatch?0:1);
    assert.notEqual(read().state,'completed');
    if (options.failTool) assert.equal(read().actions[0].state,'unconfirmed');
  }
});

test('switching to Restricted before the next tool asks for that exact action', async () => {
  const db = new DatabaseSync(':memory:');
  const thread = randomUUID();
  const open = {tool:'browser_open', url:'https://example.org/'};
  const write = {tool:'terminal', command:'printf fixture > result.txt'};
  const dispatched = [];
  let calls = 0;
  const chats = new WorkspaceChats(db, async (_owner, turn) => {
    if (++calls === 1) return {status:'action', model, thread, action:open};
    assert.equal(turn.thread, thread);
    assert.match(turn.prompt, /opened tab/);
    return {status:'action', model, thread, action:write};
  }, async (owner, action) => {
    dispatched.push(action);
    chats.actions.setMode(owner, 'restricted');
    return {ok:true, output:'opened tab'};
  });
  chats.actions.setMode('alice', 'full');
  const {id, request, read} = send(chats);
  await tick();
  const [opened, pending] = read().actions;
  assert.equal(opened.state, 'completed');
  assert.equal(pending.state, 'pending');
  assert.deepEqual(pending.action, write);
  assert.equal(chats.actions.decide('alice', id, request, pending.id, false), true);
  await tick();
  assert.deepEqual(dispatched, [open]);
  assert.equal(read().actions[1].state, 'denied');
  assert.equal(calls, 2);
  db.close();
});


test('changing the default preserves account routing, approvals and file ownership through reopen', async () => {
  const db=new DatabaseSync(':memory:'), routes=[], actions=[], thread=randomUUID();
  const browser={tool:'browser_open',url:'https://example.org/'};
  const run=async (ns,turn) => {
    routes.push(ns);
    const action = turn.prompt === 'open' ? browser : turn.prompt === 'write' ? command : undefined;
    return action ? {status:'action',model,thread,action} : {status:'completed',model,thread,reply:'done'};
  };
  const dispatch=async (ns,action) => { actions.push([ns,action.tool]); return {ok:true,output:'receipt'}; };
  let chats=new WorkspaceChats(db,run,dispatch);
  const p=chats.profiles.add('alice','Work'), ns=chats.profiles.namespace('alice',p.id);
  const old=chats.send('alice',null,randomUUID(),'hello',model);
  await tick();
  db.prepare('UPDATE workspace_chats SET profile=NULL WHERE id=?').run(old.id);
  chats.profiles.select('alice',p.id);
  const key=randomUUID(), fresh=chats.send('alice',null,key,'open',model);
  await tick();
  assert.equal(chats.profileForChat('alice',old.id),'primary');
  assert.deepEqual(routes,['alice',ns]);
  const [approval]=chats.read('alice',fresh.id,1e9).turns[0].actions;
  chats.profiles.select('alice','primary');
  assert.equal(chats.actions.decide('bob',fresh.id,key,approval.id,true),false);
  assert.equal(chats.actions.decide('alice',fresh.id,key,approval.id,true),true);
  await tick();
  assert.deepEqual(chats.send('alice',null,key,'open',model),fresh);
  assert.deepEqual(chats.send('alice',null,key,'open',model,p.id),fresh);
  assert.throws(()=>chats.send('alice',null,key,'open',model,'primary'),{status:409});
  assert.throws(()=>chats.send('bob',null,randomUUID(),'open',model,p.id),{status:404});
  chats=new WorkspaceChats(db,run,dispatch);
  assert.equal(chats.profileForChat('alice',fresh.id),p.id);
  assert.throws(()=>chats.send('alice',fresh.id,randomUUID(),'write',model,'primary'),{status:409});
  chats.actions.setMode('alice','full');
  chats.send('alice',fresh.id,randomUUID(),'write',model);
  await tick();
  assert.deepEqual(actions,[[ns,'browser_open'],['alice','terminal']]);
  assert.deepEqual(routes,['alice',ns,ns,ns,ns]);
  db.close();
});
