import { createHash, randomUUID } from 'node:crypto';

import { LiveReply, serveReply } from './reply-stream.mjs';

export const chatID = /^[a-f0-9]{8}-[a-f0-9]{4}-[a-f0-9]{4}-[a-f0-9]{4}-[a-f0-9]{12}$/;
const queueItemID = /^[A-Za-z0-9._:-]{1,128}$/;
const sourceOwnerID = /^[a-f0-9]{64}$/;
const pageSize = 30;
const maxImportBytes = 4 * 1024 * 1024;
const maxImportTurns = 2000;
const maxImportFieldBytes = 262_144;
const maxImportErrorBytes = 1024;
const maxQueuePayloadBytes = 2 * 1024 * 1024;
const maxQueueItemsPerChat = 100;
const maxQueuedChatsPerOwner = 250;
const maxQueueItemBytes = 200_000;
const maxQueueErrorBytes = 1024;
const modelID = /^[A-Za-z0-9][A-Za-z0-9._:/-]{0,119}$/;
const providerOf = model => model?.startsWith('gemini/') ? 'gemini' : 'codex';
const routableModel = model => typeof model === 'string' && modelID.test(model) && (!model.includes('/') || model.startsWith('gemini/'));

// Transfer recent completed exchanges only. Keep the account boundary and the
// original transcript in SQLite even when the receiving CLI starts a new session.
function transferredHistory(db, owner, chat) {
  const rows = db.prepare("SELECT prompt,reply FROM workspace_turns WHERE owner=? AND chat=? AND state='completed' ORDER BY seq DESC LIMIT 65").all(owner,chat);
  const turns = [];
  let size = 100, partial = false;
  for (const row of rows) {
    const bytes = Buffer.byteLength(JSON.stringify(row)) + 1;
    if (turns.length === 64 || size + bytes > 32768) {
      partial = true;
      if (!turns.length) turns.push({prompt:row.prompt.slice(-1900),reply:row.reply.slice(-1900)});
      break;
    }
    size += bytes;
    turns.push(row);
  }
  return JSON.stringify({partial,turns:turns.reverse()});
}

export class ChatError extends Error {
  constructor(status, message) {
    super(message);
    this.status = status;
  }
}

// The account service is a single writer. The CLI's resumable thread is an implementation detail.
export class WorkspaceChats {
  constructor(db, run) {
    this.db = db;
    this.run = run;
    this.live = new Map();
    db.exec(`
      CREATE TABLE IF NOT EXISTS workspace_chats (
        id TEXT PRIMARY KEY, owner TEXT NOT NULL, title TEXT NOT NULL, provider_thread TEXT,
        updated INTEGER NOT NULL, UNIQUE(owner,id)
      );
      CREATE INDEX IF NOT EXISTS chat_activity ON workspace_chats(owner, updated DESC);
      CREATE TABLE IF NOT EXISTS workspace_turns (
        seq INTEGER PRIMARY KEY, owner TEXT NOT NULL, chat TEXT NOT NULL, request TEXT NOT NULL,
        fingerprint TEXT NOT NULL, prompt TEXT NOT NULL, reply TEXT, error TEXT,
        state TEXT NOT NULL CHECK(state IN ('working','completed','failed','interrupted')),
        UNIQUE(owner,request), FOREIGN KEY(owner,chat) REFERENCES workspace_chats(owner,id)
      );
      CREATE INDEX IF NOT EXISTS chat_history ON workspace_turns(owner,chat,seq);
      CREATE UNIQUE INDEX IF NOT EXISTS chat_inflight ON workspace_turns(owner,chat) WHERE state='working';
      CREATE TABLE IF NOT EXISTS workspace_queue_state (
        owner TEXT NOT NULL,
        chat TEXT NOT NULL,
        paused INTEGER NOT NULL DEFAULT 0,
        updated_ms INTEGER NOT NULL DEFAULT 0,
        PRIMARY KEY (owner, chat)
      );
      CREATE TABLE IF NOT EXISTS workspace_queued_prompts (
        id TEXT NOT NULL,
        owner TEXT NOT NULL,
        chat TEXT NOT NULL,
        position INTEGER NOT NULL,
        text TEXT NOT NULL,
        status TEXT NOT NULL DEFAULT 'queued' CHECK(status IN ('queued','failed')),
        error TEXT,
        delivery_uncertain INTEGER NOT NULL DEFAULT 0,
        model TEXT,
        PRIMARY KEY (owner, chat, id)
      );
      CREATE INDEX IF NOT EXISTS chat_queue_order ON workspace_queued_prompts(owner, chat, position);
      INSERT INTO workspace_queue_state(owner, chat, paused, updated_ms)
      SELECT DISTINCT t.owner, t.chat, 1, 0
      FROM workspace_turns t
      JOIN workspace_queued_prompts q ON q.owner=t.owner AND q.chat=t.chat
      WHERE t.state='working'
      ON CONFLICT(owner, chat) DO UPDATE SET paused=1;
      UPDATE workspace_turns SET state='interrupted', error='The chat service restarted before it could confirm the reply. Your message was saved.' WHERE state='working';
    `);
    for (const [table, columns] of [
      ['workspace_chats', [['model', 'TEXT'], ['thread_provider', 'TEXT'], ['source_owner', 'TEXT'], ['source_thread', 'TEXT'], ['source_updated', 'REAL']]],
      ['workspace_turns', [['requested_model', 'TEXT'], ['model', 'TEXT']]],
    ]) {
      const existing = new Set(db.prepare(`PRAGMA table_info(${table})`).all().map((row) => row.name));
      for (const [column, type] of columns)
        if (!existing.has(column)) db.exec(`ALTER TABLE ${table} ADD COLUMN ${column} ${type}`);
    }
    db.exec(`
      CREATE UNIQUE INDEX IF NOT EXISTS chat_import_source
      ON workspace_chats(owner, source_owner, source_thread)
      WHERE source_owner IS NOT NULL AND source_thread IS NOT NULL;
    `);
  }

