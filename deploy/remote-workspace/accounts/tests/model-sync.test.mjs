import assert from 'node:assert/strict';
import http from 'node:http';
import { mkdtemp, rm } from 'node:fs/promises';
import os from 'node:os';
import path from 'node:path';
import test from 'node:test';
import { DatabaseSync } from 'node:sqlite';
import { WorkspaceChats } from '../chats.mjs';
import { WorkspaceAgents, agentRoute } from '../agents.mjs';
import { inferModelProvider, resolveCatalogModelId, shouldTreatAsEmptyDraft } from '../web/model-sync.js';

const SAMPLE_CATALOG = [
  { id: 'gpt-6.2-astra', name: 'GPT-6.2 Astra', provider: 'codex', isDefault: true },
  { id: 'gpt-6.2-sol', name: 'GPT-6.2 Sol', provider: 'codex' },
  { id: 'gemini/gemini-4-neon-high', name: 'Gemini 4 Neon (High)', provider: 'gemini' },
  { id: 'gemini/gemini-4-neon-xhigh', name: 'Gemini 4 Neon (XHigh)', provider: 'gemini' },
  { id: 'gemini/gemini-4-neon-medium', name: 'Gemini 4 Neon (Medium)', provider: 'gemini' },
  { id: 'gemini/gemini-4-neon-low', name: 'Gemini 4 Neon (Low)', provider: 'gemini' },
  { id: 'gemini/gemini-4-hydrogen-xhigh', name: 'Gemini 4 Hydrogen (XHigh)', provider: 'gemini' },
  { id: 'claude/claude-sonnet-4-6', name: 'Claude Sonnet 4.6', provider: 'claude' },
  { id: 'claude/claude-opus-5-5', name: 'Claude Opus 5.5', provider: 'claude' },
];

test('resolveCatalogModelId maps Desktop CLI model IDs and remote IDs to live catalog entries', () => {
  // Exact matches
  assert.equal(resolveCatalogModelId('gemini/gemini-4-neon-xhigh', SAMPLE_CATALOG), 'gemini/gemini-4-neon-xhigh');
  assert.equal(resolveCatalogModelId('gpt-6.2-astra', SAMPLE_CATALOG), 'gpt-6.2-astra');
  assert.equal(resolveCatalogModelId('claude/claude-sonnet-4-6', SAMPLE_CATALOG), 'claude/claude-sonnet-4-6');

  // Desktop Antigravity CLI IDs (with and without explicit effort)
  assert.equal(resolveCatalogModelId('cli/antigravity/model/gemini-4-neon', SAMPLE_CATALOG), 'gemini/gemini-4-neon-xhigh');
  assert.equal(resolveCatalogModelId('cli/antigravity/model/gemini-4-neon-medium', SAMPLE_CATALOG), 'gemini/gemini-4-neon-medium');
  assert.equal(resolveCatalogModelId('cli/antigravity/model/gemini-4-neon:low', SAMPLE_CATALOG), 'gemini/gemini-4-neon-low');
  assert.equal(resolveCatalogModelId('cli/antigravity/model/gemini-4-hydrogen', SAMPLE_CATALOG), 'gemini/gemini-4-hydrogen-xhigh');

  // Desktop Codex & Claude CLI IDs
  assert.equal(resolveCatalogModelId('cli/codex/model/gpt-6.2-astra', SAMPLE_CATALOG), 'gpt-6.2-astra');
  assert.equal(resolveCatalogModelId('cli/claude/model/sonnet', SAMPLE_CATALOG), 'claude/claude-sonnet-4-6');
  assert.equal(resolveCatalogModelId('cli/claude/model/claude-opus-5-5', SAMPLE_CATALOG), 'claude/claude-opus-5-5');

  // Bare / effort-less remote IDs
  assert.equal(resolveCatalogModelId('gemini/gemini-4-neon', SAMPLE_CATALOG), 'gemini/gemini-4-neon-xhigh');
  assert.equal(resolveCatalogModelId('gemini-4-neon-high', SAMPLE_CATALOG), 'gemini/gemini-4-neon-high');

  // Truly unavailable model returns null
  assert.equal(resolveCatalogModelId('cli/antigravity/model/nonexistent-99', SAMPLE_CATALOG), null);
  assert.equal(resolveCatalogModelId('browser/chatgpt', SAMPLE_CATALOG), null);
});

