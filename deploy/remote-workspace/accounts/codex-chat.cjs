// Private stdio transport inside the owner's CLI pod. Publish only answer text for the acknowledged turn.
const { spawn } = require('node:child_process');
const { createInterface } = require('node:readline');
const { readFileSync } = require('node:fs');

const maxText = 8 * 1024 * 1024;
const uuid = /^[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}$/;
const cwd = '/opt/kolmogor-chat/workspace';
const modelID = /^[a-zA-Z0-9][a-zA-Z0-9._:/-]{0,119}$/;
function output(value) {
  process.stdout.write(JSON.stringify(value) + '\n');
}

function launch(tools) {
  const args = ['--disable','shell_tool'];
  if (tools) args.push('-c','mcp_servers.kolmogor.command='+JSON.stringify(tools.spec.command),
    '-c','mcp_servers.kolmogor.args='+JSON.stringify(tools.spec.args),
    '-c','mcp_servers.kolmogor.required=true',
    '-c','mcp_servers.kolmogor.default_tools_approval_mode="approve"');
  return spawn('codex', [...args, 'app-server', '--listen', 'stdio://'], {
    cwd, env: { ...process.env, CODEX_HOME: '/opt/kolmogor-chat/home' },
    detached: true, stdio: ['pipe', 'pipe', 'ignore'],
  });
}

// Only publish a category from Codex's typed error. Provider text can contain private request data.
function failureStatus(error) {
  const info = error?.codexErrorInfo;
  switch (info) {
    case 'usageLimitExceeded': return 'usage_limit';
    case 'rateLimitExceeded': return 'rate_limited';
    case 'contextWindowExceeded': return 'context_limit';
    case 'sessionBudgetExceeded': return 'session_budget';
    case 'serverOverloaded': return 'provider_busy';
    case 'modelNotFound': return 'model_unavailable';
    case 'unauthorized': return 'provider_auth';
  }
  for (const kind of ['httpConnectionFailed', 'responseStreamConnectionFailed', 'responseStreamDisconnected', 'responseTooManyFailedAttempts']) {
    switch (info?.[kind]?.httpStatusCode) {
      case 401: return 'provider_auth';
      case 403: return 'provider_forbidden';
      case 429: return 'rate_limited';
      case 503: return 'provider_busy';
    }
  }
}

