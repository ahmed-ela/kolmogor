import test from 'node:test';
import assert from 'node:assert/strict';
import { DatabaseSync } from 'node:sqlite';
import { randomUUID } from 'node:crypto';
import { WorkspaceChats } from '../chats.mjs';

test('isolates provider defaults, validates send ownership and keeps the original identity after Primary reauthenticates', async () => {
  const db=new DatabaseSync(':memory:'), log=[];
  const chats=new WorkspaceChats(db,async(ns,turn)=>{
    log.push([ns,turn.expectedEmail]);
    return {status:'completed',thread:turn.thread || randomUUID(),model:turn.model,account:turn.expectedEmail,reply:'hi'};
  });
  const p=chats.profiles, owner='A', email='second@example.invalid';
  const openai=p.addProvider(owner,'codex',email), claude=p.addProvider(owner,'claude',email);
  assert.notEqual(openai.id,claude.id);
  assert.equal(p.addProvider(owner,'codex',email.toUpperCase()).id,openai.id);
  assert.throws(()=>p.addProvider(owner,'claude','invalid'),/email/);
  assert.throws(()=>p.forProvider('B',openai.id,'codex'),/not found/);
  assert.throws(()=>p.select(owner,openai.id,'claude'),/unavailable/);
  assert.throws(()=>chats.send(owner,undefined,randomUUID(),'hi','gemini/test',openai.id),/this provider/);
  assert.throws(()=>chats.send('B',undefined,randomUUID(),'hi','test',openai.id),/not found/);
  assert.equal(chats.list(owner,Number.MAX_SAFE_INTEGER).chats.length,0);
  p.observePrimary(owner,'codex','first@example.invalid');
  const first=chats.send(owner,undefined,randomUUID(),'hi','test');
  await new Promise(setImmediate);
  p.select(owner,openai.id,'codex');
  assert.equal(p.list(owner,'claude').selected,'primary');
  assert.equal(p.list(owner,'gemini').profiles.length,1);
  p.observePrimary(owner,'codex','changed@example.invalid');
  chats.send(owner,first.id,randomUUID(),'again','test');
  const second=chats.send(owner,undefined,randomUUID(),'hi','test');
  await new Promise(setImmediate);
  assert.deepEqual(log,[[owner,'first@example.invalid'],[owner,'first@example.invalid'],[p.namespace(owner,openai.id),email]]);
  assert.throws(()=>chats.send(owner,first.id,randomUUID(),'hi','test',openai.id),/new chat/);
  assert.equal(chats.profileForChat(owner,second.id),openai.id);
  db.close();
});

test('an action attributed to another provider account is never dispatched', async () => {
  const db=new DatabaseSync(':memory:');
  let dispatched=false;
  const chats=new WorkspaceChats(db,async (_ns,turn)=>({
    status:'action',thread:randomUUID(),model:turn.model,account:'other@example.invalid',
    action:{tool:'terminal',command:'pwd'},
  }),async()=>{dispatched=true;return {ok:true,output:'fixture'};});
  chats.actions.setMode('owner','full');
  const profile=chats.profiles.addProvider('owner','codex','chosen@example.invalid');
  const {id}=chats.send('owner',undefined,randomUUID(),'hi','test',profile.id);
  await new Promise(setImmediate);
  assert.equal(chats.read('owner',id,Number.MAX_SAFE_INTEGER).turns[0].state,'interrupted');
  assert.equal(dispatched,false);
  db.close();
});