  nextUpdated(minSeq = 0) {
    const current = this.db.prepare('SELECT coalesce(max(updated), 0) AS n FROM workspace_chats').get().n;
    return Math.max(Number(minSeq), Number(current) + 1);
  }

  importedSources(owner, sourceOwner) {
    if (typeof sourceOwner !== 'string' || !sourceOwnerID.test(sourceOwner))
      throw new ChatError(400, 'Invalid import source.');
    const threads = this.db
      .prepare('SELECT source_thread FROM workspace_chats WHERE owner=? AND source_owner=?')
      .all(owner, sourceOwner)
      .map((row) => row.source_thread);
    return { threads };
  }

  importChat(owner, payload) {
    if (!payload || typeof payload !== 'object' || Array.isArray(payload))
      throw new ChatError(400, 'Invalid imported chat.');
    const sourceOwner = payload.sourceOwner;
    const sourceThread = typeof payload.sourceThread === 'string' ? payload.sourceThread.toLowerCase() : '';
    if (typeof sourceOwner !== 'string' || !sourceOwnerID.test(sourceOwner) || !chatID.test(sourceThread))
      throw new ChatError(400, 'Invalid import source.');
    if (payload.title !== undefined && typeof payload.title !== 'string')
      throw new ChatError(400, 'Invalid chat title.');
    const title = Array.from((payload.title || '').trim().replace(/\s+/gu, ' ')).slice(0, 120).join('') || 'Imported chat';
    const chatModel = routableModel(payload.model) ? payload.model : null;
    const sourceUpdated =
      typeof payload.sourceUpdatedAt === 'number' && Number.isFinite(payload.sourceUpdatedAt) && payload.sourceUpdatedAt >= 0
        ? payload.sourceUpdatedAt
        : null;
    if (!Array.isArray(payload.turns) || payload.turns.length > maxImportTurns)
      throw new ChatError(400, 'Invalid imported turns.');
    const turns = payload.turns.map((entry, index) => {
      if (!entry || typeof entry !== 'object' || Array.isArray(entry))
        throw new ChatError(400, 'Invalid imported turn.');
      if (entry.prompt !== undefined && entry.prompt !== null && typeof entry.prompt !== 'string')
        throw new ChatError(400, 'Invalid imported turn.');
      if (entry.reply !== undefined && entry.reply !== null && typeof entry.reply !== 'string')
        throw new ChatError(400, 'Invalid imported turn.');
      if (entry.error !== undefined && entry.error !== null && typeof entry.error !== 'string')
        throw new ChatError(400, 'Invalid imported turn.');
      const prompt = entry.prompt ?? '';
      const reply = entry.reply ?? null;
      const error = entry.error ?? null;
      if (
        Buffer.byteLength(prompt) > maxImportFieldBytes ||
        (reply !== null && Buffer.byteLength(reply) > maxImportFieldBytes) ||
        (error !== null && Buffer.byteLength(error) > maxImportErrorBytes)
      )
        throw new ChatError(400, 'Imported message too large.');
      const hasReply = typeof reply === 'string' && Boolean(reply.trim());
      if (!prompt.trim() && !hasReply && !error?.trim())
        throw new ChatError(400, 'Invalid imported turn.');
      const model = typeof entry.model === 'string' && modelID.test(entry.model) ? entry.model : null;
      const storedReply = hasReply ? reply : null;
      const storedError = hasReply ? null : error?.trim() || 'No reply was recorded in Codex.';
      const state = hasReply ? 'completed' : 'interrupted';
      const fingerprint = createHash('sha256')
        .update(JSON.stringify(['import', sourceOwner, sourceThread, index, prompt, storedReply, storedError]))
        .digest('hex');
      return { prompt, reply: storedReply, error: storedError, state, model, fingerprint };
    });

    this.db.exec('BEGIN IMMEDIATE');
    try {
      const existing = this.db
        .prepare('SELECT id FROM workspace_chats WHERE owner=? AND source_owner=? AND source_thread=?')
        .get(owner, sourceOwner, sourceThread);
      if (existing) {
        this.db.exec('COMMIT');
        return { id: existing.id, created: false };
      }
      const id = randomUUID();
      this.db
        .prepare(
          'INSERT INTO workspace_chats(id,owner,title,provider_thread,thread_provider,model,source_owner,source_thread,source_updated,updated) VALUES(?,?,?,NULL,NULL,?,?,?,?,0)',
        )
        .run(id, owner, title, chatModel, sourceOwner, sourceThread, sourceUpdated);
      const insertTurn = this.db.prepare(
        'INSERT INTO workspace_turns(owner,chat,request,fingerprint,prompt,reply,error,state,requested_model,model) VALUES(?,?,?,?,?,?,?,?,NULL,?)',
      );
      let lastSeq = 0;
      for (const turn of turns) {
        const { lastInsertRowid } = insertTurn.run(
          owner,
          id,
          randomUUID(),
          turn.fingerprint,
          turn.prompt,
          turn.reply,
          turn.error,
          turn.state,
          turn.model,
        );
        lastSeq = Number(lastInsertRowid);
      }
      this.db
        .prepare('UPDATE workspace_chats SET updated=? WHERE owner=? AND id=?')
        .run(this.nextUpdated(lastSeq), owner, id);
      this.db.exec('COMMIT');
      return { id, created: true };
    } catch (error) {
      this.db.exec('ROLLBACK');
      throw error;
    }
  }

