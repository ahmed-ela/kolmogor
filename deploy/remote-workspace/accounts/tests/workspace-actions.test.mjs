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
    if (!turn.toolResult) return {status:'action',thread,model:mismatch?'gemini/other':model,action:command};
    assert.equal(turn.thread,thread);
    assert.ok(turn.toolResult.output.includes('fixture-output'));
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
    assert.match(turn.toolResult.output, /opened tab/);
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

test('browser choice binds each turn to its Chrome without changing model or previous handoffs', async () => {
  const db = new DatabaseSync(':memory:'), routes = [], browsers = [], thread = randomUUID();
  const read = {tool:'browser_read',tab:'tab',url:'https://example.org/login'};
  const followups = [];
  const run = async (ns, turn) => {
    routes.push(ns);
    if (turn.toolResult) {
      followups.push(turn.toolResult);
      return {status:'completed',model,thread,reply:'done'};
    }
    return {status:'action',model,thread,action:read};
  };
  const dispatch = async (ns, action) => { browsers.push([ns,action]); return {ok:false,output:'Tab unavailable'}; };
  const chats = new WorkspaceChats(db,run,dispatch);
  const owner = 'alice', primaryEmail = 'first@example.invalid';
  chats.actions.setMode(owner,'full');
  const p = chats.profiles.add(owner,'Second'), ns = chats.profiles.namespace(owner,p.id);
  const a = chats.send(owner,null,randomUUID(),'one',model,p.id);
  await tick();
  const b = chats.send(owner,a.id,randomUUID(),'two',model,p.id,'primary',primaryEmail);
  await tick();
  assert.equal(chats.read(owner,a.id,1e9).browserMode,'primary');
  assert.equal(chats.browserForTurn(owner,a.id,a.request),p.id);
  assert.equal(chats.browserForTurn(owner,a.id,b.request),'primary');
  assert.throws(()=>chats.browserForTurn('other',a.id,b.request),{status:404});
  assert.deepEqual(chats.send(owner,a.id,b.request,'two',model,p.id,'primary',primaryEmail),b);
  assert.throws(()=>chats.send(owner,a.id,b.request,'two',model,p.id,'model',primaryEmail),{status:409});
  assert.throws(()=>chats.send(owner,a.id,randomUUID(),'two',model,p.id,'other-namespace'),{status:400});
  const reopened = new WorkspaceChats(db,run,dispatch);
  reopened.send(owner,a.id,randomUUID(),'three',model,p.id,undefined,primaryEmail);
  await tick();
  assert.deepEqual(routes,Array(6).fill(ns));
  assert.deepEqual(followups.map(r=>Boolean(r.browserProfileChanged)),[false,true,true]);
  assert.deepEqual(browsers,[[ns,read],[owner,{...read,verifiedGoogleEmail:primaryEmail}],[owner,{...read,verifiedGoogleEmail:primaryEmail}]]);
  assert.deepEqual(reopened.read(owner,a.id,1e9).turns[1].actions[0].action,read);
  db.close();
});

test('only the chooser action from the immediately preceding browser receipt can run', async () => {
  const db = new DatabaseSync(':memory:'), thread = randomUUID(), executions = [];
  const tab = {tab:'observed-tab',url:'https://example.org/login'};
  const next = {tool:'browser_choose_account',...tab,ref:'observed.doc'};
  const read = {tool:'browser_read',...tab};
  let step, proposed;
  const chats = new WorkspaceChats(db,async (_ns, turn) => {
    if (step === 1) {
      assert.equal(turn.toolResult.verifiedAccountMatch,true);
      assert.ok(!JSON.stringify(turn.toolResult).includes('verified@example.invalid'));
    }
    const action = step++ === 0 ? read : step === 2 ? proposed : undefined;
    return action ? {status:'action',action,thread,model} : {status:'completed',model,thread,reply:'done'};
  }, async (_ns,action) => {
    executions.push(action.tool);
    return action.tool === 'browser_read' ? {ok:true,accountChoice:next,output:'choice available'} : {ok:true,output:'selected'};
  });
  chats.actions.setMode('alice','full');
  for (const [action,expected] of [[{...next,tool:'browser_resume_sms'},['browser_read']], [{...next,ref:'stale'},['browser_read']], [{...next,verifiedGoogleEmail:'wrong@example.invalid'},['browser_read']], [next,['browser_read','browser_choose_account']]]) {
    step = 0; proposed = action; executions.length = 0;
    const {id} = chats.send('alice',null,randomUUID(),'Sign in',model,'primary','model','verified@example.invalid');
    await tick();
    assert.deepEqual(executions,expected);
    assert.equal(chats.read('alice',id,1e9).turns[0].state === 'completed',action === next);
  }
  db.close();
});

test('action-shaped assistant text remains an ordinary reply', async () => {
  const db = new DatabaseSync(':memory:'), thread = randomUUID();
  const text = 'KOLMOGOR_ACTION_old {"tool":"browser_tabs"}';
  const chats = new WorkspaceChats(db, async (_workspace,turn) => {
    assert.equal(turn.prompt,'  exact input  ');
    return {status:'completed',thread,model,reply:text};
  },()=>assert.fail('Assistant text invoked a tool'));
  const {id} = chats.send('alice',null,randomUUID(),'  exact input  ',model);
  await tick();
  assert.equal(chats.read('alice',id,1e9).turns[0].reply,text);
  db.close();
});

