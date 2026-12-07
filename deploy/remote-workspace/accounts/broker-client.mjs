import { connect } from 'node:net';

const publicErrors = new Map([
  ['This server has reached its workspace capacity.', 503],
  ['Start a new sign-in.', 409],
  ['Invalid authorization code.', 400],
  ['The provider could not start sign-in.', 502],
]);
export class WorkspaceError extends Error {
  constructor(message) {
    super(message);
    this.status = publicErrors.get(message);
  }
}

export function workspaceBroker(path) {
  function request(workspace, action, provider, code, turn, onDelta, signal, onTool) {
    const socket = connect(path);
    // A write-side EOF interrupts this exact invocation. Keep the read side
    // open for the broker's terminal receipt.
    const interrupt = () => { if (!socket.connecting) socket.end(); };
    socket.once('connect', () => {
      socket.write(JSON.stringify({ workspace, action, provider, code, turn }) + '\n');
      if (signal?.aborted) socket.end();
    });
    signal?.addEventListener('abort',interrupt,{once:true});
    return new Promise((resolve, reject) => {
      const maxBytes = action === 'chat' ? 10 * 1024 * 1024 : action === 'tool' ? 2 * 1024 * 1024 : ['chat-models','chat-usage'].includes(action) ? 512 * 1024 : 8192;
      let response = Buffer.alloc(0);
      let handling;
      const fail = () => {
        finish();
        socket.destroy();
        Promise.resolve(handling).then(() => reject(Error('Workspace service unavailable')));
      };
      const native = action === 'chat' && turn?.model?.startsWith('claude/') && turn.workspaceTools;
      const channel = new AbortController();
      const actionSignal = signal ? AbortSignal.any([signal,channel.signal]) : channel.signal;
      const seen = new Set();
      let pending = false;
      // Match macOS Desktop: interactive chat turns and tool invocations have no artificial wall-clock timeout;
      // they end on completion, error, EOF, or user cancellation via signal. Control/metadata ops keep a 150s cap.
      const timeout = (action === 'chat' || action === 'tool') ? null : setTimeout(fail, 150_000);
      async function answer(request) {
        pending = true;
        try {
          const {stop,toolResult} = await onTool(request,actionSignal);
          if (actionSignal.aborted) return;
          if (stop) { finish(); socket.destroy(); resolve(stop); return; }
          if (!toolResult || toolResult.tool !== request.action.tool) throw Error('Invalid workspace receipt');
          pending = false;
          socket.write(JSON.stringify({id:request.id,toolResult})+'\n');
        } catch { if (!channel.signal.aborted) fail(); }
      }
      const finish = () => {
        channel.abort();
        signal?.removeEventListener('abort',interrupt);
        if (timeout) clearTimeout(timeout);
        socket.off('error', fail);
        socket.off('end', fail);
        socket.off('data', read);
      };
      function read(chunk) {
        response = Buffer.concat([response, chunk]);
        try {
          let newline;
          let data;
          while ((newline = response.indexOf(10)) >= 0) {
            if (newline > maxBytes) throw Error('Invalid broker response');
            data = JSON.parse(response.subarray(0, newline).toString());
            response = response.subarray(newline + 1);
            if (native && data.toolRequest) {
              const request = data.toolRequest;
              if (!onTool || pending || actionSignal.aborted || seen.has(request.id) || request.model !== turn.model ||
                  !/^[a-f0-9-]{36}$/.test(request.id)) throw Error('Unexpected native tool request');
              seen.add(request.id);
              handling = answer(request);
              data = undefined;
              continue;
            }
            if (pending && !(signal?.aborted && data.status === 'paused')) throw Error('Unfinished native tool request');
            if (action !== 'chat' || !Object.hasOwn(data, 'delta')) break;
            if (typeof data.delta !== 'string') throw Error('Invalid chat delta');
            onDelta(data.delta);
            data = undefined;
          }
          if (data === undefined) {
            if (response.length > maxBytes) throw Error('Invalid broker response');
            return;
          }
          finish();
          if (publicErrors.has(data.error)) throw new WorkspaceError(data.error);
          if (data.error) throw Error('Workspace operation failed');
          if (action === 'display') {
            if (data.display !== true) throw Error('Display unavailable');
            socket.pause();
            if (response.length) socket.unshift(response);
            resolve(socket);
          } else {
            socket.end();
            Promise.resolve(handling).then(() => resolve(data));
          }
        } catch (err) {
          finish();
          socket.destroy();
          Promise.resolve(handling).then(() => reject(err));
        }
      }
      socket.on('error', fail);
      socket.on('end', fail);
      socket.on('data', read);
    });
  }
  return { call: request, chat: (workspace, turn, onDelta, signal, onTool) => request(workspace, 'chat', undefined, undefined, turn, onDelta, signal, onTool),
    tool: (workspace, action, signal) => request(workspace, 'tool', undefined, undefined, action, undefined, signal),
    display: (workspace, layout) => request(workspace, 'display', undefined, undefined, layout) };
}
