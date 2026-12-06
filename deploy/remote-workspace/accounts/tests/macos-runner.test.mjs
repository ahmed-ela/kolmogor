import test from 'node:test';
import assert from 'node:assert/strict';
import { createServer } from 'node:http';
import { once } from 'node:events';
import { DatabaseSync } from 'node:sqlite';
import { randomUUID } from 'node:crypto';
import { setImmediate } from 'node:timers/promises';
import { MacOSRunnerBridge } from '../macos-runner.mjs';
import { WorkspaceChats } from '../chats.mjs';
import mcp from '../workspace-mcp.cjs';

const all = Number.MAX_SAFE_INTEGER;

async function startRunnerServer(bridge) {
  const server = createServer((req, res) => {
    const json = (status, body) => {
      res.writeHead(status, { 'Content-Type': 'application/json' });
      res.end(JSON.stringify(body));
    };
    const url = new URL(req.url, 'http://127.0.0.1');
    bridge.route(url.pathname, req, res, json).catch(() => {
      if (!res.headersSent) json(500, {});
    });
  });
  server.listen(0, '127.0.0.1');
  await once(server, 'listening');
  const { port } = server.address();
  return { server, base: `http://127.0.0.1:${port}` };
}

test('MacOSRunnerBridge enforces bearer auth, rejects browser headers, handles poll/heartbeat/receipt, and rotates tokens cleanly', async (t) => {
  const db = new DatabaseSync(':memory:');
  const bridge = new MacOSRunnerBridge(db, { pollHoldMs: 4000, inactivityGraceMs: 2000, commandTimeoutSeconds: 10 });
  const { server, base } = await startRunnerServer(bridge);
  t.after(async () => {
    await new Promise(resolve => server.close(resolve));
    db.close();
  });

  assert.equal(bridge.paired('alice'), false);
  const token1 = bridge.enroll('alice', 'mini-vm-1');
  assert.equal(bridge.paired('alice'), true);
  assert.equal(token1.length, 43);

  // Reject unauthenticated, browser Origin, and Cookie requests.
  const noAuth = await fetch(`${base}/api/devices/macos-runner/poll`, { method: 'POST' });
  assert.equal(noAuth.status, 403);
  const withOrigin = await fetch(`${base}/api/devices/macos-runner/poll`, {
    method: 'POST',
    headers: { Authorization: `Bearer ${token1}`, Origin: 'https://accounts.kolmogor.com' },
  });
  assert.equal(withOrigin.status, 403);
  const withCookie = await fetch(`${base}/api/devices/macos-runner/poll`, {
    method: 'POST',
    headers: { Authorization: `Bearer ${token1}`, Cookie: 'session=abc' },
  });
  assert.equal(withCookie.status, 403);

  // Start long-poll with capabilities, dispatch command, heartbeat, and complete receipt.
  const pollPromise = fetch(`${base}/api/devices/macos-runner/poll`, {
    method: 'POST',
    headers: { Authorization: `Bearer ${token1}`, 'Content-Type': 'application/json' },
    body: JSON.stringify({ capabilities: { os: '26.6.2', arch: 'arm64', swift: 'Apple Swift 6.1' } }),
  }).then(r => r.json());

  await once(bridge.polls, 'alice');
  const statusOnline = JSON.parse(bridge.status('alice').output);
  assert.equal(statusOnline.paired, true);
  assert.equal(statusOnline.online, true);
  assert.equal(statusOnline.label, 'mini-vm-1');
  assert.equal(statusOnline.capabilities.swift, 'Apple Swift 6.1');

  const runPromise = bridge.run('alice', 'swift test');
  const job = await pollPromise;
  assert.equal(job.command, 'swift test');
  assert.ok(job.id);

  // Heartbeat succeeds for active job.
  const hb = await fetch(`${base}/api/devices/macos-runner/heartbeat`, {
    method: 'POST',
    headers: { Authorization: `Bearer ${token1}`, 'Content-Type': 'application/json' },
    body: JSON.stringify({ id: job.id }),
  });
  assert.equal(hb.status, 200);
  assert.deepEqual(await hb.json(), { ok: true, aborted: false });

  // Receipt completes the command and truncates >64KB outputs safely (40KB passes untruncated).
  const bigOut = 'A'.repeat(70_000);
  const rec = await fetch(`${base}/api/devices/macos-runner/receipt`, {
    method: 'POST',
    headers: { Authorization: `Bearer ${token1}`, 'Content-Type': 'application/json' },
    body: JSON.stringify({ id: job.id, ok: true, exitCode: 0, output: bigOut }),
  });
  assert.equal(rec.status, 200);
  const result = await runPromise;
  assert.equal(result.ok, true);
  assert.ok(Buffer.byteLength(result.output, 'utf8') <= 64_000);
  assert.match(result.output, /output truncated/);

  // Rotating token revokes old token immediately.
  const token2 = bridge.enroll('alice', 'mini-vm-2');
  assert.notEqual(token2, token1);
  const oldAuth = await fetch(`${base}/api/devices/macos-runner/poll`, {
    method: 'POST',
    headers: { Authorization: `Bearer ${token1}` },
  });
  assert.equal(oldAuth.status, 403);

  // Unpairing disables runner cleanly.
  bridge.unpair('alice');
  assert.equal(bridge.paired('alice'), false);
});