  list(owner, before) {
    // Activity uses the globally increasing turn sequence, so there are no timestamp ties.
    const rows = this.db
      .prepare(
        'SELECT id,title,updated FROM workspace_chats WHERE owner=? AND updated<? ORDER BY updated DESC LIMIT ?',
      )
      .all(owner, before, pageSize + 1);
    const chats = rows.slice(0, pageSize);
    return { chats, next: rows.length > pageSize ? chats.at(-1).updated : null };
  }

  read(owner, id, before) {
    const chat = this.db
      .prepare('SELECT id,title,model FROM workspace_chats WHERE owner=? AND id=?')
      .get(owner, id);
    if (!chat) throw new ChatError(404, 'Chat not found.');
    const rows = this.db
      .prepare(
        'SELECT seq,request,prompt,reply,state,error,requested_model AS requestedModel,model FROM workspace_turns WHERE owner=? AND chat=? AND seq<? ORDER BY seq DESC LIMIT ?',
      )
      .all(owner, id, before, pageSize + 1);
    const turns = rows.slice(0, pageSize).reverse();
    return { ...chat, turns, queue: this.readQueue(owner, id), next: rows.length > pageSize ? turns[0].seq : null };
  }

  readQueue(owner, chat) {
    if (typeof chat !== 'string' || !chatID.test(chat)) throw new ChatError(404, 'Chat not found.');
    const state = this.db
      .prepare('SELECT paused, updated_ms AS updatedAtMs FROM workspace_queue_state WHERE owner=? AND chat=?')
      .get(owner, chat);
    const items = this.db
      .prepare(
        'SELECT id, text, status, error, delivery_uncertain AS deliveryUncertain, model FROM workspace_queued_prompts WHERE owner=? AND chat=? ORDER BY position ASC',
      )
      .all(owner, chat)
      .map((row) => ({
        id: row.id,
        text: row.text,
        status: row.status,
        error: row.error ?? null,
        deliveryUncertain: Boolean(row.deliveryUncertain),
        model: row.model ?? null,
      }));
    return {
      paused: Boolean(state?.paused),
      updatedAtMs: Number(state?.updatedAtMs ?? 0),
      items,
    };
  }

  listQueues(owner) {
    const states = this.db
      .prepare('SELECT chat, paused, updated_ms AS updatedAtMs FROM workspace_queue_state WHERE owner=?')
      .all(owner);
    const rows = this.db
      .prepare(
        'SELECT chat, id, text, status, error, delivery_uncertain AS deliveryUncertain, model FROM workspace_queued_prompts WHERE owner=? ORDER BY chat ASC, position ASC',
      )
      .all(owner);
    const queues = {};
    for (const row of states) {
      queues[row.chat] = {
        paused: Boolean(row.paused),
        updatedAtMs: Number(row.updatedAtMs ?? 0),
        items: [],
      };
    }
    for (const row of rows) {
      if (!queues[row.chat]) {
        queues[row.chat] = { paused: false, updatedAtMs: 0, items: [] };
      }
      queues[row.chat].items.push({
        id: row.id,
        text: row.text,
        status: row.status,
        error: row.error ?? null,
        deliveryUncertain: Boolean(row.deliveryUncertain),
        model: row.model ?? null,
      });
    }
    return { queues };
  }

  pruneEmptyQueueTombstones(owner) {
    const empty = this.db
      .prepare(
        `SELECT s.chat FROM workspace_queue_state s
         WHERE s.owner=? AND NOT EXISTS (
           SELECT 1 FROM workspace_queued_prompts q WHERE q.owner=s.owner AND q.chat=s.chat
         )
         ORDER BY s.updated_ms DESC`,
      )
      .all(owner);
    if (empty.length <= maxQueuedChatsPerOwner) return;
    const del = this.db.prepare('DELETE FROM workspace_queue_state WHERE owner=? AND chat=?');
    for (const row of empty.slice(maxQueuedChatsPerOwner)) del.run(owner, row.chat);
  }

