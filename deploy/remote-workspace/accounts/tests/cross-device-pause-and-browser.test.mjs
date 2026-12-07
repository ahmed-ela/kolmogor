import test from 'node:test';
import assert from 'node:assert/strict';
import { DatabaseSync } from 'node:sqlite';
import { randomUUID } from 'node:crypto';
import { EventEmitter } from 'node:events';
import { PassThrough, Writable } from 'node:stream';
import { setImmediate } from 'node:timers/promises';

import { WorkspaceChats } from '../chats.mjs';
import { WorkspaceAgents } from '../agents.mjs';
import workspaceMcp from '../workspace-mcp.cjs';
import browserActionMod from '../browser-action.cjs';
import codexWorker from '../codex-chat.cjs';
import geminiWorker from '../gemini-chat.cjs';

const { browserAction, webURL } = browserActionMod;
const all = Number.MAX_SAFE_INTEGER;

test('bidirectional cross-device pause works for both Mac-initiated and Server-initiated turns', async () => {
  const db = new DatabaseSync(':memory:');
  let serverAbortSignal = null;
  let serverTurnResolver = null;
  const events = [];

  const chats = new WorkspaceChats(
    db,
    async (_owner, turn, _onDelta, signal) => {
      serverAbortSignal = signal;
      return await new Promise((resolve) => {
        serverTurnResolver = resolve;
        signal?.addEventListener('abort', () => resolve({ status: 'paused' }), { once: true });
      });
    },
    async () => ({ ok: true, output: 'ok' }),
  );
  const agents = new WorkspaceAgents(db, chats);
  chats.setHooks(agents.chatHooks());

  agents.hub.addSubscriber('alice', {
    token: 'tok-mac',
    send: (env) => events.push(env),
    close: () => {},
  });

  // 1. Mobile pauses a Mac-initiated turn -> server marks pause_requested, publishes turn_pause_requested,
  //    does NOT crash on missing live.controller, and settles cleanly as 'paused' when Mac mirrors stop.
  const agentId = randomUUID();
  const chatId = randomUUID();
  const macReq = randomUUID();
  agents.create('alice', { id: agentId, activeChatId: chatId, name: 'random' }, 'mac-1');
  agents.mirrorTurnStart(
    'alice',
    agentId,
    chatId,
    { request: macReq, prompt: 'Check medical bill', state: 'working', source: 'mac', model: 'gpt-5.4' },
    'mac-1',
  );

  const pauseMacRes = agents.pauseTurn('alice', agentId, chatId, macReq, 'web-phone-1');
  assert.equal(pauseMacRes.received, true);

  const pauseEvent = events.find((e) => e.kind === 'turn_pause_requested' && e.request === macReq);
  assert.ok(pauseEvent, 'expected turn_pause_requested event for Mac turn');
  assert.equal(pauseEvent.originClientId, 'web-phone-1');
  assert.equal(pauseEvent.payload.source, 'mac');
  assert.equal(pauseEvent.payload.pauseRequested, true);

  // Mac interrupts locally and mirrors interrupted with error: null -> server publishes state: 'paused'.
  agents.mirrorTurnUpdate(
    'alice',
    agentId,
    chatId,
    macReq,
    { state: 'interrupted', error: null, reply: null },
    'mac-1',
  );
  const settledMac = events.find((e) => e.kind === 'turn_settled' && e.request === macReq);
  assert.ok(settledMac);
  assert.equal(settledMac.payload.state, 'paused');

  // 2. Mac pauses a Phone/Server-initiated turn -> aborts server AbortController and emits turn_pause_requested + paused.
  const phoneReq = randomUUID();
  agents.sendMessage(
    'alice',
    agentId,
    { request: phoneReq, prompt: 'When is my medical bill due', model: 'gpt-5.4', source: 'phone' },
    'alice@example.com',
    'web-phone-1',
  );
  for (let i = 0; i < 20 && !serverAbortSignal; i++) await setImmediate();
  assert.ok(serverAbortSignal, 'server turn should be running');
  assert.equal(serverAbortSignal.aborted, false);

  const pauseServerRes = agents.pauseTurn('alice', agentId, chatId, phoneReq, 'mac-1');
  assert.equal(pauseServerRes.received, true);
  assert.equal(serverAbortSignal.aborted, true);

  for (let i = 0; i < 30 && chats.read('alice', chatId, all).turns.at(-1).state === 'working'; i++) {
    await setImmediate();
  }
  const serverTurn = chats.read('alice', chatId, all).turns.at(-1);
  assert.equal(serverTurn.state, 'paused');
  const serverPauseEv = events.find((e) => e.kind === 'turn_pause_requested' && e.request === phoneReq);
  assert.ok(serverPauseEv);
  assert.equal(serverPauseEv.originClientId, 'mac-1');
  assert.equal(serverPauseEv.payload.source, 'phone');

  // 3. Mac pauses its own local turn directly (wasPaused: true) -> Mobile sees state: 'paused'.
  const macSelfReq = randomUUID();
  agents.mirrorTurnStart(
    'alice',
    agentId,
    chatId,
    { request: macSelfReq, prompt: 'Local work', state: 'working', source: 'mac', model: 'gpt-5.4' },
    'mac-1',
  );
  agents.mirrorTurnUpdate(
    'alice',
    agentId,
    chatId,
    macSelfReq,
    { state: 'interrupted', error: null, pauseRequested: true },
    'mac-1',
  );
  const settledSelf = events.find((e) => e.kind === 'turn_settled' && e.request === macSelfReq);
  assert.equal(settledSelf.payload.state, 'paused');
  assert.equal(settledSelf.payload.pauseRequested, true);

  void serverTurnResolver;
  db.close();
});

