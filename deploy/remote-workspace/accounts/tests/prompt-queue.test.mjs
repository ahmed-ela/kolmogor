import test from 'node:test';
import assert from 'node:assert/strict';
import { DatabaseSync } from 'node:sqlite';
import { randomUUID } from 'node:crypto';
import { mkdtempSync, rmSync } from 'node:fs';
import { join } from 'node:path';
import { tmpdir } from 'node:os';
import { setImmediate as tick } from 'node:timers/promises';
import { WorkspaceChats } from '../chats.mjs';

const all = Number.MAX_SAFE_INTEGER;
function worker() {
  const calls = [];
  const run = (owner,turn) => {
    const gate = Promise.withResolvers();
    calls.push({owner,turn,complete() {
      gate.resolve({status:'completed',model:turn.model,thread:turn.thread || randomUUID(),reply:turn.prompt,
        account:turn.expectedEmail});
    },fail() { gate.resolve({status:'failed'}); }});
    return gate.promise;
  };
  return {calls,run};
}
const send = (store,owner,chat,prompt,model='gpt-test',request=randomUUID(),profile) =>
  store.send(owner,chat,request,prompt,model,profile,undefined,undefined,true);

test('queues FIFO with stable receipts, owner, account and per-message model; binds the thread at dispatch', async () => {
  const db = new DatabaseSync(':memory:'), {calls,run} = worker(), store = new WorkspaceChats(db,run);
  const profile = store.profiles.addProvider('a','codex','first@example.invalid').id;
  const {id} = send(store,'a',null,'one','gpt-a',randomUUID(),profile);
  const request = randomUUID();
  const again = () => send(store,'a',id,'two','gpt-b',request);
  const receipt = again();
  send(store,'a',id,'three','gpt-c');
  store.profiles.select('a','primary','codex');
  assert.deepEqual(again(),receipt);
  assert.throws(()=>send(store,'a',id,'other','gpt-b',request), {status:409});
  assert.throws(()=>send(store,'b',id,'foreign'),{status:404});
  assert.throws(()=>store.read('b',id,all),{status:404});
  assert.equal(calls.length,1);
  assert.deepEqual(store.read('a',id,all).queue.map(x=>x.prompt),['two','three']);
  calls[0].complete(); await tick();
  const thread = calls[1].turn.thread;
  assert.ok(thread);
  assert.deepEqual(again(),receipt);
  calls[1].complete(); await tick();
  assert.equal(calls[2].turn.thread,thread);
  calls[2].complete(); await tick();
  assert.deepEqual(again(),receipt);
  assert.equal(calls.length,3);
  assert.ok(calls.every(c=>c.owner===store.profiles.namespace('a',profile) && c.turn.expectedEmail==='first@example.invalid'));
  const page=store.read('a',id,all);
  assert.deepEqual(page.queue,[]);
  assert.deepEqual(page.turns.map(t=>[t.reply,t.model]),[['one','gpt-a'],['two','gpt-b'],['three','gpt-c']]);
  db.close();
});

test('queued turns keep their selected Chrome profile when the next prompt switches browsers', async () => {
  const db = new DatabaseSync(':memory:'), {calls,run} = worker(), store = new WorkspaceChats(db,run);
  const profile = store.profiles.addProvider('a','codex','second@example.invalid').id;
  const first = send(store,'a',null,'one','gpt-test',randomUUID(),profile);
  const queue = (request, prompt, browser) => store.send('a',first.id,request,prompt,'gpt-test',profile,
    browser,'primary@example.invalid',true);
  const request = randomUUID();
  const second = queue(request,'two','primary');
  const third = queue(randomUUID(),'three','model');
  assert.deepEqual(queue(request,'two',undefined),second);
  assert.throws(() => queue(request,'two','model'),{status:409});
  assert.equal(store.read('a',first.id,all).browserMode,'model');
  assert.equal(calls.length,1);
  calls[0].complete(); await tick();
  assert.equal(store.browserForTurn('a',first.id,second.request),'primary');
  calls[1].complete(); await tick();
  assert.equal(store.browserForTurn('a',first.id,third.request),profile);
  assert.equal(store.browserForTurn('a',first.id,first.request),profile);
  assert.ok(calls.every(c => c.turn.expectedEmail === 'second@example.invalid'));
  calls[2].complete(); await tick();
  db.close();
});