test('WorkspaceChats exposes macosRunner tools only to paired owners and executes macos_terminal + macos_status end-to-end', async (t) => {
  const db = new DatabaseSync(':memory:');
  const worker = randomUUID();
  const seenTurns = [];
  let step = 0;
  const store = new WorkspaceChats(
    db,
    async (_owner, turn) => {
      seenTurns.push(turn);
      step += 1;
      if (step === 1) {
        return { status: 'action', thread: turn.thread || worker, model: turn.model, action: { tool: 'macos_status' } };
      }
      if (step === 2) {
        return {
          status: 'action',
          thread: turn.thread || worker,
          model: turn.model,
          action: { tool: 'macos_terminal', command: 'sw_vers -productVersion' },
        };
      }
      return { status: 'completed', thread: turn.thread || worker, model: turn.model, reply: `macOS reply: ${turn.toolResult?.output}` };
    },
    async () => ({ ok: true, output: 'unused' }),
  );
  store.actions.setMode('alice', 'full');
  store.actions.setMode('bob', 'full');

  const { server, base } = await startRunnerServer(store.macosRunner);
  t.after(async () => {
    await new Promise(resolve => server.close(resolve));
    db.close();
  });

  // Unpaired owner (bob) does not get macosRunner advertised and cannot execute macos_status.
  const bobChat = store.send('bob', null, randomUUID(), 'check mac', 'gemini/gemini-4-neon-xhigh');
  for (let i = 0; i < 40 && store.read('bob', bobChat.id, all).turns.at(-1).state === 'working'; i++) {
    await setImmediate();
  }
  assert.equal(seenTurns[0].macosRunner, undefined);
  const bobTurn = store.read('bob', bobChat.id, all).turns.at(-1);
  assert.equal(bobTurn.state, 'failed');
  assert.match(bobTurn.error, /no paired macOS dev VM/i);

  // Paired owner (alice) gets macosRunner: true and runs both macos_status and macos_terminal.
  step = 0;
  seenTurns.length = 0;
  const token = store.macosRunner.enroll('alice', 'kolmogor-dev-vm');
  const pollLoop = (async () => {
    const res = await fetch(`${base}/api/devices/macos-runner/poll`, {
      method: 'POST',
      headers: { Authorization: `Bearer ${token}`, 'Content-Type': 'application/json' },
      body: JSON.stringify({ capabilities: { os: '26.6.2', arch: 'arm64' } }),
    });
    const job = await res.json();
    await fetch(`${base}/api/devices/macos-runner/receipt`, {
      method: 'POST',
      headers: { Authorization: `Bearer ${token}`, 'Content-Type': 'application/json' },
      body: JSON.stringify({ id: job.id, ok: true, exitCode: 0, output: '26.6.2' }),
    });
  })();
  await once(store.macosRunner.polls, 'alice');

  const aliceChat = store.send('alice', null, randomUUID(), 'check mac', 'gemini/gemini-4-neon-xhigh');
  await pollLoop;
  for (let i = 0; i < 60 && store.read('alice', aliceChat.id, all).turns.at(-1).state === 'working'; i++) {
    await setImmediate();
  }
  assert.equal(seenTurns[0].macosRunner, true);
  const aliceTurn = store.read('alice', aliceChat.id, all).turns.at(-1);
  assert.equal(aliceTurn.state, 'completed');
  assert.equal(aliceTurn.reply, 'macOS reply: 26.6.2');

  // workspace-mcp definitions include macos_terminal & macos_status iff macosRunner=true.
  const withoutMac = mcp.definitions({ imessage: false, contacts: false, devRunner: true, macosRunner: false }).map(d => d.name);
  assert.ok(!withoutMac.includes('macos_terminal'));
  assert.ok(!withoutMac.includes('macos_status'));
  const withMac = mcp.definitions({ imessage: false, contacts: false, devRunner: true, macosRunner: true }).map(d => d.name);
  assert.ok(withMac.includes('macos_terminal'));
  assert.ok(withMac.includes('macos_status'));

  // Default bridge has no artificial wall-clock command timeout (null) and accepts >4KB commands.
  assert.equal(store.macosRunner.commandTimeoutSeconds, null);
  const bigCmd = 'echo ' + 'x'.repeat(10_000);
  const poll2 = fetch(`${base}/api/devices/macos-runner/poll`, {
    method: 'POST',
    headers: { Authorization: `Bearer ${token}`, 'Content-Type': 'application/json' },
    body: JSON.stringify({ capabilities: { os: '26.6.2' } }),
  }).then(r => r.json());
  await once(store.macosRunner.polls, 'alice');
  const run2 = store.macosRunner.run('alice', bigCmd);
  const job2 = await poll2;
  assert.equal(job2.timeoutSeconds, null);
  assert.equal(job2.command, bigCmd);
  const mediumOut = 'B'.repeat(40_000);
  await fetch(`${base}/api/devices/macos-runner/receipt`, {
    method: 'POST',
    headers: { Authorization: `Bearer ${token}`, 'Content-Type': 'application/json' },
    body: JSON.stringify({ id: job2.id, ok: true, exitCode: 0, output: mediumOut }),
  });
  const res2 = await run2;
  assert.equal(res2.ok, true);
  assert.equal(res2.output, mediumOut);
});