  syncQueue(owner, chat, payload) {
    if (typeof chat !== 'string' || !chatID.test(chat)) throw new ChatError(404, 'Chat not found.');
    if (!payload || typeof payload !== 'object' || Array.isArray(payload))
      throw new ChatError(400, 'Invalid queue payload.');
    if (typeof payload.paused !== 'boolean' || !Array.isArray(payload.items))
      throw new ChatError(400, 'Invalid queue payload.');
    if (payload.items.length > maxQueueItemsPerChat)
      throw new ChatError(400, 'Too many queued prompts for one chat.');
    const updatedAtMs =
      payload.updatedAtMs === undefined
        ? Date.now()
        : typeof payload.updatedAtMs === 'number' &&
            Number.isSafeInteger(payload.updatedAtMs) &&
            payload.updatedAtMs >= 0
          ? payload.updatedAtMs
          : null;
    if (updatedAtMs === null) throw new ChatError(400, 'Invalid queue timestamp.');

    const seen = new Set();
    const items = payload.items.map((raw) => {
      if (!raw || typeof raw !== 'object' || Array.isArray(raw))
        throw new ChatError(400, 'Invalid queued prompt.');
      if (typeof raw.id !== 'string' || !queueItemID.test(raw.id) || seen.has(raw.id))
        throw new ChatError(400, 'Invalid queued prompt identifier.');
      seen.add(raw.id);
      if (typeof raw.text !== 'string') throw new ChatError(400, 'Invalid queued prompt text.');
      const text = raw.text.trim();
      if (!text || Buffer.byteLength(text) > maxQueueItemBytes)
        throw new ChatError(400, 'Queued prompt text is empty or too large.');
      const status = raw.status ?? 'queued';
      if (status !== 'queued' && status !== 'failed')
        throw new ChatError(400, 'Invalid queued prompt status.');
      let error = null;
      if (raw.error !== undefined && raw.error !== null) {
        if (typeof raw.error !== 'string' || Buffer.byteLength(raw.error) > maxQueueErrorBytes)
          throw new ChatError(400, 'Invalid queued prompt error.');
        error = raw.error;
      }
      if (raw.deliveryUncertain !== undefined && raw.deliveryUncertain !== null && typeof raw.deliveryUncertain !== 'boolean')
        throw new ChatError(400, 'Invalid queued prompt delivery state.');
      let model = null;
      if (raw.model !== undefined && raw.model !== null) {
        if (typeof raw.model !== 'string' || !modelID.test(raw.model))
          throw new ChatError(400, 'Invalid queued prompt model.');
        model = raw.model;
      }
      return {
        id: raw.id,
        text,
        status,
        error,
        deliveryUncertain: raw.deliveryUncertain ? 1 : 0,
        model,
      };
    });

    this.db.exec('BEGIN IMMEDIATE');
    try {
      const existing = this.db
        .prepare('SELECT updated_ms AS updatedAtMs FROM workspace_queue_state WHERE owner=? AND chat=?')
        .get(owner, chat);
      if (existing && updatedAtMs < Number(existing.updatedAtMs)) {
        this.db.exec('COMMIT');
        return { ...this.readQueue(owner, chat), applied: false };
      }
      if (items.length > 0) {
        const hasExistingItems = this.db
          .prepare('SELECT 1 FROM workspace_queued_prompts WHERE owner=? AND chat=? LIMIT 1')
          .get(owner, chat);
        if (!hasExistingItems) {
          const activeCount = this.db
            .prepare('SELECT count(DISTINCT chat) AS n FROM workspace_queued_prompts WHERE owner=?')
            .get(owner).n;
          if (activeCount >= maxQueuedChatsPerOwner)
            throw new ChatError(429, 'Too many chats with queued prompts.');
        }
      }
      this.db.prepare('DELETE FROM workspace_queued_prompts WHERE owner=? AND chat=?').run(owner, chat);
      const insert = this.db.prepare(
        'INSERT INTO workspace_queued_prompts(id,owner,chat,position,text,status,error,delivery_uncertain,model) VALUES(?,?,?,?,?,?,?,?,?)',
      );
      for (const [position, item] of items.entries()) {
        insert.run(
          item.id,
          owner,
          chat,
          position,
          item.text,
          item.status,
          item.error,
          item.deliveryUncertain,
          item.model,
        );
      }
      const paused = items.length > 0 && payload.paused ? 1 : 0;
      this.db
        .prepare(
          'INSERT INTO workspace_queue_state(owner,chat,paused,updated_ms) VALUES(?,?,?,?) ON CONFLICT(owner,chat) DO UPDATE SET paused=excluded.paused, updated_ms=excluded.updated_ms',
        )
        .run(owner, chat, paused, updatedAtMs);
      this.pruneEmptyQueueTombstones(owner);
      this.db.exec('COMMIT');
    } catch (err) {
      this.db.exec('ROLLBACK');
      throw err;
    }
    return { ...this.readQueue(owner, chat), applied: true };
  }

