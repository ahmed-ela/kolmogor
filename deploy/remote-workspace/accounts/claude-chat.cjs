// One private Claude Code process supplies both the authenticated catalog and turn identity.
const { spawn } = require('node:child_process');
const { randomUUID } = require('node:crypto');
const { readFileSync } = require('node:fs');
const { createInterface } = require('node:readline');
const slug = /^claude-[a-z0-9][a-z0-9.-]{0,110}$/;
function launch(args) {
  return spawn('claude',args,{cwd:'/tmp',detached:true,stdio:['pipe','pipe','ignore']});
}
async function reply({operation,thread,prompt,model,expectedEmail}, start=launch, publish=()=>{}, signal) {
  const catalogOnly = operation === 'models' || operation === 'account' || operation === 'usage';
  const session = thread || randomUUID(), request = randomUUID();
  const args = ['-p','--input-format','stream-json','--output-format','stream-json','--verbose',
    '--tools','','--disallowedTools','mcp__*','mcp__browser','--setting-sources','',
    '--disable-slash-commands','--permission-mode','dontAsk'];
  if (!catalogOnly) args.push('--model',model,thread ? '--resume' : '--session-id',session);
  if (operation === 'usage') args.push('--no-session-persistence','--settings','{"disableAllHooks":true}');
  const proc = start(args);
  proc.stdin.on('error',()=>{});
  const stop = () => { if (proc.pid && proc.exitCode === null && proc.signalCode === null) {
    try { process.kill(-proc.pid,'SIGKILL'); } catch (err) { if (err.code !== 'ESRCH') throw err; }
  }};
  const closed = new Promise(resolve=>{proc.once('close',resolve);proc.once('error',()=>resolve(-1));});
  signal?.addEventListener('abort',stop,{once:true});
  const timer = setTimeout(stop,operation === 'usage' ? 15000 : 115000);
  const send = data => proc.stdin.write(JSON.stringify(data)+'\n');
  let account, sent=false, assistantText, result;
  try {
    send({type:'control_request',request_id:request,request:{subtype:'initialize'}});
    for await (const line of createInterface({input:proc.stdout,crlfDelay:Infinity})) {
      const event=JSON.parse(line);
      if (event.type==='control_response' && event.response?.request_id===request && !sent && !result) {
        const data=event.response.response;
        account=data?.account?.email?.trim().toLowerCase();
        if (!account) result={status:'disconnected'};
        else if (operation==='usage') {
          send({type:'control_request',request_id:request+'-usage',request:{subtype:'get_usage',skip_behaviors:true}});
          proc.stdin.end();
          continue;
        }
        else if (expectedEmail && account!==expectedEmail) result={status:'identity_mismatch'};
        else {
          const models=new Map();
          for (const row of data.models || []) if (slug.test(row.resolvedModel) && !models.has(row.resolvedModel))
            models.set(row.resolvedModel,{id:'claude/'+row.resolvedModel,name:row.resolvedModel, isDefault:row.value==='default'});
          if (catalogOnly) result=operation==='account' ? {account} : {account,models:[...models.values()]};
          else if (!models.has(model)) result={status:'model_unavailable'};
          else {
            sent=true;
            send({type:'user',session_id:session,message:{role:'user',content:prompt},parent_tool_use_id:null});
          }
        }
        proc.stdin.end();
      } else if (operation==='usage' && account && event.type==='control_response' && event.response?.request_id===request+'-usage') {
        result=event.response.subtype==='success' ? {account,usage:event.response.response} : {account};
      } else if (sent && event.session_id===session && event.type==='assistant') {
        if (event.message?.model!==model) throw Error('Unexpected Claude model');
        const blocks=event.message.content;
        if (!Array.isArray(blocks) || blocks.some(b=>b.type==='tool_use')) throw Error('Unexpected native action');
        assistantText=blocks.filter(b=>b.type==='text').map(b=>b.text).join('');
      } else if (sent && event.session_id===session && event.type==='result') {
        if (event.subtype==='success' && !event.is_error && assistantText && event.result===assistantText &&
            Buffer.byteLength(assistantText)<=96*1024) {
          publish({delta:assistantText});
          result={status:'completed',reply:assistantText,thread:session,model,account};
        } else result={status:'failed'};
      }
    }
    return await closed===0 && result ? result : {status:'interrupted'};
  } finally {signal?.removeEventListener('abort',stop);clearTimeout(timer);stop();}
}
const runWorkspaceTurn = (turn,emit,signal) => reply(turn,launch,emit,signal);
module.exports={reply};
if (require.main===module || (!process.argv[1] && process.execArgv.includes('-e'))) {
  const emit=value=>process.stdout.write(JSON.stringify(value)+'\n');
  reply(JSON.parse(readFileSync(0,'utf8')),launch,emit).then(emit).catch(()=>{process.exitCode=1;});
}
