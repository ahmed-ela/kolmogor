// Appended to a provider adapter for a chat exec. Its stdin stays open for the
// lifetime of this one invocation. Catalog and account probes still use plain JSON.
(async () => {
  const input = require('node:readline').createInterface({input:process.stdin,crlfDelay:Infinity});
  const controller = new AbortController();
  const emit = frame => process.stdout.write(JSON.stringify(frame)+'\n');
  async function execute(turn) {
    if (!turn.tools) return runWorkspaceTurn(turn,emit,controller.signal);
    const fs = require('node:fs'), path = require('node:path');
    const dir = fs.mkdtempSync(path.join(require('node:os').tmpdir(),'kolmogor-tools-'));
    try {
      const file = path.join(dir,'server.cjs');
      fs.writeFileSync(file, workspaceMcpSource, {mode:0o600});
      const catalog = require(file).definitions(turn.tools);
      fs.writeFileSync(path.join(dir,'tools.json'),JSON.stringify(catalog),{mode:0o600});
      const proposal = path.join(dir,'proposal.json');
      let confirmed;
      function confirm(name,content,args) {
        if (!fs.existsSync(proposal)) return false;
        const record=JSON.parse(fs.readFileSync(proposal,'utf8'));
        if (name!==record.action.tool) return false;
        if (args && !require('node:util').isDeepStrictEqual(record.action,{tool:name,...args})) return false;
        // ACP confirms completion by its typed tool event. The other two
        // transports also include the private server's correlated receipt.
        if (content !== undefined && !content.some(block=>{
          if (block.type!=='text') return false;
          try {
            const receipt=JSON.parse(block.text);
            return receipt.status==='pending_dispatch' && receipt.id===record.id;
          } catch { return false; }
        })) return false;
        confirmed=record.action;
        return true;
      }
      turn.tools = {dir, names:catalog.map(t=>t.name), spec:{command:process.execPath,args:[file,dir]}, confirm};
      const result = await runWorkspaceTurn(turn,frame=>{
        if (!fs.existsSync(proposal)) emit(frame);
      },controller.signal);
      if (!['completed','action'].includes(result.status)) return result;
      if (!fs.existsSync(proposal)) return result.status==='action' ? {status:'interrupted'} : result;
      if (!confirmed || result.rerouted || controller.signal.aborted) return {status:'interrupted'};
      const {thread,model,account} = result;
      return {status:'action',thread,model,account,action:confirmed};
    } finally {
      fs.rmSync(dir,{recursive:true,force:true});
    }
  }
  let running;
  input.on('line', line => {
    if (running) { controller.abort(); return; }
    try {
      running = execute(JSON.parse(line));
    } catch (error) { running = Promise.reject(error); }
    running.then(result => emit(controller.signal.aborted ? {status:'paused'} : result))
      .catch(() => { process.exitCode = 1; })
      .finally(() => { input.close(); process.stdin.destroy(); });
  });
  input.once('close', () => controller.abort());
})();
