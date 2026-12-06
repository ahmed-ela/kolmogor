import test from 'node:test';
import assert from 'node:assert/strict';
import { DatabaseSync } from 'node:sqlite';
import { randomUUID } from 'node:crypto';
import { EventEmitter } from 'node:events';
import { PassThrough, Writable } from 'node:stream';
import { setImmediate } from 'node:timers/promises';
import { WorkspaceChats, maxStandardActionsPerTurn, maxTurnActions } from '../chats.mjs';
import claudeWorker from '../claude-chat.cjs';

const all = Number.MAX_SAFE_INTEGER;

test('allows up to maxTurnActions shell/dev actions per turn while preserving maxStandardActionsPerTurn for browser/other tools', async () => {
  const db = new DatabaseSync(':memory:');
  const worker = randomUUID();
  let mode = 'shell_pass';
  let steps = 0;
  const dispatched = [];
  const store = new WorkspaceChats(
    db,
    async (_owner, turn) => {
      steps += 1;
      if (mode === 'shell_pass') {
        if (steps <= 40) {
          return {
            status: 'action',
            thread: turn.thread || worker,
            model: turn.model,
            action: steps === 20 ? { tool: 'deploy_status' } : { tool: 'dev_terminal', command: `echo step-${steps}` },
          };
        }
        return { status: 'completed', thread: turn.thread || worker, model: turn.model, reply: 'all 40 dev steps done' };
      }
      if (mode === 'shell_overflow') {
        return {
          status: 'action',
          thread: turn.thread || worker,
          model: turn.model,
          action: { tool: 'dev_terminal', command: `echo ${steps}` },
        };
      }
      return {
        status: 'action',
        thread: turn.thread || worker,
        model: turn.model,
        action: { tool: 'browser_tabs' },
      };
    },
    async (_workspace, action) => {
      dispatched.push(action.tool);
      return { ok: true, output: 'ok' };
    },
  );
  store.actions.setMode('alice', 'full');

  // 1. 40 dev_terminal / deploy_status actions complete cleanly (> 32).
  const chat = store.send('alice', null, randomUUID(), 'run dev task', 'gemini/gemini-4-neon-xhigh');
  for (let i = 0; i < 60 && store.read('alice', chat.id, all).turns.at(-1).state === 'working'; i++) {
    await setImmediate();
  }
  const firstTurn = store.read('alice', chat.id, all).turns.at(-1);
  assert.equal(firstTurn.state, 'completed');
  assert.equal(firstTurn.reply, 'all 40 dev steps done');
  assert.equal(dispatched.length, 40);

  // 2. Non-shell actions still stop cleanly at maxStandardActionsPerTurn (32).
  mode = 'standard_overflow';
  steps = 0;
  dispatched.length = 0;
  store.send('alice', chat.id, randomUUID(), 'loop browser tabs', 'gemini/gemini-4-neon-xhigh');
  for (let i = 0; i < 60 && store.read('alice', chat.id, all).turns.at(-1).state === 'working'; i++) {
    await setImmediate();
  }
  const browserTurn = store.read('alice', chat.id, all).turns.at(-1);
  assert.equal(browserTurn.state, 'failed');
  assert.match(browserTurn.error, /workspace action limit/i);
  assert.equal(dispatched.length, maxStandardActionsPerTurn);

  // 3. Shell actions still enforce the upper cap at maxTurnActions (200).
  mode = 'shell_overflow';
  steps = 0;
  dispatched.length = 0;
  store.send('alice', chat.id, randomUUID(), 'loop dev terminal', 'gemini/gemini-4-neon-xhigh');
  for (let i = 0; i < 250 && store.read('alice', chat.id, all).turns.at(-1).state === 'working'; i++) {
    await setImmediate();
  }
  const devOverflowTurn = store.read('alice', chat.id, all).turns.at(-1);
  assert.equal(devOverflowTurn.state, 'failed');
  assert.match(devOverflowTurn.error, /workspace action limit/i);
  assert.equal(dispatched.length, maxTurnActions);
  db.close();
});

test('Claude native worker accepts >33 dev_terminal tool calls and sets 660s MCP workspace timeout', async () => {
  const thread = randomUUID();
  const totalCalls = 40;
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
      const args = { command: `echo ${step}` };
      emit({
        type: 'assistant',
        session_id: thread,
        message: {
          model: 'claude-opus-4-6',
          content: [{ type: 'tool_use', id: toolId, name: 'mcp__workspace__dev_terminal', input: args }],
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
            params: { name: 'dev_terminal', arguments: args },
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
                message: { model: 'claude-opus-4-6', content: [{ type: 'text', text: 'completed 40 claude dev calls' }] },
              });
              emit({
                type: 'result',
                session_id: thread,
                subtype: 'success',
                is_error: false,
                result: 'completed 40 claude dev calls',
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
      prompt: 'run 40 dev steps',
      model: 'claude-opus-4-6',
      tools: {
        catalog: [{ name: 'dev_terminal', inputSchema: { type: 'object', properties: { command: { type: 'string' } }, required: ['command'] } }],
        request: async () => {
          requested += 1;
          return { tool: 'dev_terminal', ok: true, output: `out-${requested}` };
        },
      },
    },
    start,
  );
  assert.equal(initTimeout, 660000);
  assert.equal(requested, totalCalls);
  assert.equal(result.status, 'completed');
  assert.equal(result.reply, 'completed 40 claude dev calls');
});
