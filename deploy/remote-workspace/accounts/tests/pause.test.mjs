import test from 'node:test';
import assert from 'node:assert/strict';
import { DatabaseSync } from 'node:sqlite';
import { randomUUID } from 'node:crypto';
import { setImmediate as tick } from 'node:timers/promises';
import { WorkspaceChats } from '../chats.mjs';

for (const model of ['codex-fixture','gemini/fixture','claude/fixture']) {
  test(model+' interrupts only its turn, keeps the partial answer and continues in the same chat',async()=>{
    const db=new DatabaseSync(':memory:'), calls=[], end=Promise.withResolvers(), id=randomUUID();
    const store=new WorkspaceChats(db,async(_owner,turn,delta,signal)=>{
      calls.push({turn,signal});
      if(calls.length===1){delta('First line.');await end.promise;delta('Discard late delta');}
      return {status:'completed',reply:'Done',model,thread:randomUUID()};
    });
    const {id:chat}=store.send('owner',null,id,'Write the draft',model);
    for(const [owner,target,request] of [['other',chat,id],['owner',randomUUID(),id],['owner',chat,randomUUID()]])
      assert.throws(()=>store.pause(owner,target,request),{status:404});
    store.pause('owner',chat,id); store.pause('owner',chat,id);
    assert.equal(calls[0].signal.aborted,true);
    assert.throws(()=>store.send('owner',chat,randomUUID(),'next',model),{status:409});
    end.resolve();await tick();
    const reopen=new WorkspaceChats(db,store.run);
    let [paused]=reopen.read('owner',chat,999).turns;
    assert.equal(paused.state,'paused');assert.equal(paused.reply,'First line.');
    assert.equal(reopen.read('owner',chat,999).model,model);
    const next=randomUUID();reopen.send('owner',chat,next,'New instructions',model);
    store.pause('owner',chat,id);
    await tick();
    assert.equal(calls[1].turn.thread,null);
    assert.equal(JSON.parse(calls[1].turn.context).turns[0].paused,true);
    assert.equal(calls[1].signal.aborted,false);
    const final=reopen.read('owner',chat,999).turns.at(-1);
    assert.equal(final.reply,'Done');assert.equal(final.state,'completed');
    reopen.pause('owner',chat,next);
    assert.equal(reopen.read('owner',chat,999).turns.at(-1).state,'completed');
    db.close();
  });
}
test('pause withdraws a pending approval; an action already dispatched keeps its real receipt',async()=>{
  for(const mode of ['restricted','full']){
    const db=new DatabaseSync(':memory:'), receipt=Promise.withResolvers(), request=randomUUID();
    let runs=0,actions=0;
    const store=new WorkspaceChats(db,async()=>{runs++;return {status:'action',thread:randomUUID(),
      model:'fixture',action:{tool:'terminal',command:'pwd'}};},async()=>{ actions++;return receipt.promise; });
    store.actions.setMode('a',mode);
    const {id}=store.send('a',null,request,'fixture','fixture');
    await tick();
    const action=store.actions.list('a',id,request)[0];
    store.pause('a',id,request);
    assert.equal(store.actions.decide('a',id,request,action.id,true),false);
    if(mode==='full'){
      assert.equal(store.read('a',id,999).turns[0].state,'working');
      receipt.resolve({ok:true,output:'/tmp'});
    }
    await tick();
    assert.equal(runs,1);assert.equal(actions,mode==='full'?1:0);
    assert.equal(store.actions.list('a',id,request)[0].state,mode==='full'?'completed':'cancelled');
    assert.equal(store.read('a',id,999).turns[0].state,'paused');db.close();
  }
});
test('a service restart during a pause retains the partial and starts the next turn from saved history',async()=>{
  const db=new DatabaseSync(':memory:'), model='fixture', thread=randomUUID();
  let run=0;
  const old=new WorkspaceChats(db,async(_owner,_turn,delta)=>{
    if(++run===1) return {status:'completed',model,thread,reply:'Before'};
    delta('Partial');return new Promise(()=>{});
  });
  const {id}=old.send('a',null,randomUUID(),'First',model);
  await tick();
  const key=randomUUID();old.send('a',id,key,'Second',model);old.pause('a',id,key);
  let next;
  const reopened=new WorkspaceChats(db,async(_o,turn)=>{next=turn;return {status:'completed',model,thread:randomUUID(),reply:'After'};});
  const row=reopened.read('a',id,999).turns.at(-1);
  assert.equal(row.state,'interrupted');assert.equal(row.reply,'Partial');assert.match(row.error,/restarted/);
  reopened.send('a',id,randomUUID(),'Next',model);await tick();
  assert.equal(next.thread,null);assert.equal(JSON.parse(next.context).turns[0].reply,'Before');
  db.close();
});
test('pause with a lost worker receipt reports uncertainty and retains the partial text',async()=>{
  const db=new DatabaseSync(':memory:'), receipt=Promise.withResolvers();
  const store=new WorkspaceChats(db,(_o,_t,publish)=>{publish('Saved');return receipt.promise;});
  const {id,request}=store.send('a',null,randomUUID(),'hello','fixture');
  store.pause('a',id,request);receipt.reject(Error('disconnect'));await tick();
  const [row]=store.read('a',id,999).turns;
  assert.equal(row.state,'interrupted');assert.equal(row.reply,'Saved');assert.match(row.error,/did not confirm/);
  db.close();
});
