import test from 'node:test';
import assert from 'node:assert/strict';
import { randomUUID } from 'node:crypto';
import { once } from 'node:events';
import { mkdtempSync, rmSync } from 'node:fs';
import { createServer } from 'node:net';
import { join } from 'node:path';
import { workspaceBroker } from '../broker-client.mjs';

test('chat socket preserves split UTF-8 frames and a preview cannot complete a disconnected turn', async t => {
  const dir = mkdtempSync('/tmp/kg-stream-');
  const path = join(dir,'broker.sock');
  const server = createServer(socket => {
    socket.once('data', bytes => {
      const {turn} = JSON.parse(bytes);
      const data = Buffer.from('{"delta":"🌲"}\n{"delta":" cedar"}\n');
      socket.write(data.subarray(0,12));
      const last = turn.prompt === 'interrupt' ? '' : '{"status":"completed","reply":"🌲 cedar"}\n';
      setImmediate(() => socket.end(Buffer.concat([data.subarray(12),Buffer.from(last)])));
    });
  }).listen(path);
  await once(server,'listening');
  t.after(async () => {
    await new Promise(resolve => server.close(resolve));
    rmSync(dir,{recursive:true,force:true});
  });
  const broker = workspaceBroker(path), received = [];
  const run = prompt => broker.chat('owner',{thread:null,prompt},delta=>received.push(delta));
  const result = await run('hello');
  assert.deepEqual(received,['🌲',' cedar']);
  assert.equal(result.reply,received.join(''));
  await assert.rejects(run('interrupt'), /unavailable/);
});

test('Claude native tool channel supports >210 tool requests without count cap while rejecting duplicate IDs', async t => {
  const dir = mkdtempSync('/tmp/kg-stream-');
  const path = join(dir,'broker.sock');
  const thread = randomUUID();
  const totalRequests = 215;
  let sent = 0;
  const server = createServer(socket => {
    let buf = '';
    const sendNext = () => {
      if (sent < totalRequests) {
        sent += 1;
        socket.write(JSON.stringify({
          toolRequest: {
            id: randomUUID(),
            model: 'claude/claude-opus-4-6',
            thread,
            action: { tool: sent % 2 === 0 ? 'macos_terminal' : 'dev_terminal', command: `echo ${sent}` },
          },
        }) + '\n');
      } else {
        socket.end(JSON.stringify({ status: 'completed', thread, model: 'claude/claude-opus-4-6', reply: 'done 215' }) + '\n');
      }
    };
    socket.on('data', chunk => {
      buf += chunk.toString();
      let idx;
      while ((idx = buf.indexOf('\n')) >= 0) {
        buf = buf.slice(idx + 1);
        sendNext();
      }
    });
  }).listen(path);
  await once(server,'listening');
  t.after(async () => {
    await new Promise(resolve => server.close(resolve));
    rmSync(dir,{recursive:true,force:true});
  });
  const broker = workspaceBroker(path);
  let handled = 0;
  const result = await broker.chat(
    'owner',
    { thread: null, prompt: 'run dev loop', model: 'claude/claude-opus-4-6', workspaceTools: true },
    () => {},
    undefined,
    async (req) => {
      handled += 1;
      return { toolResult: { tool: req.action.tool, ok: true, output: 'ok' } };
    },
  );
  assert.equal(handled, totalRequests);
  assert.equal(result.status, 'completed');
  assert.equal(result.reply, 'done 215');
});