  enqueue(owner, chat, payload) {
    if (typeof chat !== 'string' || !chatID.test(chat)) throw new ChatError(404, 'Chat not found.');
    if (!payload || typeof payload !== 'object' || Array.isArray(payload))
      throw new ChatError(400, 'Invalid queued prompt.');
    const id = payload.id === undefined ? randomUUID() : payload.id;
    if (typeof id !== 'string' || !queueItemID.test(id))
      throw new ChatError(400, 'Invalid queued prompt identifier.');
    if (typeof payload.prompt !== 'string' || !payload.prompt.trim() || Buffer.byteLength(payload.prompt) > 8192)
      throw new ChatError(400, 'Enter a message of up to 8 KB.');
    const text = payload.prompt.trim();
    if (payload.model !== undefined && payload.model !== null && (typeof payload.model !== 'string' || !modelID.test(payload.model)))
      throw new ChatError(400, 'Choose a valid model.');
    const model = payload.model ?? null;

    let shouldDrain = false;
    this.db.exec('BEGIN IMMEDIATE');
    try {
      const chatRow = this.db
        .prepare('SELECT id FROM workspace_chats WHERE owner=? AND id=?')
        .get(owner, chat);
      if (!chatRow) throw new ChatError(404, 'Chat not found.');
      const existingItem = this.db
        .prepare('SELECT text FROM workspace_queued_prompts WHERE owner=? AND chat=? AND id=?')
        .get(owner, chat, id);
      if (existingItem) {
        if (existingItem.text !== text)
          throw new ChatError(409, 'This queued prompt identifier already belongs to another message.');
        this.db.exec('COMMIT');
        return this.readQueue(owner, chat);
      }
      const stats = this.db
        .prepare('SELECT count(*) AS n, coalesce(max(position), -1) AS maxPos FROM workspace_queued_prompts WHERE owner=? AND chat=?')
        .get(owner, chat);
      if (stats.n >= maxQueueItemsPerChat)
        throw new ChatError(400, 'Too many queued prompts for one chat.');
      if (stats.n === 0) {
        const activeCount = this.db
          .prepare('SELECT count(DISTINCT chat) AS n FROM workspace_queued_prompts WHERE owner=?')
          .get(owner).n;
        if (activeCount >= maxQueuedChatsPerOwner)
          throw new ChatError(429, 'Too many chats with queued prompts.');
      }
      const stateRow = this.db
        .prepare('SELECT paused, updated_ms AS updatedAtMs FROM workspace_queue_state WHERE owner=? AND chat=?')
        .get(owner, chat);
      const updatedAtMs = Math.max(Date.now(), Number(stateRow?.updatedAtMs ?? 0) + 1);
      const working = Boolean(
        this.db.prepare("SELECT 1 FROM workspace_turns WHERE owner=? AND chat=? AND state='working'").get(owner, chat),
      );
      const paused = stats.n === 0 && !working ? 0 : Number(stateRow?.paused ?? 0);
      this.db
        .prepare(
          "INSERT INTO workspace_queued_prompts(id,owner,chat,position,text,status,error,delivery_uncertain,model) VALUES(?,?,?,?,?,'queued',NULL,0,?)",
        )
        .run(id, owner, chat, Number(stats.maxPos) + 1, text, model);
      this.db
        .prepare(
          'INSERT INTO workspace_queue_state(owner,chat,paused,updated_ms) VALUES(?,?,?,?) ON CONFLICT(owner,chat) DO UPDATE SET paused=excluded.paused, updated_ms=excluded.updated_ms',
        )
        .run(owner, chat, paused, updatedAtMs);
      shouldDrain = !working && !paused;
      this.db.exec('COMMIT');
    } catch (err) {
      this.db.exec('ROLLBACK');
      throw err;
    }
    if (shouldDrain) this.drainNextQueued(owner, chat);
    return this.readQueue(owner, chat);
  }

  deleteQueuedItem(owner, chat, itemID) {
    if (typeof chat !== 'string' || !chatID.test(chat)) throw new ChatError(404, 'Chat not found.');
    if (typeof itemID !== 'string' || !queueItemID.test(itemID))
      throw new ChatError(404, 'Queued prompt not found.');
    this.db.exec('BEGIN IMMEDIATE');
    try {
      this.db.prepare('DELETE FROM workspace_queued_prompts WHERE owner=? AND chat=? AND id=?').run(owner, chat, itemID);
      const remaining = this.db
        .prepare('SELECT count(*) AS n FROM workspace_queued_prompts WHERE owner=? AND chat=?')
        .get(owner, chat).n;
      const stateRow = this.db
        .prepare('SELECT paused, updated_ms AS updatedAtMs FROM workspace_queue_state WHERE owner=? AND chat=?')
        .get(owner, chat);
      const updatedAtMs = Math.max(Date.now(), Number(stateRow?.updatedAtMs ?? 0) + 1);
      const paused = remaining > 0 ? Number(stateRow?.paused ?? 0) : 0;
      this.db
        .prepare(
          'INSERT INTO workspace_queue_state(owner,chat,paused,updated_ms) VALUES(?,?,?,?) ON CONFLICT(owner,chat) DO UPDATE SET paused=excluded.paused, updated_ms=excluded.updated_ms',
        )
        .run(owner, chat, paused, updatedAtMs);
      this.pruneEmptyQueueTombstones(owner);
      this.db.exec('COMMIT');
    } catch (err) {
      this.db.exec('ROLLBACK');
      throw err;
    }
    return this.readQueue(owner, chat);
  }

  resumeQueue(owner, chat) {
    if (typeof chat !== 'string' || !chatID.test(chat)) throw new ChatError(404, 'Chat not found.');
    this.db.exec('BEGIN IMMEDIATE');
    try {
      const chatRow = this.db
        .prepare('SELECT id FROM workspace_chats WHERE owner=? AND id=?')
        .get(owner, chat);
      if (!chatRow) throw new ChatError(404, 'Chat not found.');
      const stateRow = this.db
        .prepare('SELECT updated_ms AS updatedAtMs FROM workspace_queue_state WHERE owner=? AND chat=?')
        .get(owner, chat);
      const updatedAtMs = Math.max(Date.now(), Number(stateRow?.updatedAtMs ?? 0) + 1);
      this.db
        .prepare("UPDATE workspace_queued_prompts SET status='queued', error=NULL, delivery_uncertain=0 WHERE owner=? AND chat=? AND status='failed'")
        .run(owner, chat);
      this.db
        .prepare(
          'INSERT INTO workspace_queue_state(owner,chat,paused,updated_ms) VALUES(?,?,0,?) ON CONFLICT(owner,chat) DO UPDATE SET paused=0, updated_ms=excluded.updated_ms',
        )
        .run(owner, chat, updatedAtMs);
      this.db.exec('COMMIT');
    } catch (err) {
      this.db.exec('ROLLBACK');
      throw err;
    }
    this.drainNextQueued(owner, chat);
    return this.readQueue(owner, chat);
  }