test('inferModelProvider and shouldTreatAsEmptyDraft prevent existing chats from loading as Codex-only drafts', () => {
  assert.equal(inferModelProvider('gemini/gemini-4-neon-xhigh'), 'gemini');
  assert.equal(inferModelProvider('cli/antigravity/model/gemini-4-neon'), 'gemini');
  assert.equal(inferModelProvider('gemini-4-neon'), 'gemini');
  assert.equal(inferModelProvider('claude/claude-sonnet-4-6'), 'claude');
  assert.equal(inferModelProvider('cli/claude/model/sonnet'), 'claude');
  assert.equal(inferModelProvider('claude-opus-5-5'), 'claude');
  assert.equal(inferModelProvider('gpt-6.2-astra'), 'codex');
  assert.equal(inferModelProvider('cli/codex/model/gpt-6.2-astra'), 'codex');
  assert.equal(inferModelProvider('browser/chatgpt'), null);
  assert.equal(inferModelProvider(''), null);

  // Opening an existing agent from the list before refresh() completes (rowsSize=0, historyReady=false)
  assert.equal(
    shouldTreatAsEmptyDraft({
      agentId: 'agent-1',
      chatId: 'chat-1',
      viewingArchived: false,
      historyReady: false,
      rowsSize: 0,
      agentTurnCount: 12,
    }),
    false,
  );
  // Opening an existing chat when turnCount is unknown but chatId is already known
  assert.equal(
    shouldTreatAsEmptyDraft({
      agentId: 'agent-1',
      chatId: 'chat-1',
      viewingArchived: false,
      historyReady: false,
      rowsSize: 0,
      agentTurnCount: undefined,
    }),
    false,
  );
  // Cold boot from localStorage before activeChatId resolves -> draft until historyReady settles
  assert.equal(
    shouldTreatAsEmptyDraft({
      agentId: 'agent-1',
      chatId: null,
      viewingArchived: false,
      historyReady: false,
      rowsSize: 0,
      agentTurnCount: undefined,
    }),
    true,
  );
  // Genuinely empty newly-created / start-fresh agent
  assert.equal(
    shouldTreatAsEmptyDraft({
      agentId: 'agent-1',
      chatId: 'chat-new',
      viewingArchived: false,
      historyReady: false,
      rowsSize: 0,
      agentTurnCount: 0,
    }),
    true,
  );
  // Once historyReady is true, rowsSize is authoritative
  assert.equal(
    shouldTreatAsEmptyDraft({
      agentId: 'agent-1',
      chatId: 'chat-1',
      viewingArchived: false,
      historyReady: true,
      rowsSize: 1,
      agentTurnCount: 0,
    }),
    false,
  );
  assert.equal(
    shouldTreatAsEmptyDraft({
      agentId: 'agent-1',
      chatId: 'chat-new',
      viewingArchived: false,
      historyReady: true,
      rowsSize: 0,
      agentTurnCount: 12,
    }),
    true,
  );
  // Archived conversations are never drafts
  assert.equal(
    shouldTreatAsEmptyDraft({
      agentId: 'agent-1',
      chatId: 'chat-old',
      viewingArchived: true,
      historyReady: true,
      rowsSize: 0,
      agentTurnCount: 0,
    }),
    false,
  );
});