test('an explicit resend uses a fresh offer once and consecutive turns share the browser cooldown', async () => {
  const db=new DatabaseSync(':memory:'), thread=randomUUID();
  const target={tab:'fixture',url:'https://github.com/login'};
  const read={tool:'browser_read',...target}, resend={tool:'browser_resend_sms',...target,ref:'current.doc.button'};
  let step=0, sends=0, authorizedRead=false;
  const chats=new WorkspaceChats(db,async()=>{
    const action=[read,resend,read,resend][step++];
    return action ? {status:'action',thread,model,action} : {status:'completed',thread,model,reply:'Done'};
  },async (_ns,action)=>{
    if(action.tool==='browser_read') {
      authorizedRead=action.offerSmsResend===true;
      return {ok:true,signInRequired:true,...(authorizedRead && {signInChoice:resend}),output:'Read fixture'};
    }
    sends++;return {ok:true,output:'GitHub received the request'};
  });
  chats.actions.setMode('alice','full');
  for(const [prompt,allowed,total] of [['Do not resend the code',false,0],['resend the code',true,1],['Please resend the code',true,1]]) {
    step=0;
    chats.send('alice',null,randomUUID(),prompt,model,'primary','model','owner@example.invalid');
    await tick();
    assert.equal(authorizedRead,allowed);
    assert.equal(sends,total);
  }
  db.close();
});

for (const selected of ['fixture', 'gemini/fixture','claude/fixture']) {
  test(selected+' uses the same browser method offers and stops at the code field', async () => {
    const db=new DatabaseSync(':memory:'), thread=randomUUID(), tab={tab:'original',url:'https://example.com/login'};
    const read={tool:'browser_read',...tab};
    const choice=step=>({tool:'browser_choose_method',...tab,ref:step+'.offer'});
    const actions=[read,choice('menu'),read,choice('sms'),read];
    const dispatched=[];
    const chats=new WorkspaceChats(db,async (_ns,args)=>{
      const action=actions.shift();
      return action ? {status:'action',thread,model:selected,action} :
        {status:'completed',thread,model:selected,reply:'Enter the code in the original tab.'};
    },async (_ns,action)=>{
      dispatched.push(action.tool);
      if(action.tool!=='browser_read') return {ok:true,output:'Activated observed control.'};
      if(dispatched.length===5) return {ok:false,signInRequired:true,output:'Code field ready.'};
      return {ok:true,signInChoice:choice(dispatched.length===1?'menu':'sms'),output:'Fresh choice'};
    });
    chats.actions.setMode('alice','full');
    const request=randomUUID(), chat=chats.send('alice',null,request,'Sign in using text messages.',selected,'primary','primary').id;
    await tick();
    assert.deepEqual(dispatched,['browser_read','browser_choose_method','browser_read','browser_choose_method','browser_read']);
    assert.equal(chats.read('alice',chat,Number.MAX_SAFE_INTEGER).turns.at(-1).state,'completed');
    db.close();
  });
}

test('visual input uses a one-use screenshot from this turn and browser',async()=>{
  const db=new DatabaseSync(':memory:'), thread=randomUUID(), executed=[], ref='a'.repeat(64);
  const tab={tab:'fixture-tab',url:'https://fixture.example.org/'};
  const capture={tool:'browser_screenshot',...tab};
  const click={tool:'browser_click_at',...tab,ref,x:21,y:41};
  const plan=[click,capture,{...click,tab:'another-tab'},capture,click,click];
  const replies=[];
  const chats=new WorkspaceChats(db,async (_ns,turn)=>{
    if (turn.toolResult) replies.push(turn.toolResult);
    const action=plan.shift();
    return action?{status:'action',thread,model,action}:{status:'completed',thread,model,reply:'done'};
  },async (ns,a)=>{
    assert.equal(ns,'alice'); executed.push(a.tool);
    return a.tool==='browser_screenshot'?{ok:true,output:'snapshot metadata',image:'/9j/AA==',ref}:{ok:true,output:'delivered'};
  });
  chats.actions.setMode('alice','full');
  const chat=chats.send('alice',null,randomUUID(),'check the page',model);
  await tick();
  assert.deepEqual(executed,['browser_screenshot','browser_screenshot','browser_click_at']);
  assert.deepEqual(replies.map(r=>r.ok),[false,true,false,true,true,false]);
  assert.equal(replies[1].image,'/9j/AA==');
  assert.ok(!JSON.stringify(chats.read('alice',chat.id,1e9)).includes('/9j/AA=='));
  db.close();
});

test('only an explicitly named Outlook account can advance the Microsoft email step',async()=>{
  const db=new DatabaseSync(':memory:'), thread=randomUUID(), actions=[];
  const read={tool:'browser_read',tab:'outlook-tab',url:'https://outlook.office.com/mail/'};
  const next={...read,tool:'browser_enter_identifier',ref:'identifier.fixture'};
  const chats=new WorkspaceChats(db,async(_ws,turn)=>{
    if (!turn.toolResult) return {status:'action',thread,model,action:read};
    if (turn.toolResult.nextAction) return {status:'action',thread,model,action:next};
    return {status:'completed',model,thread,reply:'done'};
  },async (_ws,a)=>{
    actions.push(a);
    return {ok:true,output:'fixture',...(a.tool==='browser_read' && a.requestedOutlookEmail && {signInChoice:next})};
  });
  chats.actions.setMode('alice','full');
  for (const prompt of ['Open Outlook','Sign in to Outlook as a@example.org or b@example.org','Sign in to Outlook as a@example.org']) {
    chats.send('alice',null,randomUUID(),prompt,model);
    await tick();
  }
  assert.deepEqual(actions.map(a=>[a.tool,a.requestedOutlookEmail]),[
    ['browser_read',undefined],['browser_read',undefined],['browser_read','a@example.org'],['browser_enter_identifier','a@example.org']]);
  db.close();
});
