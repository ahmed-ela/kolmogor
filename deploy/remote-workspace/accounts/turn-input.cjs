// Appended to a provider adapter for a chat exec. Its stdin stays open for the
// lifetime of this one invocation. Catalog and account probes still use plain JSON.
(async () => {
  const input = require('node:readline').createInterface({input:process.stdin,crlfDelay:Infinity});
  const controller = new AbortController();
  const emit = frame => process.stdout.write(JSON.stringify(frame)+'\n');
  let running;
  input.on('line', line => {
    if (running) { controller.abort(); return; }
    try {
      running = runWorkspaceTurn(JSON.parse(line),emit,controller.signal);
    } catch (error) { running = Promise.reject(error); }
    running.then(result => emit(controller.signal.aborted ? {status:'paused'} : result))
      .catch(() => { process.exitCode = 1; })
      .finally(() => { input.close(); process.stdin.destroy(); });
  });
  input.once('close', () => controller.abort());
})();