test('two active chats per workspace, independent owners, and bounded undelivered messages', async () => {
  const db = new DatabaseSync(':memory:'), {calls,run}=worker(), store=new WorkspaceChats(db,run);
  const a=send(store,'a',null,'first'), b=send(store,'a',null,'parallel');
  send(store,'a',a.id,'follow-up');
  const c=send(store,'a',null,'waiting chat');
  send(store,'b',null,'independent');
  assert.deepEqual(calls.map(c=>c.turn.prompt),['first','parallel','independent']);
  assert.deepEqual(store.list('a',all).chats.map(c=>c.id),[c.id,a.id,b.id]);
  for(let i=0;i<30;i++) send(store,'a',a.id,'waiting '+i);
  assert.throws(()=>send(store,'a',a.id,'over limit'),{status:429});
  const duplicate=store.read('a',a.id,all).queue[0];
  send(store,'a',a.id,duplicate.prompt,duplicate.model,duplicate.request);
  calls[1].complete(); await tick();
  assert.deepEqual(calls.map(c=>c.turn.prompt),['first','parallel','independent','waiting chat']);
  calls[0].complete(); await tick();
  assert.equal(calls[4].turn.prompt,'follow-up');
  db.close();
});

test('restart drains unclaimed chats and holds uncertain follow-ups until their owner resumes',async(t)=>{
  const dir=mkdtempSync(join(tmpdir(),'kolmogor-queue-'));
  t.after(()=>rmSync(dir,{recursive:true,force:true}));
  const path=join(dir,'state.sqlite');
  let db=new DatabaseSync(path);
  const before=worker(), old=new WorkspaceChats(db,before.run);
  const chat=send(old,'a',null,'active').id;
  send(old,'a',null,'other active');
  const next=send(old,'a',chat,'only after review');
  const waiting=send(old,'a',null,'durable never dispatched').id;
  assert.equal(before.calls.length,2);
  db.close();
  db=new DatabaseSync(path);
  const {calls,run}=worker(), store=new WorkspaceChats(db,run);
  assert.equal(calls.length,1);
  assert.equal(calls[0].turn.prompt,'durable never dispatched');
  assert.equal(store.read('a',chat,all).turns[0].state,'interrupted');
  assert.equal(store.read('a',chat,all).queueHeld,true);
  assert.throws(()=>store.resumeQueue('b',chat,next.request),{status:404});
  assert.throws(()=>store.resumeQueue('a',chat,randomUUID()),{status:409});
  store.resumeQueue('a',chat,next.request);
  assert.throws(()=>store.resumeQueue('a',chat,next.request),{status:409});
  assert.deepEqual(calls.map(c=>c.turn.prompt),['durable never dispatched','only after review']);
  for(const call of calls) call.complete();
  await tick();
  assert.equal(store.read('a',waiting,all).turns[0].state,'completed');
  assert.deepEqual(store.read('a',chat,all).turns.map(t=>t.state),['interrupted','completed']);
  db.close();
});

test('a failed reply holds its own backlog while another chat can proceed',async()=>{
  const db=new DatabaseSync(':memory:'),{calls,run}=worker(),store=new WorkspaceChats(db,run);
  const {id}=send(store,'a',null,'fail'); const next=send(store,'a',id,'held');
  calls[0].fail(); await tick();
  assert.equal(store.read('a',id,all).queueHeld,true);
  send(store,'a',null,'other');
  assert.deepEqual(calls.map(c=>c.turn.prompt),['fail','other']);
  store.resumeQueue('a',id,next.request);
  assert.equal(calls[2].turn.prompt,'held');
  db.close();
});

test('unattended queues respect Restricted approval and denial holds the next prompt',async()=>{
  const db=new DatabaseSync(':memory:'), thread=randomUUID(), model='gemini/fixture', calls=[], dispatches=[];
  const store=new WorkspaceChats(db, async (_owner,turn)=>{
    calls.push(turn.prompt);
    if (turn.prompt==='needs approval')
      return {status:'action',thread,model,action:{tool:'terminal',command:'pwd'}};
    return {status:'completed',thread,model,reply:'done'};
  },async(_owner,action)=>{ dispatches.push(action); return {ok:true,output:'fixture'}; });
  const first=send(store,'a',null,'needs approval',model);
  const second=send(store,'a',first.id,'next',model);
  await tick();
  const page=store.read('a',first.id,all), action=page.turns[0].actions[0];
  assert.equal(action.state,'pending');
  assert.equal(page.queue[0].request,second.request);
  assert.deepEqual(calls,['needs approval']);
  assert.equal(store.actions.decide('other',first.id,first.request,action.id,true),false);
  assert.equal(store.actions.decide('a',first.id,first.request,action.id,false),true);
  await tick();
  assert.equal(store.read('a',first.id,all).queueHeld,true);
  assert.deepEqual(dispatches,[]);
  assert.deepEqual(calls,['needs approval']);
  store.resumeQueue('a',first.id,second.request);
  await tick();
  assert.deepEqual(calls,['needs approval','next']);
  db.close();
});