test('browser/tool dispatch errors and invalid args return recoverable tool receipts instead of aborting the turn', async () => {
  const db = new DatabaseSync(':memory:');
  const worker = randomUUID();
  let step = 0;
  let seenToolError = null;
  const store = new WorkspaceChats(
    db,
    async (_owner, turn) => {
      step += 1;
      if (step === 1) {
        return {
          status: 'action',
          thread: turn.thread || worker,
          model: turn.model,
          action: { tool: 'browser_open', url: 'https://mail.google.com' },
        };
      }
      if (step === 2) {
        seenToolError = turn.toolResult;
        return {
          status: 'completed',
          thread: turn.thread || worker,
          model: turn.model,
          reply: 'Recovered cleanly after tool failure.',
        };
      }
      return { status: 'completed', thread: worker, model: turn.model, reply: 'done' };
    },
    async () => {
      throw new Error('Transient browser timeout');
    },
  );
  store.actions.setMode('alice', 'full');

  const chat = store.send('alice', null, randomUUID(), 'When is my medical bill due', 'gemini/gemini-4-neon-xhigh');
  for (let i = 0; i < 40 && store.read('alice', chat.id, all).turns.at(-1).state === 'working'; i++) {
    await setImmediate();
  }
  const turn = store.read('alice', chat.id, all).turns.at(-1);
  assert.equal(turn.state, 'completed');
  assert.equal(turn.reply, 'Recovered cleanly after tool failure.');
  assert.equal(seenToolError?.ok, false);
  assert.match(seenToolError?.output || '', /Transient browser timeout/);

  // Invalid action args also return a recoverable receipt instead of crashing.
  const badOutcome = await store.actions.perform(
    'alice',
    chat.id,
    turn.request,
    { tool: 'browser_scroll', tab: 'abc', url: 'https://example.com', direction: 'sideways' },
    () => {},
  );
  assert.equal(badOutcome.stopped, undefined);
  assert.equal(badOutcome.receipt.ok, false);
  assert.match(badOutcome.receipt.output, /Invalid arguments/);

  // Unconfirmed imessage_send still hard-stops to prevent duplicate sends.
  store.messages.enroll('alice');
  store.messages.send = async () => {
    throw new Error('Unconfirmed Messages submission');
  };
  const msgReq = randomUUID();
  step = 0;
  const msgChat = new WorkspaceChats(
    db,
    async (_owner, turnArg) => ({
      status: 'action',
      thread: turnArg.thread || worker,
      model: turnArg.model,
      action: { tool: 'imessage_send', recipient: 'self', text: 'hello' },
    }),
    async () => ({ ok: true, output: 'ok' }),
  );
  msgChat.actions.setMode('alice', 'full');
  msgChat.messages.send = async () => {
    throw new Error('Unconfirmed Messages submission');
  };
  const c2 = msgChat.send('alice', null, msgReq, 'text me', 'gemini/gemini-4-neon-xhigh');
  for (let i = 0; i < 40 && msgChat.read('alice', c2.id, all).turns.at(-1).state === 'working'; i++) {
    await setImmediate();
  }
  const t2 = msgChat.read('alice', c2.id, all).turns.at(-1);
  assert.equal(t2.state, 'failed');
  assert.match(t2.error, /iMessage/);

  db.close();
});