  drainNextQueued(owner, target) {
    let dispatched = null;
    this.db.exec('BEGIN IMMEDIATE');
    try {
      const chat = this.db
        .prepare('SELECT id,provider_thread,thread_provider,model FROM workspace_chats WHERE owner=? AND id=?')
        .get(owner, target);
      if (!chat) {
        this.db.exec('COMMIT');
        return null;
      }
      const stateRow = this.db
        .prepare('SELECT paused, updated_ms AS updatedAtMs FROM workspace_queue_state WHERE owner=? AND chat=?')
        .get(owner, target);
      if (stateRow?.paused) {
        this.db.exec('COMMIT');
        return null;
      }
      if (this.db.prepare("SELECT 1 FROM workspace_turns WHERE owner=? AND chat=? AND state='working'").get(owner, target)) {
        this.db.exec('COMMIT');
        return null;
      }
      if (this.db.prepare("SELECT count(*) AS n FROM workspace_turns WHERE owner=? AND state='working'").get(owner).n >= 2) {
        this.db.exec('COMMIT');
        return null;
      }
      const nextItem = this.db
        .prepare(
          "SELECT id, text, status, model FROM workspace_queued_prompts WHERE owner=? AND chat=? ORDER BY position ASC LIMIT 1",
        )
        .get(owner, target);
      if (!nextItem || nextItem.status !== 'queued') {
        this.db.exec('COMMIT');
        return null;
      }
      const updatedAtMs = Math.max(Date.now(), Number(stateRow?.updatedAtMs ?? 0) + 1);
      if (Buffer.byteLength(nextItem.text) > 8192) {
        this.db
          .prepare("UPDATE workspace_queued_prompts SET status='failed', error='Enter a message of up to 8 KB.', delivery_uncertain=0 WHERE owner=? AND chat=? AND id=?")
          .run(owner, target, nextItem.id);
        this.db
          .prepare(
            'INSERT INTO workspace_queue_state(owner,chat,paused,updated_ms) VALUES(?,?,1,?) ON CONFLICT(owner,chat) DO UPDATE SET paused=1, updated_ms=excluded.updated_ms',
          )
          .run(owner, target, updatedAtMs);
        this.db.exec('COMMIT');
        return null;
      }
      const request = randomUUID();
      const model = nextItem.model ?? chat.model ?? undefined;
      const fingerprint = createHash('sha256')
        .update(JSON.stringify(model === undefined ? [chat.id, nextItem.text] : [chat.id, nextItem.text, model]))
        .digest('hex');
      this.db.prepare('DELETE FROM workspace_queued_prompts WHERE owner=? AND chat=? AND id=?').run(owner, target, nextItem.id);
      this.db
        .prepare(
          'INSERT INTO workspace_queue_state(owner,chat,paused,updated_ms) VALUES(?,?,0,?) ON CONFLICT(owner,chat) DO UPDATE SET paused=0, updated_ms=excluded.updated_ms',
        )
        .run(owner, target, updatedAtMs);
      const { lastInsertRowid } = this.db
        .prepare(
          "INSERT INTO workspace_turns(owner,chat,request,fingerprint,prompt,requested_model,state) VALUES(?,?,?,?,?,?,'working')",
        )
        .run(owner, chat.id, request, fingerprint, nextItem.text, model ?? null);
      this.db
        .prepare('UPDATE workspace_chats SET updated=? WHERE owner=? AND id=?')
        .run(this.nextUpdated(lastInsertRowid), owner, chat.id);
      this.pruneEmptyQueueTombstones(owner);
      this.db.exec('COMMIT');
      dispatched = { chat, request, prompt: nextItem.text, model };
    } catch (err) {
      this.db.exec('ROLLBACK');
      throw err;
    }
    if (dispatched) {
      void this.finish(owner, dispatched.chat, dispatched.request, dispatched.prompt, dispatched.model).catch(() =>
        console.error('Workspace chat result could not be saved'),
      );
    }
    return dispatched ? { id: dispatched.chat.id, request: dispatched.request } : null;
  }

