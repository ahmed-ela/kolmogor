import test from 'node:test';
import assert from 'node:assert/strict';
import { EventEmitter } from 'node:events';
import { PassThrough, Writable } from 'node:stream';
import { randomUUID } from 'node:crypto';
import worker from '../codex-chat.cjs';

function fakeServer(thread, completed = true, {calls = [], resolved, reroute, email, error, beforeCompletion} = {}) {
  const proc = new EventEmitter();
  const turnId = randomUUID();
  const emit = (message) => proc.stdout.write(JSON.stringify(message) + '\n');
  const notice = (method, params) => emit({method, params:{threadId:thread, turnId, ...params}});
  proc.stdout = new PassThrough();
  proc.stdin = new Writable({
    write(chunk, _, done) {
      const r = JSON.parse(chunk);
      calls.push(r);
      if (r.id === 1) emit({id:1, result:{}});
      if (r.method === 'account/read') emit({id:r.id,result:{account:{type:'chatgpt',planType:'pro',email}}});
      if (r.method === 'model/list') {
        assert.equal(r.params.includeHidden,false);
        emit({id:r.id, result:r.params.cursor
          ? {data:[{model:'b',displayName:'B'}],nextCursor:null}
          : {data:[{model:'a',displayName:'A',isDefault:true},{model:'secret',hidden:true}],nextCursor:'more'}});
      }
      if (r.id === 2) {
        assert.equal(r.params.sandbox,'read-only');
        assert.equal(r.params.approvalPolicy,'never');
        emit({id:2, result:{thread:{id:thread},model:resolved ?? r.params.model}});
      }
      if (r.id === 3) {
        emit({id:3, result:{turn:{id:turnId}}});
        if (reroute) notice('model/rerouted',{fromModel:r.params.model,toModel:reroute});
        notice('item/started',{item:{id:'reason',type:'agentMessage',phase:'commentary'}});
        notice('item/agentMessage/delta',{itemId:'reason',delta:'commentary'});
        notice('item/started',{item:{id:'final',type:'agentMessage',phase:'final_answer'}});
        notice('item/agentMessage/delta',{threadId:randomUUID(),itemId:'final',delta:'other thread'});
        notice('item/agentMessage/delta',{turnId:randomUUID(),itemId:'final',delta:'other turn'});
        notice('item/reasoning/textDelta',{itemId:'final',delta:'reasoning'});
        notice('item/agentMessage/delta',{itemId:'other',delta:'another item'});
        notice('item/agentMessage/delta',{itemId:'final',delta:'one '});
        notice('item/agentMessage/delta',{itemId:'final',delta:'two'});
        notice('item/completed',{item:{id:'final',type:'agentMessage',phase:'final_answer',text:'one two'}});
        beforeCompletion?.(notice);
        notice('turn/completed',{turn:{id:turnId,status:completed ? 'completed' : 'failed',error}});
      }
      done();
    },
    final(done) { proc.stdout.end(); proc.emit('close',0); done(); },
  });
  return proc;
}

test('only live answer deltas belonging to the acknowledged thread, turn and item leave the worker', async () => {
  const thread = randomUUID(), frames = [];
  const result = await worker.reply({thread, prompt:'hello'}, () => fakeServer(thread), frame => frames.push(frame.delta));
  assert.deepEqual(frames,['one ','two']);
  assert.deepEqual(result,{status:'completed',thread,reply:'one two'});
  const failed = await worker.reply({thread,prompt:'again'}, () => fakeServer(thread,false), () => {});
  assert.equal(failed.status,'failed');
  assert.equal(failed.reply,undefined);
});

test('pages the signed-in catalog and validates the same model on resume and on turn start', async () => {
  const thread = randomUUID(), calls = [];
  const run = (input,options) => worker.reply(input,() => fakeServer(thread,true,{calls,...options}),() => {});
  const {models} = await run({operation:'models'});
  assert.deepEqual(models.map(m => [m.id,m.isDefault]),[['a',true],['b',false]]);
  assert.ok(!calls.some(r => r.method.startsWith('thread/')));
  for (const [model,options] of [['secret',{}],['a',{resolved:'b'}]]) {
    assert.equal((await run({thread,prompt:'hi',model},options)).status,'model_unavailable');
    assert.ok(!calls.some(r => r.method === 'turn/start'));
  }
  const result = await run({thread,model:'b',prompt:'hi'});
  assert.equal(result.model,'b');
  assert.equal(calls.findLast(r=>r.method==='thread/resume').params.model,'b');
  assert.equal(calls.findLast(r=>r.method==='turn/start').params.model,'b');
  const changed = await run({thread,model:'a',prompt:'hi'},{reroute:'b'});
  assert.equal(changed.model,'b');
  assert.equal(changed.rerouted,true);
});

