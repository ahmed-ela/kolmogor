import test from 'node:test';
import assert from 'node:assert/strict';
import { DatabaseSync } from 'node:sqlite';
import { randomUUID } from 'node:crypto';
import { EventEmitter } from 'node:events';
import { PassThrough, Writable } from 'node:stream';
import { setImmediate } from 'node:timers/promises';
import { WorkspaceChats } from '../chats.mjs';
import claudeWorker from '../claude-chat.cjs';

const all = Number.MAX_SAFE_INTEGER;

test('turns have no artificial per-turn action count cap for dev or browser tools while duplicate iMessage guard stays enforced', async () => {
  const db = new DatabaseSync(':memory:');
  const worker = randomUUID();
  let mode = 'dev_many';
  let steps = 0;
  const dispatched = [];
  const store = new WorkspaceChats(
    db,
    async (_owner, turn) => {
      steps += 1;
      if (mode === 'dev_many') {
        if (steps <= 220) {
          return {
            status: 'action',
            thread: turn.thread || worker,
            model: turn.model,
            action: steps % 25 === 0 ? { tool: 'deploy_status' } : { tool: 'dev_terminal', command: `echo step-${steps}` },
          };
        }
        return { status: 'completed', thread: turn.thread || worker, model: turn.model, reply: '220 dev steps done' };
      }
      if (mode === 'browser_many') {
        if (steps <= 45) {
          return {
            status: 'action',
            thread: turn.thread || worker,
            model: turn.model,
            action: { tool: 'browser_tabs' },
          };
        }
        return { status: 'completed', thread: turn.thread || worker, model: turn.model, reply: '45 browser steps done' };
      }
      return {
        status: 'action',
        thread: turn.thread || worker,
        model: turn.model,
        action: { tool: 'imessage_send', recipient: 'self', text: 'duplicate ping' },
      };
    },
    async (_workspace, action) => {
      dispatched.push(action.tool);
      return { ok: true, output: 'ok' };
    },
  );
  store.actions.setMode('alice', 'full');

  // 1. 220 dev_terminal / deploy_status actions complete cleanly (no artificial cap).
  const chat = store.send('alice', null, randomUUID(), 'run large dev task', 'gemini/gemini-4-neon-xhigh');
  for (let i = 0; i < 300 && store.read('alice', chat.id, all).turns.at(-1).state === 'working'; i++) {
    await setImmediate();
  }
  const devTurn = store.read('alice', chat.id, all).turns.at(-1);
  assert.equal(devTurn.state, 'completed');
  assert.equal(devTurn.reply, '220 dev steps done');
  assert.equal(dispatched.length, 220);

  // 2. 45 browser actions also complete cleanly (no artificial phone-only 32 cap).
  mode = 'browser_many';
  steps = 0;
  dispatched.length = 0;
  store.send('alice', chat.id, randomUUID(), 'multi-page browser task', 'gemini/gemini-4-neon-xhigh');
  for (let i = 0; i < 100 && store.read('alice', chat.id, all).turns.at(-1).state === 'working'; i++) {
    await setImmediate();
  }
  const browserTurn = store.read('alice', chat.id, all).turns.at(-1);
  assert.equal(browserTurn.state, 'completed');
  assert.equal(browserTurn.reply, '45 browser steps done');
  assert.equal(dispatched.length, 45);

  // 3. Genuine side-effect guards (duplicate iMessage send) remain enforced.
  store.messages.enroll('alice');
  store.messages.send = async () => ({ ok: true, output: 'accepted' });
  mode = 'imessage_dup';
  steps = 0;
  store.send('alice', chat.id, randomUUID(), 'send once', 'gemini/gemini-4-neon-xhigh');
  for (let i = 0; i < 40 && store.read('alice', chat.id, all).turns.at(-1).state === 'working'; i++) {
    await setImmediate();
  }
  const msgTurn = store.read('alice', chat.id, all).turns.at(-1);
  assert.equal(msgTurn.state, 'failed');
  assert.match(msgTurn.error, /already requested in this turn/i);
  db.close();
});

