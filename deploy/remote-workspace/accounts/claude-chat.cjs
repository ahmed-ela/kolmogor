// One private Claude Code process supplies both the authenticated catalog and turn identity.
const { spawn } = require('node:child_process');
const { randomUUID } = require('node:crypto');
const { readFileSync } = require('node:fs');
const { isDeepStrictEqual } = require('node:util');
const { createInterface } = require('node:readline');
const slug = /^claude-[a-z0-9][a-z0-9.-]{0,110}$/;
function launch(args) {
  return spawn('claude',args,{cwd:'/tmp',env:{...process.env,ENABLE_CLAUDEAI_MCP_SERVERS:'false',KOLMOGOR_TOOL_TURN:''},detached:true,stdio:['pipe','pipe','ignore']});
}
// Claude Code can append its own local image-cache annotation to the echoed
// tool result. Accept only that session's generated filename, alongside the
// original, byte-identical image. The filename is never opened.
function echoesReceipt(content, receipt, session) {
  const {image,...metadata}=receipt;
  if (!Array.isArray(content) || content[0]?.type!=='text' ||
      !isDeepStrictEqual(JSON.parse(content[0].text),metadata)) return false;
  if (!image) return content.length===1;
  if (content[1]?.type!=='image' || !isDeepStrictEqual(content[1].source,
      {type:'base64',media_type:'image/jpeg',data:image})) return false;
  if (content.length===2) return true;
  const prefix='[Image: source: /home/node/.claude/projects/-tmp/'+session+'/tool-results/';
  const annotation=content[2]?.text;
  return content.length===3 && content[2].type==='text' && typeof annotation==='string' &&
    annotation.startsWith(prefix) && /^mcp-workspace-blob-[a-zA-Z0-9-]{1,96}\.jpg\]$/.test(annotation.slice(prefix.length));
}