  send(owner, target, request, prompt, model) {
    if (
      typeof request !== 'string' ||
      !chatID.test(request) ||
      typeof prompt !== 'string' ||
      !prompt.trim() ||
      Buffer.byteLength(prompt) > 8192
    )
      throw new ChatError(400, 'Enter a message of up to 8 KB.');
    if (model !== undefined && (typeof model !== 'string' || !modelID.test(model)))
      throw new ChatError(400, 'Choose a valid model.');
    const fingerprint = createHash('sha256')
      .update(JSON.stringify(model === undefined ? [target, prompt] : [target, prompt, model]))
      .digest('hex');
    const old = this.db
      .prepare('SELECT chat,request,fingerprint FROM workspace_turns WHERE owner=? AND request=?')
      .get(owner, request);
    if (old) {
      if (old.fingerprint !== fingerprint)
        throw new ChatError(409, 'This send identifier already belongs to another message.');
      return { id: old.chat, request };
    }
    let chat;
    this.db.exec('BEGIN IMMEDIATE');
    try {
      if (target) {
        chat = this.db
          .prepare('SELECT id,provider_thread,thread_provider,model FROM workspace_chats WHERE owner=? AND id=?')
          .get(owner, target);
        if (!chat) throw new ChatError(404, 'Chat not found.');
        if (
          this.db
            .prepare("SELECT 1 FROM workspace_turns WHERE owner=? AND chat=? AND state='working'")
            .get(owner, target)
        )
          throw new ChatError(409, 'Wait for the current reply before sending another message.');
      }
      if (
        this.db
          .prepare("SELECT count(*) AS n FROM workspace_turns WHERE owner=? AND state='working'")
          .get(owner).n >= 2
      )
        throw new ChatError(429, 'Two replies are already running in this workspace.');
      if (!chat) {
        chat = { id: randomUUID(), provider_thread: null };
        const title = Array.from(prompt.trim().replace(/\s+/gu, ' ')).slice(0, 80).join('');
        this.db
          .prepare('INSERT INTO workspace_chats(id,owner,title,updated) VALUES(?,?,?,0)')
          .run(chat.id, owner, title);
      }
      model ??= chat.model ?? undefined;
      const { lastInsertRowid } = this.db
        .prepare(
          "INSERT INTO workspace_turns(owner,chat,request,fingerprint,prompt,requested_model,state) VALUES(?,?,?,?,?,?,'working')",
        )
        .run(owner, chat.id, request, fingerprint, prompt, model ?? null);
      this.db
        .prepare('UPDATE workspace_chats SET updated=? WHERE owner=? AND id=?')
        .run(this.nextUpdated(lastInsertRowid), owner, chat.id);
      this.db.exec('COMMIT');
    } catch (error) {
      this.db.exec('ROLLBACK');
      throw error;
    }
    void this.finish(owner, chat, request, prompt, model).catch(() =>
      console.error('Workspace chat result could not be saved'),
    );
    return { id: chat.id, request };
  }

  async finish(owner, chat, request, prompt, model) {
    const live = new LiveReply();
    this.live.set(chat.id, live);
    let result;
    const provider = providerOf(model);
    const switching = Boolean(chat.provider_thread && provider !== (chat.thread_provider || 'codex'));
    const previousThread = switching ? null : chat.provider_thread;
    const needsHistory = Boolean(
      switching ||
        (!previousThread &&
          this.db
            .prepare("SELECT 1 FROM workspace_turns WHERE owner=? AND chat=? AND state='completed' LIMIT 1")
            .get(owner, chat.id)),
    );
    try {
      result = await this.run(owner, { thread: previousThread, prompt, ...(model && {model}),
        ...(needsHistory && {context:transferredHistory(this.db,owner,chat.id)}) }, (delta) => live.append(delta));
    } catch {
      result = null;
    }
    const thread =
      typeof result?.thread === 'string' &&
      chatID.test(result.thread) &&
      (!previousThread || result.thread === previousThread)
        ? result.thread
        : null;
    const valid =
      thread &&
      result.status === 'completed' &&
      (!model || result.model === model || (result.rerouted === true && modelID.test(result.model ?? ''))) &&
      typeof result.reply === 'string' &&
      result.reply.trim() &&
      Buffer.byteLength(result.reply) <= 98304;
    const messages = {
      disconnected: 'Connect ' + (provider === 'gemini' ? 'Antigravity' : 'Codex') + ' in this workspace and send again.',
      failed: 'The model could not complete this reply.',
      capacity: 'The workspace is still starting. Try again when it is ready.',
      model_unavailable: 'This model is unavailable. Choose another model and send again.',
    };
    const confirmedFailure = Object.hasOwn(messages, result?.status);
    const state = valid ? 'completed' : confirmedFailure ? 'failed' : 'interrupted';
    const error = valid
      ? null
      : confirmedFailure
        ? messages[result.status]
        : 'The worker did not confirm a reply. Your message was saved and was not sent again.';
    this.db.exec('BEGIN IMMEDIATE');
    try {
      const changed = this.db
        .prepare(
          "UPDATE workspace_turns SET reply=?,state=?,error=?,model=? WHERE owner=? AND request=? AND state='working'",
        )
        .run(valid ? result.reply : null, state, error, valid ? result.model ?? null : null, owner, request).changes;
      if (changed && thread && (valid || !needsHistory))
        this.db
          .prepare('UPDATE workspace_chats SET provider_thread=?,thread_provider=?,model=coalesce(?,model) WHERE owner=? AND id=?')
          .run(thread, provider, valid ? model ?? result.model ?? null : null, owner, chat.id);
      if (changed && state !== 'completed') {
        const hasQueued = this.db
          .prepare('SELECT 1 FROM workspace_queued_prompts WHERE owner=? AND chat=? LIMIT 1')
          .get(owner, chat.id);
        if (hasQueued) {
          const stateRow = this.db
            .prepare('SELECT updated_ms AS updatedAtMs FROM workspace_queue_state WHERE owner=? AND chat=?')
            .get(owner, chat.id);
          const updatedAtMs = Math.max(Date.now(), Number(stateRow?.updatedAtMs ?? 0) + 1);
          this.db
            .prepare(
              'INSERT INTO workspace_queue_state(owner,chat,paused,updated_ms) VALUES(?,?,1,?) ON CONFLICT(owner,chat) DO UPDATE SET paused=1, updated_ms=excluded.updated_ms',
            )
            .run(owner, chat.id, updatedAtMs);
        }
      }
      this.db.exec('COMMIT');
    } catch (err) {
      this.db.exec('ROLLBACK');
      throw err;
    } finally {
      this.live.delete(chat.id);
      live.finish();
    }
    if (state === 'completed') {
      try {
        this.drainNextQueued(owner, chat.id);
      } catch {
        console.error('Queued workspace prompt could not start');
      }
    }
  }