test('Claude native worker supports >210 dev/macos tool calls without a count cap and uses 24h MCP workspace timeout', async () => {
  const thread = randomUUID();
  const totalCalls = 215;
  let initTimeout = null;
  let step = 0;
  const start = () => {
    const proc = new EventEmitter();
    proc.stdout = new PassThrough();
    const emit = (obj) => proc.stdout.write(JSON.stringify(obj) + '\n');
    let buf = '';
    const emitToolStep = () => {
      step += 1;
      const toolId = `toolu_${step}`;
      const toolName = step % 2 === 0 ? 'macos_terminal' : 'dev_terminal';
      const args = { command: `echo ${step}` };
      emit({
        type: 'assistant',
        session_id: thread,
        message: {
          model: 'claude-opus-4-6',
          content: [{ type: 'tool_use', id: toolId, name: `mcp__workspace__${toolName}`, input: args }],
        },
      });
      emit({
        type: 'control_request',
        request_id: `mcp-${step}`,
        request: {
          subtype: 'mcp_message',
          server_name: 'workspace',
          message: {
            jsonrpc: '2.0',
            id: step,
            method: 'tools/call',
            params: { name: toolName, arguments: args },
          },
        },
      });
    };
    proc.stdin = new Writable({
      write(chunk, _, done) {
        buf += chunk.toString();
        let idx;
        while ((idx = buf.indexOf('\n')) >= 0) {
          const line = buf.slice(0, idx);
          buf = buf.slice(idx + 1);
          if (!line.trim()) continue;
          const msg = JSON.parse(line);
          if (msg.type === 'control_request' && msg.request?.subtype === 'initialize') {
            initTimeout = msg.request?.sdkMcpServerConfigs?.workspace?.timeout ?? null;
            emit({
              type: 'control_response',
              response: {
                request_id: msg.request_id,
                response: {
                  account: { email: 'dev@example.com' },
                  models: [{ resolvedModel: 'claude-opus-4-6', value: 'default' }],
                },
              },
            });
          } else if (msg.type === 'user') {
            emitToolStep();
          } else if (msg.type === 'control_response') {
            const rpc = msg.response?.response?.mcp_response;
            emit({
              type: 'user',
              session_id: thread,
              message: {
                role: 'user',
                content: [{ type: 'tool_result', tool_use_id: `toolu_${step}`, is_error: false, content: rpc.result.content }],
              },
            });
            if (step < totalCalls) {
              emitToolStep();
            } else {
              emit({
                type: 'assistant',
                session_id: thread,
                message: { model: 'claude-opus-4-6', content: [{ type: 'text', text: 'completed 215 claude calls' }] },
              });
              emit({
                type: 'result',
                session_id: thread,
                subtype: 'success',
                is_error: false,
                result: 'completed 215 claude calls',
              });
            }
          }
        }
        done();
      },
      final(done) {
        proc.stdout.end();
        proc.emit('close', 0);
        done();
      },
    });
    return proc;
  };

  let requested = 0;
  const result = await claudeWorker.reply(
    {
      thread,
      prompt: 'run 215 steps',
      model: 'claude-opus-4-6',
      tools: {
        catalog: [
          { name: 'dev_terminal', inputSchema: { type: 'object', properties: { command: { type: 'string' } }, required: ['command'] } },
          { name: 'macos_terminal', inputSchema: { type: 'object', properties: { command: { type: 'string' } }, required: ['command'] } },
        ],
        request: async ({ action }) => {
          requested += 1;
          return { tool: action.tool, ok: true, output: `out-${requested}` };
        },
      },
    },
    start,
  );
  assert.equal(initTimeout, 86400000);
  assert.equal(requested, totalCalls);
  assert.equal(result.status, 'completed');
  assert.equal(result.reply, 'completed 215 claude calls');
});

test('remote server matches macOS Desktop parity: >2 concurrent chats, large prompts/replies/commands/outputs, and no default approval timeout', async () => {
  const db = new DatabaseSync(':memory:');
  const resolvers = new Map();
  const dispatchedCommands = [];
  const store = new WorkspaceChats(
    db,
    async (_owner, turn, onDelta) => {
      if (turn.prompt?.startsWith('concurrent-')) {
        const d = Promise.withResolvers();
        resolvers.set(turn.prompt, { resolve: d.resolve, model: turn.model });
        return d.promise;
      }
      if (turn.toolResult) {
        const bigReply = 'R'.repeat(150_000) + ':' + turn.toolResult.output.length;
        onDelta(bigReply);
        return { status: 'completed', thread: turn.thread, model: turn.model, reply: bigReply };
      }
      const bigCmd = 'echo ' + 'C'.repeat(12_000);
      return {
        status: 'action',
        thread: turn.thread || randomUUID(),
        model: turn.model,
        action: { tool: 'terminal', command: bigCmd },
      };
    },
    async (_workspace, action) => {
      dispatchedCommands.push(action.command);
      return { ok: true, output: 'O'.repeat(50_000) };
    },
  );
  store.actions.setMode('alice', 'full');

  // 1. Default approval timeout is null (no artificial expiry, matching macOS Desktop).
  assert.equal(store.actions.timeout, null);

  // 2. Four separate chats can run concurrently without hitting a 2-turn cap.
  const chats = [];
  for (let i = 1; i <= 4; i++) {
    chats.push(store.send('alice', null, randomUUID(), `concurrent-${i}`, 'gemini/gemini-4-neon-xhigh'));
  }
  assert.equal(resolvers.size, 4);
  for (const [label, entry] of resolvers) {
    entry.resolve({ status: 'completed', thread: randomUUID(), model: entry.model, reply: `done-${label}` });
  }
  for (let i = 0; i < 40 && chats.some(c => store.read('alice', c.id, all).turns.at(-1).state === 'working'); i++) {
    await setImmediate();
  }
  for (let i = 0; i < 4; i++) {
    const t = store.read('alice', chats[i].id, all).turns.at(-1);
    assert.equal(t.state, 'completed');
    assert.equal(t.reply, `done-concurrent-${i + 1}`);
  }

  // 3. Large prompt (>8KB), large terminal command (>4KB), large terminal output (>24KB), and large reply (>96KB) succeed.
  const bigPrompt = 'P'.repeat(20_000);
  const bigChat = store.send('alice', null, randomUUID(), bigPrompt, 'gemini/gemini-4-neon-xhigh');
  for (let i = 0; i < 40 && store.read('alice', bigChat.id, all).turns.at(-1).state === 'working'; i++) {
    await setImmediate();
  }
  const bigTurn = store.read('alice', bigChat.id, all).turns.at(-1);
  assert.equal(bigTurn.state, 'completed');
  assert.equal(dispatchedCommands.length, 1);
  assert.ok(dispatchedCommands[0].length > 12_000);
  assert.equal(bigTurn.reply, 'R'.repeat(150_000) + ':50000');

  db.close();
});
