// One private Claude Code process supplies both the authenticated catalog and turn identity.
const { spawn } = require('node:child_process');
const { randomUUID } = require('node:crypto');
const { existsSync, readFileSync } = require('node:fs');
const { createInterface } = require('node:readline');
const slug = /^claude-[a-z0-9][a-z0-9.-]{0,110}$/;
function launch(args,tools) {
  return spawn('claude',args,{cwd:'/tmp',env:{...process.env,ENABLE_CLAUDEAI_MCP_SERVERS:'false',KOLMOGOR_TOOL_TURN:tools?.dir || ''},detached:true,stdio:['pipe','pipe','ignore']});
}
async function reply({operation,thread,prompt,context,tools,model,expectedEmail}, start=launch, publish=()=>{}, signal) {
  const catalogOnly = operation === 'models' || operation === 'account' || operation === 'usage';
  const session = thread || randomUUID(), request = randomUUID();
  const args = ['-p','--input-format','stream-json','--output-format','stream-json','--verbose',
    '--tools','','--setting-sources','',
    '--disable-slash-commands','--permission-mode','dontAsk'];
  const nativeNames=new Set(tools?.names.map(name=>'mcp__kolmogor__'+name));
  if (tools && !catalogOnly) {
    if (existsSync('/etc/claude-code/managed-mcp.json')) {
      const managed=JSON.parse(readFileSync('/etc/claude-code/managed-mcp.json','utf8')).mcpServers;
      if (!managed?.kolmogor || Object.keys(managed).some(name=>name!=='browser' && name!=='kolmogor'))
        return {status:'tools_unavailable'};
    } else {
      args.push('--strict-mcp-config','--mcp-config',JSON.stringify({mcpServers:{kolmogor:{type:'stdio',...tools.spec}}}));
    }
    args.push('--allowedTools',[...nativeNames].join(','),'--disallowedTools','mcp__browser');
  } else args.push('--disallowedTools','mcp__*','mcp__browser');
  if (!catalogOnly) args.push('--model',model,thread ? '--resume' : '--session-id',session);
  if (operation === 'usage') args.push('--no-session-persistence','--settings','{"disableAllHooks":true}');
  const proc = start(args,tools);
  proc.stdin.on('error',()=>{});
  const stop = () => { if (proc.pid && proc.exitCode === null && proc.signalCode === null) {
    try { process.kill(-proc.pid,'SIGKILL'); } catch (err) { if (err.code !== 'ESRCH') throw err; }
  }};
  const closed = new Promise(resolve=>{proc.once('close',resolve);proc.once('error',()=>resolve(-1));});
  signal?.addEventListener('abort',stop,{once:true});
  const timer = setTimeout(stop,operation === 'usage' ? 15000 : 115000);
  const send = data => proc.stdin.write(JSON.stringify(data)+'\n');
  const calls = new Map();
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
            send({type:'user',session_id:session,message:{role:'user',content:context ? [{type:'text',text:context},{type:'text',text:prompt}] : prompt},parent_tool_use_id:null});
          }
        }
        proc.stdin.end();
      } else if (operation==='usage' && account && event.type==='control_response' && event.response?.request_id===request+'-usage') {
        result=event.response.subtype==='success' ? {account,usage:event.response.response} : {account};
      } else if (sent && event.session_id===session && event.type==='assistant') {
        if (event.message?.model!==model) throw Error('Unexpected Claude model');
        const blocks=event.message.content;
        if (!Array.isArray(blocks) || blocks.some(b=>b.type==='tool_use' && !nativeNames.has(b.name))) throw Error('Unexpected native action');
        for (const block of blocks) if (block.type==='tool_use') calls.set(block.id,block.name.slice('mcp__kolmogor__'.length));
        assistantText=blocks.filter(b=>b.type==='text').map(b=>b.text).join('');
      } else if (tools && sent && event.session_id===session && event.type==='user' && Array.isArray(event.message?.content)) {
        for (const block of event.message.content) {
          if (block.type!=='tool_result' || block.is_error || !calls.has(block.tool_use_id)) continue;
          const content=typeof block.content==='string' ? [{type:'text',text:block.content}] : block.content;
          if (Array.isArray(content)) tools.confirm(calls.get(block.tool_use_id),content);
        }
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