test('browser_open handles Google sign-in redirects without throwing and browser_read supports >32 controls, query, view, and SPA URL updates', async () => {
  // webURL allows ordinary billing/support query params while keeping auth/OAuth/internal URLs blocked.
  assert.equal(webURL('https://billing.example.org/pay?code=12345'), 'https://billing.example.org/pay?code=12345');
  assert.equal(webURL('https://support.example.org/view?ticket=9981'), 'https://support.example.org/view?ticket=9981');
  assert.throws(() => webURL('https://accounts.google.com/v3/signin'), /sign-in/i);
  assert.throws(() => webURL('https://example.org/cb?code=abc&state=xyz'), /sign-in/i);
  assert.throws(() => webURL('https://example.org/#access_token=secret'), /sign-in/i);
  assert.throws(() => webURL('http://127.0.0.1/secret'), /ordinary website/i);

  // Mock browser context testing browser_open redirect to accounts.google.com -> signInRequired (never throws!)
  const authTabId = 'A'.repeat(32);
  let currentUrl = 'about:blank';
  const mockAuthPage = {
    url: () => currentUrl,
    title: async () => 'Sign in - Google Accounts',
    goto: async () => {
      currentUrl = 'https://accounts.google.com/ServiceLogin?continue=https%3A%2F%2Fmail.google.com%2Fmail%2Fu%2F0%2F';
    },
    frames: () => [mockAuthPage],
    mainFrame: () => mockAuthPage,
    evaluate: async () => false,
    close: async () => {},
  };
  const mockCdp = {
    send: async (method) => {
      if (method === 'Target.getTargetInfo') return { targetInfo: { targetId: authTabId, openerId: null } };
      if (method === 'Page.getNavigationHistory') {
        return {
          currentIndex: 1,
          entries: [
            { id: 1, url: 'about:blank', userTypedURL: 'about:blank' },
            { id: 2, url: currentUrl, userTypedURL: 'https://mail.google.com/' },
          ],
        };
      }
      if (method === 'Page.getFrameTree') return { frameTree: { frame: { id: 'f1', loaderId: 'L1', url: currentUrl } } };
      return {};
    },
  };
  const authContext = {
    pages: () => [mockAuthPage],
    newPage: async () => mockAuthPage,
    newCDPSession: async () => mockCdp,
  };

  const opened = await browserAction(authContext, { tool: 'browser_open', url: 'https://mail.google.com' });
  assert.equal(opened.ok, false);
  assert.equal(opened.signInRequired, true);
  assert.equal(opened.tab, authTabId);
  const openMeta = JSON.parse(opened.output);
  assert.equal(openMeta.tab, authTabId);
  assert.equal(openMeta.signInRequired, true);
  assert.equal(openMeta.host, 'accounts.google.com');

  // Calling browser_read on that redirected tab recognizes the 302 redirect via userTypedURL/continue and returns signInRequired!
  const readAuth = await browserAction(authContext, { tool: 'browser_read', tab: authTabId, url: 'https://mail.google.com/' });
  assert.equal(readAuth.ok, false);
  assert.equal(readAuth.signInRequired, true);

  // Mock Gmail/Calendar SPA page with 80 controls and URL hash change: browser_read succeeds, finds >32 controls, and supports query!
  const spaTabId = 'B'.repeat(32);
  const spaUrl = 'https://mail.google.com/mail/u/0/#inbox';
  const axNodes = [
    { ignored: false, role: { value: 'RootWebArea' }, name: { value: 'Inbox - elaminahmed03@gmail.com' } },
  ];
  for (let i = 1; i <= 75; i++) {
    axNodes.push({
      ignored: false,
      role: { value: i === 60 ? 'row' : 'button' },
      name: { value: i === 60 ? 'UCSF Medical Center - Statement due Dec 18, 2026 - $142.00' : `Toolbar item ${i}` },
      backendDOMNodeId: 100 + i,
    });
  }
  axNodes.push({
    ignored: false,
    role: { value: 'StaticText' },
    name: { value: 'Your UCSF medical bill of $142.00 is due on December 18, 2026.' },
  });
  const mockSpaPage = {
    url: () => spaUrl,
    title: async () => 'Inbox - elaminahmed03@gmail.com',
    frames: () => [mockSpaPage],
    mainFrame: () => mockSpaPage,
  };
  const spaContext = {
    pages: () => [mockSpaPage],
    newCDPSession: async () => ({
      send: async (method) => {
        if (method === 'Target.getTargetInfo') return { targetInfo: { targetId: spaTabId, openerId: null } };
        if (method === 'Page.getFrameTree') return { frameTree: { frame: { id: 'f2', loaderId: 'L2', url: spaUrl } } };
        if (method === 'Accessibility.getFullAXTree') return { nodes: axNodes };
        return {};
      },
    }),
  };

  // Even though action.url is the pre-hash URL, browser_read succeeds and reports the live SPA URL + all 75 controls!
  const fullRead = await browserAction(spaContext, {
    tool: 'browser_read',
    tab: spaTabId,
    url: 'https://mail.google.com/mail/u/0/',
  });
  assert.equal(fullRead.ok, true);
  const fullPayload = JSON.parse(fullRead.output);
  assert.equal(fullPayload.url, spaUrl);
  assert.equal(fullPayload.previousUrl, 'https://mail.google.com/mail/u/0/');
  assert.equal(fullPayload.totalControls, 75);
  assert.equal(fullPayload.controls.length, 75);

  // Query filter finds the 60th control (medical bill row) directly!
  const queryRead = await browserAction(spaContext, {
    tool: 'browser_read',
    tab: spaTabId,
    url: spaUrl,
    query: 'medical',
  });
  assert.equal(queryRead.ok, true);
  const qPayload = JSON.parse(queryRead.output);
  assert.equal(qPayload.controls.length, 1);
  assert.match(qPayload.controls[0].label, /UCSF Medical Center/);
  assert.match(qPayload.text, /December 18, 2026/);
});