test('confirms the selected OpenAI email on the inference connection before opening a thread', async () => {
  const thread = randomUUID(), calls = [];
  const invoke = (email,expectedEmail) => worker.reply({thread,prompt:'hi',model:'a',expectedEmail},
    () => fakeServer(thread,true,{calls,email}),()=>{});
  for (const reported of [undefined,'other@example.invalid']) {
    assert.equal((await invoke(reported,'work@example.invalid')).status,'identity_mismatch');
    assert.ok(!calls.some(r=>r.method==='turn/start' || r.method?.startsWith('thread/')));
  }
  const result = await invoke('Work@example.invalid','work@example.invalid');
  assert.equal(result.status,'completed');
  assert.equal(result.account,'work@example.invalid');
  assert.equal(calls.filter(r=>r.method==='turn/start').length,1);
});

test('a failed Codex turn exposes its typed cause without forwarding provider text', async () => {
  const thread = randomUUID();
  for (const [info, status] of [
    ['usageLimitExceeded', 'usage_limit'], ['rateLimitExceeded', 'rate_limited'],
    [{responseTooManyFailedAttempts:{httpStatusCode:429}}, 'rate_limited'],
    ['contextWindowExceeded','context_limit'], ['sessionBudgetExceeded','session_budget'],
    ['unauthorized','provider_auth'], ['modelNotFound','model_unavailable'],
    ['serverOverloaded','provider_busy'], [{httpConnectionFailed:{httpStatusCode:403}}, 'provider_forbidden'],
    ['unknownFutureValue','failed'], [null,'failed'],
  ]) {
    const error = {codexErrorInfo:info, message:'Private details mentioning usage limit, quota and credentials'};
    const result = await worker.reply({thread,prompt:'hi'}, () => fakeServer(thread,false,{error}), () => {});
    assert.deepEqual(result,{thread,status});
  }
});

test('only a matching terminal error explains a failed turn, and completion overrides earlier notices', async () => {
  const thread = randomUUID();
  const error = {codexErrorInfo:'usageLimitExceeded'};
  const run = (ok, noticeParams, finalInfo) => worker.reply({thread,prompt:'hi'}, () =>
    fakeServer(thread,ok,{error:{codexErrorInfo:finalInfo},beforeCompletion:notify =>
      notify('error',{error,willRetry:false,...noticeParams})}), () => {});
  assert.equal((await run(false,{})).status,'usage_limit');
  assert.equal((await run(false,{},'rateLimitExceeded')).status,'rate_limited');
  for (const other of [{willRetry:true},{threadId:randomUUID()},{turnId:randomUUID()}])
    assert.equal((await run(false,other)).status,'failed');
  assert.equal((await run(true,{})).status,'completed');
});

test('Codex user input stays literal when a resumed thread has browser metadata', async () => {
  const thread=randomUUID(), calls=[], prompt='  sign in\nplease  ', context='{"previousSignIn":{"tab":"fixture"}}';
  await worker.reply({thread,prompt,context},()=>fakeServer(thread,true,{calls}),()=>{});
  assert.deepEqual(calls.find(c=>c.method==='turn/start').params.input,[
    {type:'text',text:context},{type:'text',text:prompt}]);
  const params=calls.find(c=>c.method==='thread/resume').params;
  assert.equal(params.baseInstructions,undefined);
  assert.equal(params.developerInstructions,undefined);
});

test('Codex delivers screenshot pixels as an image on the original thread',async()=>{
  const thread=randomUUID(),calls=[];
  await worker.reply({thread,prompt:'visual receipt',image:'/9j/AA=='},()=>fakeServer(thread,true,{calls}),()=>{});
  assert.deepEqual(calls.find(c=>c.method==='turn/start').params.input,
    [{type:'text',text:'visual receipt'},{type:'image',url:'data:image/jpeg;base64,/9j/AA=='}]);
});