  stream(owner, chat, request) {
    const turn = this.db.prepare('SELECT state FROM workspace_turns WHERE owner=? AND chat=? AND request=?')
      .get(owner, chat, request);
    if (!turn) throw new ChatError(404, 'Chat turn not found.');
    return turn.state === 'working' ? this.live.get(chat) : null;
  }
}

async function readJSON(req, limit, tooLarge, invalid) {
  if (req.headers['content-type']?.split(';')[0] !== 'application/json')
    throw new ChatError(415, 'Send JSON.');
  let bytes = 0;
  const chunks = [];
  for await (const chunk of req) {
    if ((bytes += chunk.length) > limit) throw new ChatError(413, tooLarge);
    chunks.push(chunk);
  }
  try {
    return JSON.parse(Buffer.concat(chunks).toString('utf8'));
  } catch {
    throw new ChatError(400, invalid);
  }
}

export async function chatRoute({ chats, workspace, req, res, url, json, authorized }) {
  if (url.pathname === '/api/chats/queues') {
    if (req.method !== 'GET') throw new ChatError(405, 'Unsupported chat action.');
    return json(200, chats.listQueues(workspace));
  }
  if (url.pathname === '/api/chats/imports') {
    if (req.method !== 'GET') throw new ChatError(405, 'Unsupported chat action.');
    return json(200, chats.importedSources(workspace, url.searchParams.get('sourceOwner')));
  }
  if (url.pathname === '/api/chats/import') {
    if (req.method !== 'POST') throw new ChatError(405, 'Unsupported chat action.');
    const data = await readJSON(req, maxImportBytes, 'Imported chat too large.', 'Invalid imported chat.');
    const result = chats.importChat(workspace, data);
    return json(result.created ? 201 : 200, result);
  }
  const queueResume = /^\/api\/chats\/([a-f0-9-]+)\/queue\/resume$/.exec(url.pathname);
  if (queueResume && chatID.test(queueResume[1])) {
    if (req.method !== 'POST') throw new ChatError(405, 'Unsupported chat action.');
    return json(200, chats.resumeQueue(workspace, queueResume[1]));
  }
  const queueDelete = /^\/api\/chats\/([a-f0-9-]+)\/queue\/items\/([^/]+)\/delete$/.exec(url.pathname);
  if (queueDelete && chatID.test(queueDelete[1])) {
    if (req.method !== 'POST') throw new ChatError(405, 'Unsupported chat action.');
    let itemId;
    try {
      itemId = decodeURIComponent(queueDelete[2]);
    } catch {
      throw new ChatError(400, 'Invalid queued prompt identifier.');
    }
    return json(200, chats.deleteQueuedItem(workspace, queueDelete[1], itemId));
  }
  const queueItems = /^\/api\/chats\/([a-f0-9-]+)\/queue\/items$/.exec(url.pathname);
  if (queueItems && chatID.test(queueItems[1])) {
    if (req.method !== 'POST') throw new ChatError(405, 'Unsupported chat action.');
    const data = await readJSON(req, 65536, 'Message too large.', 'Invalid queued prompt.');
    return json(201, chats.enqueue(workspace, queueItems[1], data));
  }
  const queueMatch = /^\/api\/chats\/([a-f0-9-]+)\/queue$/.exec(url.pathname);
  if (queueMatch && chatID.test(queueMatch[1])) {
    if (req.method === 'GET') return json(200, chats.readQueue(workspace, queueMatch[1]));
    if (req.method !== 'POST') throw new ChatError(405, 'Unsupported chat action.');
    const data = await readJSON(req, maxQueuePayloadBytes, 'Queue payload too large.', 'Invalid queue payload.');
    return json(200, chats.syncQueue(workspace, queueMatch[1], data));
  }
  const stream = /^\/api\/chats\/([a-f0-9-]+)\/turns\/([a-f0-9-]+)\/events$/.exec(url.pathname);
  if (req.method === 'GET' && stream && chatID.test(stream[1]) && chatID.test(stream[2]))
    return serveReply(res, chats.stream(workspace, stream[1], stream[2]), authorized);
  const match = /^\/api\/chats(?:\/([a-f0-9-]+))?$/.exec(url.pathname);
  if (!match || (match[1] && !chatID.test(match[1]))) throw new ChatError(404, 'Chat not found.');
  const id = match[1] || null;
  if (req.method === 'GET') {
    const before = Number(url.searchParams.get('before') ?? Number.MAX_SAFE_INTEGER);
    if (!Number.isSafeInteger(before) || before < 1) throw new ChatError(400, 'Invalid page.');
    return json(200, id ? chats.read(workspace, id, before) : chats.list(workspace, before));
  }
  if (req.method !== 'POST') throw new ChatError(405, 'Unsupported chat action.');
  const data = await readJSON(req, 65536, 'Message too large.', 'Invalid message.');
  return json(202, chats.send(workspace, id, data?.request, data?.prompt, data?.model));
}