async function reply({operation,thread,prompt,context,images,tools,model,expectedEmail}, start=launch, publish=()=>{}, signal) {
  const catalogOnly = operation === 'models' || operation === 'account' || operation === 'usage';
  const session = thread || randomUUID(), request = randomUUID();
  const args = ['-p','--input-format','stream-json','--output-format','stream-json','--verbose',
    '--tools','','--setting-sources','',
    '--disable-slash-commands','--permission-mode','dontAsk'];
  const native = tools && !catalogOnly;
  const names = new Set(native ? tools.catalog.map(t=>'mcp__workspace__'+t.name) : []);
  if (native) {
    args.push('--allowedTools',[...names].join(','),'--disallowedTools','mcp__browser,mcp__kolmogor');
  } else args.push('--disallowedTools','mcp__*','mcp__browser');
  if (!catalogOnly) args.push('--model',model,thread ? '--resume' : '--session-id',session);
  if (operation === 'usage') args.push('--no-session-persistence','--settings','{"disableAllHooks":true}');
  const proc = start(args);
  proc.stdin.on('error',()=>{});
  const stop = () => { if (proc.pid && proc.exitCode === null && proc.signalCode === null) {
    try { process.kill(-proc.pid,'SIGKILL'); } catch (err) { if (err.code !== 'ESRCH') throw err; }
  }};
  const closed = new Promise(resolve=>{proc.once('close',resolve);proc.once('error',()=>resolve(-1));});
  signal?.addEventListener('abort',stop,{once:true});
  let timer = setTimeout(stop,operation === 'usage' ? 15000 : 115000);
  function deadline(ms) { clearTimeout(timer); timer = setTimeout(stop,ms); }
  const send = data => proc.stdin.write(JSON.stringify(data)+'\n');
  const calls = new Map();
  let account, sent=false, assistantText, result;
  try {
    send({type:'control_request',request_id:request,request:{subtype:'initialize',...(native && {sdkMcpServers:['workspace'],sdkMcpServerConfigs:{workspace:{timeout:660000}}})}});
    for await (const line of createInterface({input:proc.stdout,crlfDelay:Infinity})) {
      const event=JSON.parse(line);
      if (event.type==='control_request' && event.request?.subtype==='mcp_message') {
        const {server_name,message:rpc} = event.request;
        if (!native || server_name!=='workspace') throw Error('Unexpected MCP server');
        let response = {};
        switch (rpc.method) {
          case 'initialize':
            response = {protocolVersion:rpc.params.protocolVersion,capabilities:{tools:{}},serverInfo:{name:'workspace',version:'1'}};
            break;
          case 'notifications/initialized': case 'ping': break;
          case 'tools/list': response = {tools:tools.catalog}; break;
          case 'tools/call': {
            const {name,arguments:args={}} = rpc.params;
            // Match the MCP invocation to an unused block from this authenticated
            // Claude session before asking the account service to dispatch it.
            const call = [...calls.values()].find(c=>!c.receipt && c.name===name && isDeepStrictEqual(c.args,args));
            if (!sent || !call || !names.has('mcp__workspace__'+name) || Object.hasOwn(args,'tool')) throw Error('Unverified MCP invocation');
            deadline(['dev_terminal', 'macos_terminal'].includes(name) ? 660000 : 420000);
            call.receipt = await tools.request({action:{...args,tool:name},account,model,thread:session});
            deadline(115000);
            const {image,...metadata} = call.receipt;
            const content = [{type:'text',text:JSON.stringify(metadata)}];
            if (image) content.push({type:'image',mimeType:'image/jpeg',data:image});
            response = {content,isError:!call.receipt.ok};
            break;
          }
          default:
            send({type:'control_response',response:{subtype:'success',request_id:event.request_id,response:{
              mcp_response:{jsonrpc:'2.0',id:rpc.id,error:{code:-32601,message:'Method not found'}}}}});
            continue;
        }
        send({type:'control_response',response:{subtype:'success',request_id:event.request_id,response:{
          mcp_response:{jsonrpc:'2.0',id:rpc.id ?? 0,result:response}}}});
        continue;
      }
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
            const imageBlocks = Array.isArray(images)
              ? images
                  .filter(img => img && typeof img.mimeType === 'string' && typeof img.data === 'string')
                  .map(img => ({type:'image',source:{type:'base64',media_type:img.mimeType,data:img.data}}))
              : [];
            const content = context || imageBlocks.length
              ? [...(context ? [{type:'text',text:context}] : []), {type:'text',text:prompt}, ...imageBlocks]
              : prompt;
            send({type:'user',session_id:session,message:{role:'user',content},parent_tool_use_id:null});
          }
        }
        if (!native || !sent) proc.stdin.end();
      } else if (operation==='usage' && account && event.type==='control_response' && event.response?.request_id===request+'-usage') {
        result=event.response.subtype==='success' ? {account,usage:event.response.response} : {account};
      } else if (sent && event.session_id===session && event.type==='assistant') {
        if (event.message?.model!==model) throw Error('Unexpected Claude model');
        const blocks=event.message.content;
        if (!Array.isArray(blocks) || blocks.some(b=>b.type==='tool_use' && !names.has(b.name))) throw Error('Unexpected native action');
        for (const block of blocks) if (block.type==='tool_use') {
          if (!block.id || calls.has(block.id)) throw Error('Unexpected tool call ID');
          calls.set(block.id,{name:block.name.slice('mcp__workspace__'.length),args:block.input});
        }
        assistantText=blocks.filter(b=>b.type==='text').map(b=>b.text).join('');
      } else if (tools && sent && event.session_id===session && event.type==='user' && Array.isArray(event.message?.content)) {
        for (const block of event.message.content) {
          if (block.type!=='tool_result') continue;
          const call=calls.get(block.tool_use_id);
          const content=typeof block.content==='string' ? [{type:'text',text:block.content}] : block.content;
          if (!call?.receipt || call.confirmed || Boolean(block.is_error)===call.receipt.ok) throw Error('Unverified native tool result');
          if (!echoesReceipt(content,call.receipt,session)) throw Error('Unverified native tool result');
          call.confirmed=true;
        }
      } else if (sent && event.session_id===session && event.type==='result') {
        if (event.subtype==='success' && !event.is_error && assistantText && event.result===assistantText && [...calls.values()].every(c=>c.confirmed) &&
            Buffer.byteLength(assistantText)<=96*1024) {
          publish({delta:assistantText});
          result={status:'completed',reply:assistantText,thread:session,model,account};
        } else result={status:'failed'};
        if (native) proc.stdin.end();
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