test('workspace-mcp exposes full desktop-parity browser tools and codex/gemini workers confirm tool calls cleanly', async () => {
  const defs = workspaceMcp.definitions({ imessage: false, contacts: false, devRunner: true, macosRunner: true });
  const names = new Set(defs.map((d) => d.name));
  for (const expected of ['browser_navigate', 'browser_scroll', 'browser_wait', 'browser_close', 'browser_read']) {
    assert.ok(names.has(expected), `missing tool ${expected}`);
  }
  const readSchema = defs.find((d) => d.name === 'browser_read').inputSchema;
  assert.deepEqual(readSchema.required, ['tab', 'url']);
  assert.ok(readSchema.properties.query && readSchema.properties.view && readSchema.properties.offset);

  // Codex worker returns status: 'action' even when no agentMessage text was emitted after a confirmed MCP tool call.
  const threadId = randomUUID();
  const codexStart = () => {
    const proc = new EventEmitter();
    proc.stdout = new PassThrough();
    const emit = (obj) => proc.stdout.write(JSON.stringify(obj) + '\n');
    let buf = '';
    proc.stdin = new Writable({
      write(chunk, _, done) {
        buf += chunk.toString();
        let idx;
        while ((idx = buf.indexOf('\n')) >= 0) {
          const line = buf.slice(0, idx);
          buf = buf.slice(idx + 1);
          if (!line.trim()) continue;
          const msg = JSON.parse(line);
          if (msg.id === 1) emit({ id: 1, result: {} });
          else if (msg.id === 6) emit({ id: 6, result: { account: { email: 'u@example.com', planType: 'pro' } } });
          else if (msg.id === 4) emit({ id: 4, result: { data: [{ model: 'gpt-5.4', displayName: 'GPT-5.4', isDefault: true }] } });
          else if (msg.id === 2) emit({ id: 2, result: { thread: { id: threadId }, model: 'gpt-5.4' } });
          else if (msg.id === 3) {
            emit({ id: 3, result: { turn: { id: 't1' } } });
            emit({
              method: 'item/completed',
              params: {
                threadId,
                turnId: 't1',
                item: {
                  type: 'mcpToolCall',
                  server: 'kolmogor',
                  tool: 'browser_open',
                  status: 'completed',
                  result: { content: [{ type: 'text', text: '{"status":"pending_dispatch","id":"p1"}' }] },
                },
              },
            });
            emit({ method: 'turn/completed', params: { threadId, turn: { id: 't1', status: 'completed' } } });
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
  let confirmed = false;
  const codexRes = await codexWorker.reply(
    {
      thread: null,
      prompt: 'Open Gmail',
      model: 'gpt-5.4',
      tools: {
        spec: { command: 'node', args: [] },
        confirm: (tool) => {
          confirmed = tool === 'browser_open';
          return confirmed;
        },
      },
    },
    codexStart,
  );
  assert.equal(confirmed, true);
  assert.equal(codexRes.status, 'action');
  assert.equal(codexRes.thread, threadId);

  // Gemini worker handles tool_call_update without repeating u.name (resolving via toolCallId).
  const gSession = randomUUID();
  let geminiConfirmedArgs = null;
  const geminiRes = await geminiWorker.reply(
    {
      model: 'gemini-4-neon-xhigh',
      thread: null,
      prompt: 'Open Calendar',
      tools: {
        names: ['browser_open'],
        spec: { command: process.execPath, args: ['/tmp/s.cjs', '/tmp/d'] },
        confirm: (_name, _content, args) => {
          geminiConfirmedArgs = args;
          return true;
        },
      },
    },
    () => {},
    () => {
      const proc = new EventEmitter();
      proc.stdout = new PassThrough();
      const emit = (frame) => proc.stdout.write(JSON.stringify({ jsonrpc: '2.0', ...frame }) + '\n');
      proc.stdin = new Writable({
        write(chunk, _, done) {
          const rpc = JSON.parse(chunk);
          if (rpc.id === 1) emit({ id: 1, result: { protocolVersion: 1 } });
          else if (rpc.id === 2) emit({ id: 2, result: { sessionId: gSession, models: { availableModels: [{ modelId: 'gemini-4-neon-xhigh' }] } } });
          else if (rpc.id === 3) emit({ id: 3, result: {} });
          else if (rpc.id === 4) {
            emit({
              id: 4,
              result: {
                sessionId: gSession,
                models: { currentModelId: 'gemini-4-neon-xhigh' },
                configOptions: [{ id: 'model', currentValue: 'gemini-4-neon' }],
              },
            });
          } else if (rpc.id === 5) {
            emit({
              method: 'session/update',
              params: {
                sessionId: gSession,
                update: {
                  sessionUpdate: 'tool_call',
                  toolCallId: 'tc-1',
                  name: 'mcp_kolmogor_browser_open',
                  rawInput: { url: 'https://calendar.google.com', toolSummary: 'Open Calendar', extraUndef: undefined },
                },
              },
            });
            emit({
              method: 'session/update',
              params: {
                sessionId: gSession,
                update: {
                  sessionUpdate: 'tool_call_update',
                  toolCallId: 'tc-1',
                  status: 'completed',
                },
              },
            });
            emit({ id: 5, result: { stopReason: 'cancelled' } });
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
    },
  );
  assert.equal(geminiRes.status, 'action');
  assert.deepEqual(geminiConfirmedArgs, { url: 'https://calendar.google.com' });
});