async function reply({ thread, prompt, context, image, images, tools, model, operation, expectedEmail }, start = launch, publish = output, signal) {
  const proc = start(tools);
  const stop = () => {
    if (proc.pid && proc.exitCode === null && proc.signalCode === null) {
      try { process.kill(-proc.pid, 'SIGKILL'); } catch (err) { if (err.code !== 'ESRCH') throw err; }
    }
  };
  signal?.addEventListener('abort', stop, {once:true});
  const closed = new Promise((resolve) => {
    proc.once('error', () => resolve(-1));
    proc.once('close', resolve);
  });
  proc.stdin.on('error', () => {});
  // Match macOS Desktop: only quick probe operations keep a short timeout; chat turns run until completion or cancellation.
  const timeout = operation ? setTimeout(stop, operation === 'usage' ? 15000 : 40000) : null;
  const send = (value) => proc.stdin.write(JSON.stringify(value) + '\n');
  const options = { cwd, sandbox: 'read-only', approvalPolicy: 'never', modelProvider: 'openai' };
  const listOnly = operation === 'models';
  const catalog = new Map(), cursors = new Set();
  const list = (cursor) => send({id:4, method:'model/list', params:{modelProvider:'openai', includeHidden:false, limit:100, cursor}});
  function openThread() {
    if (model) options.model = model;
    if (thread) options.threadId = thread;
    send({id:2, method:thread ? 'thread/resume' : 'thread/start', params:options});
  }
  let resolvedModel, catalogResult, plan, account, rerouted = false;
  let finalFailure;
  let session, turn, item, answer, bytes = 0, completed = false, failed = false, confirmedTool = false;
  try {
    send({ id: 1, method: 'initialize', params: {clientInfo: {name:'kolmogor_workspace',version:'1'}} });
    for await (const line of createInterface({input:proc.stdout, crlfDelay:Infinity})) {
      const event = JSON.parse(line), p = event.params;
      if (event.id !== undefined) {
        // This client never grants permissions, serves tools or accepts server requests.
        if (event.method || event.error) throw Error('Unexpected worker request or error');
        if (event.id === 1) {
          send({method:'initialized'});
          if (listOnly || operation === 'account' || operation === 'usage' || model || expectedEmail) send({id:6,method:'account/read',params:{refreshToken:false}});
          else if (model) list(null);
          else openThread();
        } else if (event.id === 6) {
          const reported = event.result?.account?.email;
          account = typeof reported === 'string' ? reported.trim().toLowerCase() : undefined;
          if (operation === 'usage') {
            if (account) send({id:7,method:'account/rateLimits/read',params:{}});
            else { catalogResult = {status:'disconnected'}; proc.stdin.end(); }
            continue;
          }
          if (operation === 'account') { catalogResult = {account}; proc.stdin.end(); continue; }
          if (expectedEmail && account !== expectedEmail) {
            catalogResult = {status:'identity_mismatch'};
            proc.stdin.end();
            continue;
          }
          const tier = event.result?.account?.planType;
          if (typeof tier === 'string' && /^[a-z_]{1,32}$/.test(tier)) plan = tier;
          if (listOnly || model) list(null); else openThread();
        } else if (event.id === 7 && operation === 'usage') {
          catalogResult = {account,usage:event.result};
          proc.stdin.end();
        } else if (event.id === 4) {
          for (const row of event.result.data) {
            if (!row.hidden && typeof row.model === 'string' && modelID.test(row.model))
              catalog.set(row.model, {id:row.model, name:String(row.displayName || row.model).slice(0,120), isDefault:row.isDefault === true});
          }
          const cursor = event.result.nextCursor;
          if (catalog.size > 256 || cursors.size > 10) throw Error('Unexpected catalog size');
          if (cursor) {
            if (cursors.has(cursor)) throw Error('Repeated model cursor');
            cursors.add(cursor);
            list(cursor);
          } else if (listOnly || !catalog.has(model)) {
            catalogResult = listOnly ? {models:[...catalog.values()], ...(plan && {plan}), ...(account && {account})} : {status:'model_unavailable'};
            proc.stdin.end();
          } else openThread();
        } else if (event.id === 2) {
          session = event.result?.thread?.id;
          if (!uuid.test(session) || (thread && session !== thread)) throw Error('Thread mismatch');
          resolvedModel = event.result.model;
          if (model && resolvedModel !== model) {
            catalogResult = {status:'model_unavailable'};
            proc.stdin.end();
          } else {
            const params = {threadId:session, input:[...(context ? [{type:'text',text:context}] : []),{type:'text',text:prompt}]};
            if (Array.isArray(images)) {
              for (const img of images) {
                if (img && typeof img.mimeType === 'string' && typeof img.data === 'string')
                  params.input.push({type:'image',url:'data:'+img.mimeType+';base64,'+img.data});
              }
            }
            if (image) params.input.push({type:'image',url:'data:image/jpeg;base64,'+image});
            if (model) params.model = model;
            send({id:3, method:'turn/start', params});
          }
        } else if (event.id === 3) {
          turn = event.result?.turn?.id;
          if (!turn) throw Error('Missing turn');
        }
        continue;
      }
      if (!turn || p?.threadId !== session || completed || failed) continue;
      if (event.method === 'turn/completed' && p.turn?.id === turn) {
        completed = p.turn.status === 'completed';
        failed = p.turn.status === 'failed';
        if (failed) finalFailure = failureStatus(p.turn.error) ?? finalFailure;
        proc.stdin.end();
        continue;
      }
      if (p.turnId !== turn) continue;
      if (tools && event.method==='item/completed' && p.item?.type==='mcpToolCall' &&
          p.item.server==='kolmogor' && p.item.status==='completed' && Array.isArray(p.item.result?.content)) {
        if (tools.confirm(p.item.tool,p.item.result.content)) confirmedTool = true;
      }
      if (event.method === 'error' && p.willRetry === false) {
        finalFailure = failureStatus(p.error) ?? finalFailure;
        continue;
      }
      if (event.method === 'model/rerouted') {
        if (p.fromModel !== resolvedModel || typeof p.toModel !== 'string' || !modelID.test(p.toModel))
          throw Error('Invalid model reroute');
        resolvedModel = p.toModel;
        rerouted = true;
        continue;
      }
      if (event.method === 'item/started' && p.item?.type === 'agentMessage' && p.item.phase === 'final_answer') {
        if (item) throw Error('Multiple final answer items');
        item = p.item.id;
      } else if (item && event.method === 'item/agentMessage/delta' && p.itemId === item && typeof p.delta === 'string') {
        bytes += Buffer.byteLength(p.delta);
        if (bytes > maxText) throw Error('Answer too large');
        publish({delta:p.delta});
      } else if (event.method === 'item/completed' && p.item?.type === 'agentMessage' &&
          (p.item.phase === 'final_answer' || p.item.phase == null) && (!item || item === p.item.id)) {
        answer = p.item.text;
      }
    }
    const code = await closed;
    if (code === 0 && catalogResult) return catalogResult;
    if (code === 0 && completed && !failed && confirmedTool)
      return {status:'action', thread:session, ...(account && {account}), ...(resolvedModel ? {model:resolvedModel} : {}), ...(rerouted && {rerouted})};
    if (code === 0 && completed && !failed && typeof answer === 'string' &&
        answer.trim() && Buffer.byteLength(answer) <= maxText)
      return {status:'completed', thread:session, reply:answer, ...(account && {account}), ...(resolvedModel ? {model:resolvedModel} : {}), ...(rerouted && {rerouted})};
    return {status:failed ? (finalFailure ?? 'failed') : 'interrupted', thread:session};
  } finally {
    signal?.removeEventListener('abort',stop);
    if (timeout) clearTimeout(timeout);
    stop();
  }
}

const runWorkspaceTurn = (turn,emit,signal) => reply(turn,launch,emit,signal);
module.exports = { reply };
if (require.main === module || (!process.argv[1] && process.execArgv.includes('-e')))
  reply(JSON.parse(readFileSync(0, 'utf8'))).then(output).catch(() => { process.exitCode = 1; });