test('PATCH and PUT /api/agents/:id update both agent and activeChat model and broadcast agent_upserted', async () => {
  const dir = await mkdtemp(path.join(os.tmpdir(), 'kolmogor-model-sync-'));
  const db = new DatabaseSync(path.join(dir, 'test.sqlite'));
  const owner = 'u-model-sync';
  const agentId = '1edb1d5c-2330-4cc6-b1b0-ac733de449dd';
  const chatId = '2e7e5de5-5678-4e9d-82da-27c8e3da890f';
  const aliasId = '0861a2a8-4a58-46c2-bdbf-5e9e979c1fcb';

  const chats = new WorkspaceChats(db, async () => ({}), async () => ({}));
  const agents = new WorkspaceAgents(db, chats);

  const published = [];
  agents.hub.addSubscriber(owner, {
    send(env) { published.push(env); },
    close() {},
  });

  const server = http.createServer(async (req, res) => {
    try {
      const url = new URL(req.url, 'http://localhost');
      const handled = await agentRoute({
        agents,
        workspace: owner,
        req,
        res,
        url,
        primaryGoogleEmail: 'user@example.com',
        authorized: () => true,
        token: 'test-token',
        json(code, body) {
          res.writeHead(code, { 'content-type': 'application/json' });
          res.end(JSON.stringify(body));
          return true;
        },
      });
      if (!handled) {
        res.writeHead(404);
        res.end();
      }
    } catch (err) {
      res.writeHead(err.status || 500, { 'content-type': 'application/json' });
      res.end(JSON.stringify({ error: err.message }));
    }
  });
  await new Promise((resolve) => server.listen(0, '127.0.0.1', resolve));
  const base = `http://127.0.0.1:${server.address().port}`;

  try {
    // 1. Desktop creates/upserts agent with initial Antigravity model
    const put1 = await fetch(`${base}/api/agents/${agentId}`, {
      method: 'PUT',
      headers: { 'content-type': 'application/json', 'x-kolmogor-client-id': 'mac-client-1' },
      body: JSON.stringify({
        name: 'kolmogor',
        activeChatId: chatId,
        activeChatAlias: aliasId,
        model: 'gemini/gemini-4-neon-xhigh',
        updatedAt: 1000,
      }),
    });
    assert.equal(put1.status, 200);
    const put1Body = await put1.json();
    assert.equal(put1Body.agent.model, 'gemini/gemini-4-neon-xhigh');
    assert.equal(put1Body.agent.activeChat.model, 'gemini/gemini-4-neon-xhigh');

    // 2. Mobile changes model via PATCH -> updates BOTH agent.model and activeChat.model and broadcasts
    const patch = await fetch(`${base}/api/agents/${agentId}`, {
      method: 'PATCH',
      headers: { 'content-type': 'application/json', 'x-kolmogor-client-id': 'mobile-client-1' },
      body: JSON.stringify({
        model: 'gpt-6.2-astra',
        chatId,
      }),
    });
    assert.equal(patch.status, 200);
    const patchBody = await patch.json();
    assert.equal(patchBody.agent.model, 'gpt-6.2-astra');
    assert.equal(patchBody.agent.activeChat.model, 'gpt-6.2-astra');

    const mobileEvent = published.at(-1);
    assert.equal(mobileEvent.kind, 'agent_upserted');
    assert.equal(mobileEvent.originClientId, 'mobile-client-1');
    assert.equal(mobileEvent.payload.agent.activeChat.model, 'gpt-6.2-astra');

    // 3. Stale offline Mac upsert (older updatedAt) must NOT overwrite Mobile's newer model
    const stalePut = await fetch(`${base}/api/agents/${agentId}`, {
      method: 'PUT',
      headers: { 'content-type': 'application/json', 'x-kolmogor-client-id': 'mac-client-1' },
      body: JSON.stringify({
        name: 'kolmogor',
        activeChatId: chatId,
        activeChatAlias: aliasId,
        model: 'gemini/gemini-4-neon-low',
        updatedAt: 1000,
      }),
    });
    assert.equal(stalePut.status, 200);
    const staleBody = await stalePut.json();
    assert.equal(staleBody.agent.activeChat.model, 'gpt-6.2-astra');

    // 4. Fresh explicit Desktop model change (newer updatedAt) DOES update activeChat.model and broadcasts
    const freshPut = await fetch(`${base}/api/agents/${agentId}`, {
      method: 'PUT',
      headers: { 'content-type': 'application/json', 'x-kolmogor-client-id': 'mac-client-1' },
      body: JSON.stringify({
        name: 'kolmogor',
        activeChatId: chatId,
        activeChatAlias: aliasId,
        model: 'gemini/gemini-4-neon-medium',
        updatedAt: Date.now() + 5000,
      }),
    });
    assert.equal(freshPut.status, 200);
    const freshBody = await freshPut.json();
    assert.equal(freshBody.agent.model, 'gemini/gemini-4-neon-medium');
    assert.equal(freshBody.agent.activeChat.model, 'gemini/gemini-4-neon-medium');

    const desktopEvent = published.at(-1);
    assert.equal(desktopEvent.kind, 'agent_upserted');
    assert.equal(desktopEvent.originClientId, 'mac-client-1');
    assert.equal(desktopEvent.payload.agent.activeChat.model, 'gemini/gemini-4-neon-medium');
  } finally {
    server.close();
    db.close();
    await rm(dir, { recursive: true, force: true });
  }
});
