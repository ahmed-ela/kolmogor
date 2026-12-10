import { createHash, randomUUID } from 'node:crypto';

import { LiveReply, serveReply } from './reply-stream.mjs';
import { WorkspaceActions } from './workspace-actions.mjs';
import { isContactsTool } from './apple-contacts.mjs';
import { MessagesBridge } from './imessage.mjs';
import { MacOSRunnerBridge } from './macos-runner.mjs';
import { ConnectionProfiles, primaryProfile, modelProvider as providerOf } from './profiles.mjs';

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
const maxImageBinaryBytes = 1024 * 1024;
const maxImageUploadBodyBytes = 2 * 1024 * 1024;
const maxImagesPerTurn = 4;
const maxUnattachedImagesPerOwner = 64;
const unattachedImageTtlMs = 24 * 60 * 60 * 1000;
const allowedImageMimes = new Map([
  ['image/jpeg', 'jpg'],
  ['image/png', 'png'],
  ['image/webp', 'webp'],
  ['image/gif', 'gif'],
]);
const strictBase64Pattern = /^[A-Za-z0-9+/]+={0,2}$/;
const modelID = /^[A-Za-z0-9][A-Za-z0-9._:/-]{0,119}$/;
const routableModel = model => typeof model === 'string' && modelID.test(model) && (!model.includes('/') || model.startsWith('gemini/') || model.startsWith('claude/'));

export function matchesImageMagicBytes(mimeType, buf) {
  if (!Buffer.isBuffer(buf)) return false;
  switch (mimeType) {
    case 'image/jpeg':
      return buf.length >= 3 && buf[0] === 0xff && buf[1] === 0xd8 && buf[2] === 0xff;
    case 'image/png':
      return buf.length >= 8 && buf[0] === 0x89 && buf[1] === 0x50 && buf[2] === 0x4e && buf[3] === 0x47 &&
        buf[4] === 0x0d && buf[5] === 0x0a && buf[6] === 0x1a && buf[7] === 0x0a;
    case 'image/gif':
      return buf.length >= 6 && (buf.subarray(0, 6).toString('ascii') === 'GIF87a' || buf.subarray(0, 6).toString('ascii') === 'GIF89a');
    case 'image/webp':
      return buf.length >= 12 && buf.subarray(0, 4).toString('ascii') === 'RIFF' && buf.subarray(8, 12).toString('ascii') === 'WEBP';
    default:
      return false;
  }
}

function sanitizeImageFilename(raw, mimeType) {
  const ext = allowedImageMimes.get(mimeType) || 'jpg';
  const base = typeof raw === 'string'
    ? raw.replace(/^.*[/\\]/, '').replace(/[^A-Za-z0-9._ -]/g, '_').trim().slice(0, 80)
    : '';
  if (!base || base === '.' || base === '..') return `photo.${ext}`;
  return base;
}

function normalizeImageIds(raw) {
  if (raw === undefined || raw === null) return [];
  if (!Array.isArray(raw) || raw.length > maxImagesPerTurn)
    throw new ChatError(400, `Attach up to ${maxImagesPerTurn} images per message.`);
  const seen = new Set();
  const out = [];
  for (const item of raw) {
    if (typeof item !== 'string' || !chatID.test(item) || seen.has(item))
      throw new ChatError(400, 'Invalid image attachment identifier.');
    seen.add(item);
    out.push(item);
  }
  return out;
}

// Transfer completed exchanges and explicitly marked paused fragments. Keep the account boundary and the
// original transcript in SQLite even when the receiving CLI starts a new session.
function transferredHistory(db, owner, chat) {
  const rows = db.prepare("SELECT request,prompt,reply,pause_requested FROM workspace_turns WHERE owner=? AND chat=? AND (state='completed' OR pause_requested=1) AND state<>'working' ORDER BY seq DESC LIMIT 65").all(owner,chat);
  const turns = [];
  let size = 100, partial = false;
  const imgStmt = db.prepare('SELECT filename FROM workspace_images WHERE owner=? AND request=? ORDER BY position ASC');
  for (const {request,prompt,reply,pause_requested} of rows) {
    const imgs = imgStmt.all(owner, request);
    const imgNote = imgs.length ? `[Attached ${imgs.length === 1 ? 'image' : 'images'}: ${imgs.map(i => i.filename).join(', ')}]` : '';
    const effectivePrompt = prompt && imgNote ? `${prompt}\n${imgNote}` : (prompt || imgNote);
    const row = {prompt:effectivePrompt,reply:reply ?? '',...(pause_requested && {paused:true})};
    const bytes = Buffer.byteLength(JSON.stringify(row)) + 1;
    if (turns.length === 64 || size + bytes > 131072) {
      partial = true;
      if (!turns.length) turns.push({...row,prompt:row.prompt.slice(-1900),reply:row.reply.slice(-1900)});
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
  constructor(db, run, dispatch, hooks = {}) {
    this.db = db;
    this.run = run;
    this.live = new Map();
    this.hooks = hooks;
    this.agentsReady = false;
    this.turnMeta = new Map();
    this.modelChangedAt = new Map();
    this.profiles = new ConnectionProfiles(db);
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

    `);
    if (!db.prepare('PRAGMA table_info(workspace_turns)').all().some(c=>c.name==='pause_requested'))
      db.exec('ALTER TABLE workspace_turns ADD COLUMN pause_requested INTEGER NOT NULL DEFAULT 0');
    if (!db.prepare('PRAGMA table_info(workspace_chats)').all().some(c => c.name === 'queue_held'))
      db.exec('ALTER TABLE workspace_chats ADD COLUMN queue_held INTEGER NOT NULL DEFAULT 0');
    db.exec(`CREATE TABLE IF NOT EXISTS workspace_prompt_queue (
      position INTEGER PRIMARY KEY, owner TEXT NOT NULL, chat TEXT NOT NULL, request TEXT NOT NULL,
      fingerprint TEXT NOT NULL, prompt TEXT NOT NULL, model TEXT, expected_email TEXT,
      UNIQUE(owner,request), FOREIGN KEY(owner,chat) REFERENCES workspace_chats(owner,id)
    );
    CREATE INDEX IF NOT EXISTS prompt_queue_order ON workspace_prompt_queue(owner,chat,position);`);
    this.messages = new MessagesBridge(db);
    this.macosRunner = new MacOSRunnerBridge(db);
    this.actions = new WorkspaceActions(db, (workspace, action, signal) => {
      if (isContactsTool(action.tool)) return this.messages.contacts(workspace, action);
      if (action.tool === 'imessage_send') return this.messages.send(workspace, action);
      if (action.tool === 'imessage_status') return this.messages.status(workspace);
      if (action.tool === 'macos_terminal') return this.macosRunner.run(workspace, action.command, signal);
      if (action.tool === 'macos_status') return this.macosRunner.status(workspace);
      return dispatch(workspace, action, signal);
    });
    for (const [table, columns] of [
      ['workspace_prompt_queue', [['browser_profile', 'TEXT'], ['primary_google_email', 'TEXT'], ['effective_profile', 'TEXT'], ['image_ids_json', 'TEXT']]],
      ['workspace_chats', [['codex_profile', 'TEXT'], ['browser_mode', 'TEXT'], ['model', 'TEXT'], ['thread_provider', 'TEXT'], ['thread_profile', 'TEXT'], ['profile', 'TEXT'], ['browser_profile', 'TEXT'], ['source_owner', 'TEXT'], ['source_thread', 'TEXT'], ['source_updated', 'REAL'], ['native_tool_thread', 'INTEGER NOT NULL DEFAULT 0']]],
      ['workspace_turns', [['effective_profile', 'TEXT'], ['requested_model', 'TEXT'], ['model', 'TEXT'], ['provider_email', 'TEXT'], ['browser_profile', 'TEXT'], ['source', "TEXT NOT NULL DEFAULT 'server'"], ['updated_at', 'INTEGER NOT NULL DEFAULT 0'], ['started_at', 'INTEGER'], ['worked_for_seconds', 'REAL'], ['activity_json', 'TEXT']]],
    ]) {
      const existing = new Set(db.prepare(`PRAGMA table_info(${table})`).all().map((row) => row.name));
      for (const [column, type] of columns)
        if (!existing.has(column)) db.exec(`ALTER TABLE ${table} ADD COLUMN ${column} ${type}`);
    }
    db.exec(`
      CREATE UNIQUE INDEX IF NOT EXISTS chat_import_source
      ON workspace_chats(owner, source_owner, source_thread)
      WHERE source_owner IS NOT NULL AND source_thread IS NOT NULL;
      CREATE TABLE IF NOT EXISTS workspace_images (
        id TEXT PRIMARY KEY,
        owner TEXT NOT NULL,
        chat TEXT,
        request TEXT,
        position INTEGER NOT NULL DEFAULT 0,
        mime_type TEXT NOT NULL,
        filename TEXT NOT NULL,
        width INTEGER,
        height INTEGER,
        byte_size INTEGER NOT NULL,
        data BLOB NOT NULL,
        created_at INTEGER NOT NULL
      );
      CREATE INDEX IF NOT EXISTS images_by_turn ON workspace_images(owner, chat, request, position);
      CREATE INDEX IF NOT EXISTS images_unattached ON workspace_images(owner, created_at) WHERE request IS NULL;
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
        image_ids_json TEXT,
        PRIMARY KEY (owner, chat, id)
      );
      CREATE INDEX IF NOT EXISTS chat_queue_order ON workspace_queued_prompts(owner, chat, position);
    `);
    const queuedColumns = new Set(db.prepare('PRAGMA table_info(workspace_queued_prompts)').all().map(c => c.name));
    for (const column of ['image_ids_json', 'codex_profile', 'browser_mode']) {
      if (!queuedColumns.has(column))
        db.exec(`ALTER TABLE workspace_queued_prompts ADD COLUMN ${column} TEXT`);
    }
    db.exec(`BEGIN IMMEDIATE;
      UPDATE workspace_chats SET queue_held=1 WHERE id IN (
        SELECT q.chat FROM workspace_prompt_queue q JOIN workspace_turns t
        ON t.owner=q.owner AND t.chat=q.chat WHERE t.state='working' AND COALESCE(t.source,'server')!='mac');
      UPDATE workspace_chats SET provider_thread=NULL,thread_provider=NULL,thread_profile=NULL,
        model=coalesce((SELECT requested_model FROM workspace_turns WHERE chat=workspace_chats.id AND state='working' AND COALESCE(source,'server')!='mac'),model)
      WHERE id IN (SELECT chat FROM workspace_turns WHERE state='working' AND pause_requested=1 AND COALESCE(source,'server')!='mac');
      UPDATE workspace_turns SET state='interrupted',error='The chat service restarted before it could confirm the reply. Your message was saved.' WHERE state='working' AND COALESCE(source,'server')!='mac';
      COMMIT;`);
    for (const {owner} of db.prepare('SELECT DISTINCT owner FROM workspace_prompt_queue').all())
      this.drain(owner);
  }

  setHooks(hooks) {
    this.hooks = hooks || {};
    this.agentsReady = true;
    for (const { owner } of this.db.prepare('SELECT DISTINCT owner FROM workspace_prompt_queue').all()) {
      this.drain(owner);
    }
  }

  list(owner, before) {
    // Admission advances activity even when a new chat must wait for a worker.
    const sql = this.agentsReady
      ? 'SELECT c.id,c.title,c.updated FROM workspace_chats c LEFT JOIN workspace_agents a ON a.owner=c.owner AND a.id=c.agent_id WHERE c.owner=? AND COALESCE(a.deleted,0)=0 AND c.updated<? ORDER BY c.updated DESC LIMIT ?'
      : 'SELECT id,title,updated FROM workspace_chats WHERE owner=? AND updated<? ORDER BY updated DESC LIMIT ?';
    const rows = this.db
      .prepare(sql)
      .all(owner, before, pageSize + 1);
    const chats = rows.slice(0, pageSize);
    return { chats, next: rows.length > pageSize ? chats.at(-1).updated : null };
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

  uploadImage(owner, payload) {
    if (!payload || typeof payload !== 'object' || Array.isArray(payload))
      throw new ChatError(400, 'Invalid image upload.');
    const mimeType = typeof payload.mimeType === 'string' ? payload.mimeType.trim().toLowerCase() : '';
    if (!allowedImageMimes.has(mimeType))
      throw new ChatError(400, 'Unsupported image type. Use JPEG, PNG, WebP, or GIF.');
    let rawB64 = typeof payload.dataBase64 === 'string' ? payload.dataBase64.trim() : '';
    const prefix = `data:${mimeType};base64,`;
    if (rawB64.startsWith(prefix)) rawB64 = rawB64.slice(prefix.length);
    if (!rawB64 || rawB64.length > Math.ceil((maxImageBinaryBytes * 4) / 3) + 4 || rawB64.length % 4 !== 0 || !strictBase64Pattern.test(rawB64))
      throw new ChatError(400, 'Invalid or oversized image data.');
    const data = Buffer.from(rawB64, 'base64');
    if (data.length === 0 || data.length > maxImageBinaryBytes)
      throw new ChatError(413, 'Image exceeds the 1 MB limit after compression.');
    if (!matchesImageMagicBytes(mimeType, data))
      throw new ChatError(400, 'Image contents do not match its declared format.');
    const width = payload.width === undefined || payload.width === null ? null
      : Number.isSafeInteger(payload.width) && payload.width >= 1 && payload.width <= 16384 ? payload.width : -1;
    const height = payload.height === undefined || payload.height === null ? null
      : Number.isSafeInteger(payload.height) && payload.height >= 1 && payload.height <= 16384 ? payload.height : -1;
    if (width === -1 || height === -1) throw new ChatError(400, 'Invalid image dimensions.');
    const filename = sanitizeImageFilename(payload.filename, mimeType);
    const id = randomUUID();
    const now = Date.now();
    this.db.exec('BEGIN IMMEDIATE');
    try {
      this.db.prepare('DELETE FROM workspace_images WHERE owner=? AND request IS NULL AND created_at<?')
        .run(owner, now - unattachedImageTtlMs);
      const staged = this.db.prepare('SELECT count(*) AS n FROM workspace_images WHERE owner=? AND request IS NULL').get(owner).n;
      if (staged >= maxUnattachedImagesPerOwner)
        throw new ChatError(429, 'Too many unattached images pending. Send or clear existing attachments first.');
      this.db.prepare(
        `INSERT INTO workspace_images(id, owner, chat, request, position, mime_type, filename, width, height, byte_size, data, created_at)
         VALUES(?, ?, NULL, NULL, 0, ?, ?, ?, ?, ?, ?, ?)`,
      ).run(id, owner, mimeType, filename, width, height, data.length, data, now);
      this.db.exec('COMMIT');
    } catch (err) {
      this.db.exec('ROLLBACK');
      throw err;
    }
    return { id, mimeType, filename, width, height, byteSize: data.length, url: '/api/chats/images/' + id };
  }

  readImage(owner, imageId) {
    if (typeof imageId !== 'string' || !chatID.test(imageId)) throw new ChatError(404, 'Image not found.');
    const row = this.db
      .prepare('SELECT id, mime_type AS mimeType, filename, width, height, byte_size AS byteSize, data FROM workspace_images WHERE owner=? AND id=?')
      .get(owner, imageId);
    if (!row) throw new ChatError(404, 'Image not found.');
    return { ...row, data: Buffer.from(row.data) };
  }

  imagesForTurn(owner, request) {
    if (typeof request !== 'string' || !chatID.test(request)) return [];
    return this.db
      .prepare('SELECT id, mime_type AS mimeType, filename, width, height, byte_size AS byteSize FROM workspace_images WHERE owner=? AND request=? ORDER BY position ASC')
      .all(owner, request)
      .map((row) => ({ ...row, url: '/api/chats/images/' + row.id }));
  }

  attachUploadedImages(owner, chatId, request, rawIds) {
    if (!Array.isArray(rawIds) || !rawIds.length) return [];
    const seen = new Set();
    const ids = [];
    for (const raw of rawIds) {
      if (typeof raw !== 'string') continue;
      const clean = raw.trim().toLowerCase();
      if (!chatID.test(clean) || seen.has(clean)) continue;
      seen.add(clean);
      ids.push(clean);
      if (ids.length >= maxImagesPerTurn) break;
    }
    if (!ids.length) return [];
    const bind = this.db.prepare(
      'UPDATE workspace_images SET chat=?, request=?, position=? WHERE owner=? AND id=? AND (request IS NULL OR request=?)',
    );
    let pos = 0;
    for (const id of ids) {
      const res = bind.run(chatId, request, pos, owner, id, request);
      if (Number(res.changes || 0) > 0) pos += 1;
    }
    return this.imagesForTurn(owner, request);
  }

  imagesByIds(owner, ids) {
    if (!Array.isArray(ids) || !ids.length) return [];
    const valid = ids.filter((id) => typeof id === 'string' && chatID.test(id));
    if (!valid.length) return [];
    const placeholders = valid.map(() => '?').join(',');
    const rows = this.db
      .prepare(`SELECT id, mime_type AS mimeType, filename, width, height, byte_size AS byteSize FROM workspace_images WHERE owner=? AND id IN (${placeholders})`)
      .all(owner, ...valid);
    const byId = new Map(rows.map((row) => [row.id, { ...row, url: '/api/chats/images/' + row.id }]));
    return valid.map((id) => byId.get(id)).filter(Boolean);
  }

  imagesByRequests(owner, requests) {
    const map = new Map();
    if (!Array.isArray(requests) || !requests.length) return map;
    const valid = [...new Set(requests.filter((req) => typeof req === 'string' && chatID.test(req)))];
    if (!valid.length) return map;
    const placeholders = valid.map(() => '?').join(',');
    const rows = this.db
      .prepare(`SELECT request, id, mime_type AS mimeType, filename, width, height, byte_size AS byteSize FROM workspace_images WHERE owner=? AND request IN (${placeholders}) ORDER BY position ASC`)
      .all(owner, ...valid);
    for (const row of rows) {
      let list = map.get(row.request);
      if (!list) {
        list = [];
        map.set(row.request, list);
      }
      list.push({
        id: row.id,
        mimeType: row.mimeType,
        filename: row.filename,
        width: row.width,
        height: row.height,
        byteSize: row.byteSize,
        url: '/api/chats/images/' + row.id,
      });
    }
    return map;
  }

  imagesPayloadForTurn(owner, request) {
    if (typeof request !== 'string' || !chatID.test(request)) return [];
    return this.db
      .prepare('SELECT id, mime_type AS mimeType, filename, data FROM workspace_images WHERE owner=? AND request=? ORDER BY position ASC')
      .all(owner, request)
      .map((row) => ({
        id: row.id,
        mimeType: row.mimeType,
        filename: row.filename,
        data: Buffer.from(row.data).toString('base64'),
      }));
  }

  readQueue(owner, chat) {
    if (typeof chat !== 'string' || !chatID.test(chat)) throw new ChatError(404, 'Chat not found.');
    const state = this.db
      .prepare('SELECT paused, updated_ms AS updatedAtMs FROM workspace_queue_state WHERE owner=? AND chat=?')
      .get(owner, chat);
    const items = this.db
      .prepare(
        'SELECT id, text, status, error, delivery_uncertain AS deliveryUncertain, model, codex_profile AS codexProfile, browser_mode AS browserMode, image_ids_json AS imageIdsJson FROM workspace_queued_prompts WHERE owner=? AND chat=? ORDER BY position ASC',
      )
      .all(owner, chat)
      .map((row) => {
        let imageIds = [];
        if (typeof row.imageIdsJson === 'string' && row.imageIdsJson) {
          try {
            const parsed = JSON.parse(row.imageIdsJson);
            if (Array.isArray(parsed)) imageIds = parsed.filter((id) => typeof id === 'string' && chatID.test(id));
          } catch {}
        }
        const images = imageIds.length ? this.imagesByIds(owner, imageIds) : [];
        return {
          id: row.id,
          text: row.text,
          status: row.status,
          error: row.error ?? null,
          deliveryUncertain: Boolean(row.deliveryUncertain),
          model: row.model ?? null,
          ...(row.codexProfile && { codexProfile: row.codexProfile, browserMode: row.browserMode }),
          ...(imageIds.length ? { imageIds, images } : {}),
        };
      });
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
        'SELECT chat, id, text, status, error, delivery_uncertain AS deliveryUncertain, model, codex_profile AS codexProfile, browser_mode AS browserMode, image_ids_json AS imageIdsJson FROM workspace_queued_prompts WHERE owner=? ORDER BY chat ASC, position ASC',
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
      let imageIds = [];
      if (typeof row.imageIdsJson === 'string' && row.imageIdsJson) {
        try {
          const parsed = JSON.parse(row.imageIdsJson);
          if (Array.isArray(parsed)) imageIds = parsed.filter((id) => typeof id === 'string' && chatID.test(id));
        } catch {}
      }
      const images = imageIds.length ? this.imagesByIds(owner, imageIds) : [];
      queues[row.chat].items.push({
        id: row.id,
        text: row.text,
        status: row.status,
        error: row.error ?? null,
        deliveryUncertain: Boolean(row.deliveryUncertain),
        model: row.model ?? null,
        ...(row.codexProfile && { codexProfile: row.codexProfile, browserMode: row.browserMode }),
        ...(imageIds.length ? { imageIds, images } : {}),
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

  syncQueue(owner, chat, payload, meta = {}) {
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
    const savedRoute = this.db.prepare('SELECT codex_profile,browser_mode,model FROM workspace_queued_prompts WHERE owner=? AND chat=? AND id=?');
    const items = payload.items.map((raw) => {
      if (!raw || typeof raw !== 'object' || Array.isArray(raw))
        throw new ChatError(400, 'Invalid queued prompt.');
      if (typeof raw.id !== 'string' || !queueItemID.test(raw.id) || seen.has(raw.id))
        throw new ChatError(400, 'Invalid queued prompt identifier.');
      seen.add(raw.id);
      if (typeof raw.text !== 'string') throw new ChatError(400, 'Invalid queued prompt text.');
      const imageIds = normalizeImageIds(raw.imageIds);
      const text = raw.text.trim();
      if ((!text && !imageIds.length) || Buffer.byteLength(text) > maxQueueItemBytes)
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
      // Older sync clients round-trip existing item IDs without account fields.
      const prior = raw.codexProfile === undefined ? savedRoute.get(owner, chat, raw.id) : null;
      const codexProfile = raw.codexProfile ?? (prior?.model === model ? prior.codex_profile : null);
      if (codexProfile != null) this.validateCodexProfile(owner, codexProfile, model);
      if (raw.browserMode != null && !['model','primary'].includes(raw.browserMode))
        throw new ChatError(400, 'Invalid browser choice.');
      return {
        codexProfile,
        browserMode: raw.browserMode ?? prior?.browser_mode ?? null,
        id: raw.id,
        text,
        status,
        error,
        deliveryUncertain: raw.deliveryUncertain ? 1 : 0,
        model,
        imageIds,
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
      const checkImg = this.db.prepare('SELECT 1 FROM workspace_images WHERE owner=? AND id=?');
      const insert = this.db.prepare(
        'INSERT INTO workspace_queued_prompts(id,owner,chat,position,text,status,error,delivery_uncertain,model,codex_profile,browser_mode,image_ids_json) VALUES(?,?,?,?,?,?,?,?,?,?,?,?)',
      );
      for (const [position, item] of items.entries()) {
        for (const imgId of item.imageIds) {
          if (!checkImg.get(owner, imgId)) throw new ChatError(404, 'Attached image not found. Upload it again.');
        }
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
          item.codexProfile,
          item.browserMode,
          item.imageIds.length ? JSON.stringify(item.imageIds) : null,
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
    const result = { ...this.readQueue(owner, chat), applied: true };
    this.hooks.onQueueUpdated?.(owner, chat, result, meta);
    return result;
  }

  removePromptQueueItem(owner, chat, request) {
    if (typeof chat !== 'string' || !chatID.test(chat) || typeof request !== 'string' || !chatID.test(request))
      throw new ChatError(404, 'Queued message not found.');
    const chatRow = this.db.prepare('SELECT id FROM workspace_chats WHERE owner=? AND id=?').get(owner, chat);
    if (!chatRow) throw new ChatError(404, 'Chat not found.');
    let removed = false;
    this.db.exec('BEGIN IMMEDIATE');
    try {
      const info = this.db
        .prepare('DELETE FROM workspace_prompt_queue WHERE owner=? AND chat=? AND request=?')
        .run(owner, chat, request);
      removed = info.changes > 0;
      const remaining = this.db
        .prepare('SELECT 1 FROM workspace_prompt_queue WHERE owner=? AND chat=? LIMIT 1')
        .get(owner, chat);
      if (!remaining) {
        this.db.prepare('UPDATE workspace_chats SET queue_held=0 WHERE owner=? AND id=?').run(owner, chat);
      }
      this.db.exec('COMMIT');
    } catch (err) {
      this.db.exec('ROLLBACK');
      throw err;
    }
    const queue = this.db
      .prepare('SELECT request,prompt,model FROM workspace_prompt_queue WHERE owner=? AND chat=? ORDER BY position')
      .all(owner, chat);
    const heldRow = this.db
      .prepare('SELECT queue_held AS queueHeld FROM workspace_chats WHERE owner=? AND id=?')
      .get(owner, chat);
    if (removed) {
      this.live.get(chat)?.changed('queue');
      this.hooks.onPromptQueueUpdated?.(owner, chat, { queue, queueHeld: Boolean(heldRow?.queueHeld) });
    }
    return { removed, queue, queueHeld: Boolean(heldRow?.queueHeld) };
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
          'INSERT INTO workspace_chats(id,owner,title,provider_thread,thread_provider,model,profile,browser_profile,source_owner,source_thread,source_updated,updated) VALUES(?,?,?,NULL,NULL,?,?,?,?,?,?,0)',
        )
        .run(id, owner, title, chatModel, primaryProfile, primaryProfile, sourceOwner, sourceThread, sourceUpdated);
      const insertTurn = this.db.prepare(
        'INSERT INTO workspace_turns(owner,chat,request,fingerprint,prompt,reply,error,state,requested_model,model,browser_profile) VALUES(?,?,?,?,?,?,?,?,NULL,?,?)',
      );
      for (const turn of turns) {
        insertTurn.run(
          owner,
          id,
          randomUUID(),
          turn.fingerprint,
          turn.prompt,
          turn.reply,
          turn.error,
          turn.state,
          turn.model,
          primaryProfile,
        );
      }
      this.db
        .prepare('UPDATE workspace_chats SET updated=(SELECT max(updated)+1 FROM workspace_chats WHERE owner=?) WHERE owner=? AND id=?')
        .run(owner, owner, id);
      this.db.exec('COMMIT');
      return { id, created: true };
    } catch (error) {
      this.db.exec('ROLLBACK');
      throw error;
    }
  }

  validateCodexProfile(owner, profile, model) {
    if (profile === undefined) return;
    if (typeof model !== 'string' || !modelID.test(model) || providerOf(model) !== 'codex')
      throw new ChatError(400, 'Choose an OpenAI model for this account.');
    if (!this.profiles.list(owner, 'codex').profiles.some(p => p.id === profile))
      throw new ChatError(404, 'OpenAI account unavailable.');
  }

  profileForChat(owner, id, provider) {
    const row = this.db.prepare('SELECT profile,codex_profile FROM workspace_chats WHERE owner=? AND id=?').get(owner,id);
    if (!row) throw new ChatError(404, 'Chat not found.');
    if (provider) return this.profiles.profileForProvider(owner,
      (provider === 'codex' && row.codex_profile) || row.profile || primaryProfile, provider);
    return row.profile ?? primaryProfile;
  }

  browserForTurn(owner, chat, request) {
    const turn = this.db.prepare(`SELECT COALESCE(t.browser_profile,c.profile,?) AS profile
      FROM workspace_turns t JOIN workspace_chats c ON c.owner=t.owner AND c.id=t.chat
      WHERE t.owner=? AND t.chat=? AND t.request=?`).get(primaryProfile,owner,chat,request);
    if (!turn) throw new ChatError(404,'Chat turn not found.');
    return turn.profile;
  }

  confirmedEmail(owner,id,provider,profile) {
    return this.db.prepare(`SELECT provider_email FROM workspace_turns
          WHERE owner=? AND chat=? AND (effective_profile IS NULL OR effective_profile=?) AND provider_email IS NOT NULL AND
          CASE WHEN model LIKE 'claude/%' THEN 'claude' WHEN model LIKE 'gemini/%' THEN 'gemini' ELSE 'codex' END = ?
          ORDER BY seq DESC LIMIT 1`).get(owner,id,profile,provider)?.provider_email?.trim().toLowerCase();
  }

  read(owner, id, before) {
    const chat = this.db
      .prepare(`SELECT id,title,model,queue_held AS queueHeld, COALESCE(browser_mode,CASE WHEN browser_profile='primary' AND profile<>'primary'
         THEN 'primary' ELSE 'model' END) AS browserMode FROM workspace_chats WHERE owner=? AND id=?`)
      .get(owner, id);
    if (!chat) throw new ChatError(404, 'Chat not found.');
    const rows = this.db
      .prepare(
        "SELECT seq,request,prompt,reply,CASE WHEN state='interrupted' AND pause_requested=1 AND error IS NULL THEN 'paused' ELSE state END AS state,pause_requested AS pauseRequested,error,requested_model AS requestedModel,model,provider_email AS providerEmail,source,updated_at AS updatedAt,started_at AS startedAt,worked_for_seconds AS workedForSeconds,activity_json AS activityJson FROM workspace_turns WHERE owner=? AND chat=? AND seq<? ORDER BY seq DESC LIMIT ?",
      )
      .all(owner, id, before, pageSize + 1);
    const turns = rows.slice(0, pageSize).reverse();
    const imagesByReq = this.imagesByRequests(owner, turns.map((t) => t.request));
    for (const turn of turns) {
      turn.actions = this.actions.list(owner,id,turn.request);
      turn.images = imagesByReq.get(turn.request) ?? [];
      turn.startedAt = typeof turn.startedAt === 'number' && Number.isFinite(turn.startedAt) && turn.startedAt > 0 ? turn.startedAt : null;
      turn.workedForSeconds = typeof turn.workedForSeconds === 'number' && Number.isFinite(turn.workedForSeconds) && turn.workedForSeconds >= 0 ? turn.workedForSeconds : null;
      let activity = [];
      if (typeof turn.activityJson === 'string' && turn.activityJson) {
        try {
          const parsed = JSON.parse(turn.activityJson);
          if (Array.isArray(parsed)) activity = parsed;
        } catch {}
      }
      turn.activity = activity;
      delete turn.activityJson;
    }
    const queue = this.db.prepare(`SELECT request,prompt,model FROM workspace_prompt_queue
      WHERE owner=? AND chat=? ORDER BY position`).all(owner,id);
    return { ...chat, queueHeld:Boolean(chat.queueHeld), queue, turns, next: rows.length > pageSize ? turns[0].seq : null };
  }

  send(owner, target, request, prompt, model, profile, browserMode, primaryGoogleEmail, allowQueue = false, meta = {}) {
    if (typeof allowQueue !== 'boolean') throw new ChatError(400, 'Invalid queue option.');
    const imageIds = normalizeImageIds(meta?.imageIds);
    const normalizedPrompt = typeof prompt === 'string' ? prompt : (imageIds.length ? '' : null);
    if (
      typeof request !== 'string' ||
      !chatID.test(request) ||
      typeof normalizedPrompt !== 'string' ||
      (!normalizedPrompt.trim() && !imageIds.length) ||
      Buffer.byteLength(normalizedPrompt) > 262_144
    )
      throw new ChatError(400, 'Enter a message of up to 256 KB.');
    prompt = normalizedPrompt;
    if (model !== undefined && (typeof model !== 'string' || !modelID.test(model)))
      throw new ChatError(400, 'Choose a valid model.');
    const codexProfile = meta?.codexProfile;
    this.validateCodexProfile(owner, codexProfile, model);
    const old = this.db.prepare(`
      SELECT t.chat,t.request,t.fingerprint,c.profile,t.browser_profile FROM (
        SELECT owner,chat,request,fingerprint,browser_profile FROM workspace_turns WHERE owner=? AND request=?
        UNION ALL SELECT owner,chat,request,fingerprint,browser_profile FROM workspace_prompt_queue WHERE owner=? AND request=?
      ) t
      JOIN workspace_chats c ON c.owner=t.owner AND c.id=t.chat`).get(owner,request,owner,request);
    // Resolve an implicit retry against its original chat, even if the default changed.
    if (profile === null) throw new ChatError(400, 'Choose a valid account profile.');
    const account = profile ?? (old ? old.profile ?? primaryProfile
      : target ? this.profileForChat(owner,target) : this.profiles.list(owner,providerOf(model)).selected);
    this.profiles.namespace(owner,account);
    if (browserMode !== undefined && !['model','primary'].includes(browserMode))
      throw new ChatError(400,'Choose the model account’s browser or Primary Chrome.');
    const savedBrowser = old ? old.browser_profile : target && this.db.prepare(
      'SELECT browser_profile FROM workspace_chats WHERE owner=? AND id=?').get(owner,target)?.browser_profile;
    const browserProfile = browserMode === 'primary' ? primaryProfile :
      browserMode === 'model' ? (codexProfile ?? account) : savedBrowser ?? account;
    const payload = model === undefined ? [target, prompt] : [target, prompt, model];
    if (account !== primaryProfile) payload.push({profile:account});
    if (browserProfile !== account) payload.push({browserProfile});
    if (codexProfile !== undefined) payload.push({codexProfile});
    if (imageIds.length) payload.push({imageIds});
    const fingerprint = createHash('sha256').update(JSON.stringify(payload)).digest('hex');
    if (old) {
      if (old.fingerprint !== fingerprint)
        throw new ChatError(409, 'This send identifier already belongs to another message.');
      return { id: old.chat, request };
    }
    let chat, expectedEmail, effectiveProfile, createdChat = false, createdTitle = null;
    this.db.exec('BEGIN IMMEDIATE');
    try {
      if (target) {
        chat = this.db
          .prepare('SELECT id,provider_thread,thread_provider,thread_profile,model,profile FROM workspace_chats WHERE owner=? AND id=?')
          .get(owner, target);
        if (!chat) throw new ChatError(404, 'Chat not found.');
        if (!allowQueue && (this.pending(owner, target) ||
          this.db
            .prepare("SELECT 1 FROM workspace_turns WHERE owner=? AND chat=? AND state='working'")
            .get(owner, target)
        ))
          throw new ChatError(409, 'Wait for the current reply before sending another message.');
      }
      if (this.db.prepare('SELECT count(*) AS n FROM workspace_prompt_queue WHERE owner=?').get(owner).n >= 256)
        throw new ChatError(429, 'Your workspace queue is full. Wait for a prompt to finish.');
      if (imageIds.length) {
        const checkImg = this.db.prepare('SELECT id, request FROM workspace_images WHERE owner=? AND id=?');
        for (const imgId of imageIds) {
          const row = checkImg.get(owner, imgId);
          if (!row) throw new ChatError(404, 'Attached image not found. Upload it again.');
          if (row.request !== null && row.request !== request)
            throw new ChatError(409, 'This image is already attached to another message.');
        }
      }
      if (!chat) {
        chat = { id: randomUUID(), provider_thread: null, profile: account };
        const title = prompt.trim()
          ? Array.from(prompt.trim().replace(/\s+/gu, ' ')).slice(0, 80).join('')
          : (imageIds.length === 1 ? 'Image' : `${imageIds.length} images`);
        createdChat = true;
        createdTitle = title;
        this.db
          .prepare('INSERT INTO workspace_chats(id,owner,title,updated,profile) VALUES(?,?,?,0,?)')
          .run(chat.id, owner, title,chat.profile);
      }
      model ??= this.db.prepare('SELECT model FROM workspace_prompt_queue WHERE owner=? AND chat=? ORDER BY position DESC LIMIT 1').get(owner,chat.id)?.model
        ?? this.db.prepare("SELECT requested_model FROM workspace_turns WHERE owner=? AND chat=? AND state='working'").get(owner,chat.id)?.requested_model
        ?? chat.model ?? undefined;
      const provider = providerOf(model);
      if (target && !createdChat) {
        const currentChatProfile = chat.profile ?? primaryProfile;
        if (profile !== undefined && profile !== currentChatProfile) {
          const isEmptyChat = !this.pending(owner, target) &&
            !this.db.prepare('SELECT 1 FROM workspace_turns WHERE owner=? AND chat=? LIMIT 1').get(owner, target);
          if (isEmptyChat) {
            chat.profile = profile;
            this.db.prepare('UPDATE workspace_chats SET profile=? WHERE owner=? AND id=?').run(profile, owner, chat.id);
          } else {
            const fallbackForProvider = this.profiles.profileForProvider(owner, currentChatProfile, provider);
            if (profile !== fallbackForProvider)
              throw new ChatError(409, 'This chat uses a different account profile. Open a new chat to change accounts.');
          }
        }
      }
      effectiveProfile = codexProfile ?? this.profileForChat(owner, chat.id, provider);
      this.profiles.forProvider(owner, effectiveProfile, provider);
      const binding = this.profiles.binding(owner, effectiveProfile);
      if (binding) expectedEmail = binding.email;
      else if (codexProfile === primaryProfile) expectedEmail = this.profiles.primaryEmail(owner, provider);
      if (imageIds.length) {
        const attach = this.db.prepare('UPDATE workspace_images SET chat=?, request=?, position=? WHERE owner=? AND id=? AND (request IS NULL OR request=?)');
        for (const [position, imgId] of imageIds.entries()) {
          const info = attach.run(chat.id, request, position, owner, imgId, request);
          if (info.changes !== 1) throw new ChatError(409, 'Could not attach image. Upload it again.');
        }
      }
      this.db.prepare(`INSERT INTO workspace_prompt_queue(owner,chat,request,fingerprint,prompt,model,expected_email,browser_profile,primary_google_email,effective_profile,image_ids_json)
        VALUES(?,?,?,?,?,?,?,?,?,?,?)`).run(owner,chat.id,request,fingerprint,prompt,model ?? null,expectedEmail ?? null,
          browserProfile,browserProfile === primaryProfile ? primaryGoogleEmail ?? null : null,effectiveProfile,imageIds.length ? JSON.stringify(imageIds) : null);
      this.db.prepare(`UPDATE workspace_chats SET updated=(SELECT max(updated)+1 FROM workspace_chats WHERE owner=?),
        browser_profile=?,browser_mode=COALESCE(?,browser_mode),codex_profile=COALESCE(codex_profile,?)
        WHERE owner=? AND id=?`).run(owner,browserProfile,browserMode ?? null,codexProfile ?? null,owner,chat.id);
      this.db.exec('COMMIT');
    } catch (error) {
      this.db.exec('ROLLBACK');
      throw error;
    }
    this.turnMeta.set(request, { source: meta?.source || 'server', clientId: meta?.clientId || null });
    if (createdChat) this.hooks.onChatCreated?.(owner, chat.id, createdTitle, model ?? null);
    this.live.get(chat.id)?.changed('queue');
    this.hooks.onPromptQueueUpdated?.(owner, chat.id);
    this.drain(owner);
    return { id: chat.id, request };
  }

  noteModelChanged(owner, chat, atMs = Date.now()) {
    const key = owner + ':' + chat;
    const prev = this.modelChangedAt.get(key) ?? 0;
    this.modelChangedAt.set(key, Math.max(prev, Number(atMs) || Date.now()));
  }

  modelChangedSince(owner, chat, sinceMs) {
    if (typeof sinceMs !== 'number' || !Number.isFinite(sinceMs)) return false;
    return (this.modelChangedAt.get(owner + ':' + chat) ?? 0) > sinceMs;
  }

  pending(owner, chat) {
    return this.db.prepare('SELECT 1 FROM workspace_prompt_queue WHERE owner=? AND chat=? LIMIT 1').get(owner,chat);
  }

  holdPending(owner, chat) {
    if (this.pending(owner,chat))
      this.db.prepare('UPDATE workspace_chats SET queue_held=1 WHERE owner=? AND id=?').run(owner,chat);
  }

  resumeQueue(owner, chat, first) {
    const row = this.db.prepare(`SELECT c.queue_held,q.request FROM workspace_chats c
      LEFT JOIN workspace_prompt_queue q ON c.owner=q.owner AND c.id=q.chat
      WHERE c.owner=? AND c.id=? ORDER BY q.position LIMIT 1`).get(owner,chat);
    if (!row) throw new ChatError(404,'Chat not found.');
    if (!row.queue_held || row.request !== first) throw new ChatError(409,'The queue has changed. Refresh this chat.');
    this.db.prepare('UPDATE workspace_chats SET queue_held=0 WHERE owner=? AND id=?').run(owner,chat);
    this.hooks.onPromptQueueUpdated?.(owner, chat);
    this.drain(owner);
    return {received:true};
  }

  drain(owner) {
    // Retire any abandoned Mac-mirrored working turns before checking per-chat availability.
    this.hooks.onBeforeDrain?.(owner);
    // Single writer. Claim and remove the entry in one transaction before calling a provider.
    // An interrupted working turn is never placed back in the queue.
    // Match macOS Desktop: serialize within each chat, with no artificial cap on concurrent chats.
    while (true) {
      const next = this.db.prepare(`SELECT q.*,c.id,CASE WHEN c.native_tool_thread=1 THEN c.provider_thread END AS provider_thread,c.thread_provider,c.thread_profile,c.profile
        FROM workspace_prompt_queue q JOIN workspace_chats c ON c.owner=q.owner AND c.id=q.chat
        WHERE q.owner=? AND c.queue_held=0 AND NOT EXISTS (
          SELECT 1 FROM workspace_turns t WHERE t.owner=q.owner AND t.chat=q.chat AND t.state='working'
        ) ORDER BY q.position LIMIT 1`).get(owner);
      if (!next) return;
      const browserProfile = next.browser_profile ?? next.profile ?? primaryProfile;
      const startedAt = Date.now();
      let turnSeq = null;
      this.db.exec('BEGIN IMMEDIATE');
      try {
        const info = this.db.prepare(`INSERT INTO workspace_turns(owner,chat,request,fingerprint,prompt,requested_model,browser_profile,effective_profile,state,started_at,updated_at)
          VALUES(?,?,?,?,?,?,?,?,'working',?,?)`).run(owner,next.id,next.request,next.fingerprint,next.prompt,next.model,browserProfile,next.effective_profile,startedAt,startedAt);
        turnSeq = Number(info.lastInsertRowid);
        this.db.prepare('DELETE FROM workspace_prompt_queue WHERE position=?').run(next.position);
        this.db.exec('COMMIT');
      } catch (error) { this.db.exec('ROLLBACK'); throw error; }
      const meta = this.turnMeta.get(next.request) || {};
      const turnImages = this.imagesForTurn(owner, next.request);
      this.hooks.onTurnStarted?.(owner, next.id, { request: next.request, seq: turnSeq, prompt: next.prompt, images: turnImages, model: next.model, source: meta.source || 'server', clientId: meta.clientId || null, startedAt });
      void this.finish(owner,next,next.request,next.prompt,next.model,next.expected_email,browserProfile,next.primary_google_email,startedAt)
        .then(() => this.drain(owner))
        .catch(() => console.error('Workspace chat queue could not advance'));
    }
  }

  pause(owner, chat, request, meta = {}) {
    const canonicalChat = this.hooks.resolveChatId?.(owner, chat) ?? chat;
    const row = this.db
      .prepare('SELECT state,pause_requested,source FROM workspace_turns WHERE owner=? AND chat=? AND request=?')
      .get(owner, canonicalChat, request);
    if (!row) throw new ChatError(404, 'Chat turn not found.');
    if (row.state !== 'working') return { received: true };
    const source = row.source || 'server';
    if (source === 'mac') {
      const live = this.live.get(canonicalChat);
      if (!row.pause_requested) {
        const partial = live?.request === request && live.text ? live.text : null;
        this.db
          .prepare("UPDATE workspace_turns SET pause_requested=1,reply=coalesce(?,reply) WHERE owner=? AND chat=? AND request=? AND state='working'")
          .run(partial, owner, canonicalChat, request);
        this.holdPending(owner, canonicalChat);
        if (live?.request === request) live.changed();
      }
      this.hooks.onTurnPauseRequested?.(owner, canonicalChat, {
        request,
        source: 'mac',
        clientId: meta?.clientId ?? null,
      });
      return { received: true };
    }
    if (row.pause_requested) return { received: true };
    const live = this.live.get(canonicalChat);
    if (!live || live.request !== request || !live.controller)
      throw new ChatError(409, 'The worker is no longer connected.');
    // Keep the working slot until the worker exits or an already-dispatched action settles.
    this.db
      .prepare("UPDATE workspace_turns SET pause_requested=1,reply=? WHERE owner=? AND chat=? AND request=? AND state='working'")
      .run(live.text || null, owner, canonicalChat, request);
    live.controller.abort();
    live.changed();
    this.hooks.onTurnPauseRequested?.(owner, canonicalChat, {
      request,
      source,
      clientId: meta?.clientId ?? null,
    });
    return { received: true };
  }

  async finish(owner, chat, request, prompt, model, expectedEmail, browserProfile, primaryGoogleEmail, startedAt = Date.now()) {
    const live = new LiveReply();
    live.request = request;
    live.controller = new AbortController();
    const signal = live.controller.signal;
    const meta = this.turnMeta.get(request) || {};
    const append = delta => {
      if (!signal.aborted) {
        live.append(delta);
        this.hooks.onTurnDelta?.(owner, chat.id, { request, delta, text: live.text, source: meta.source || 'server', clientId: meta.clientId || null, startedAt });
      }
    };
    this.live.set(chat.id, live);
    let result;
    const provider = providerOf(model);
    const effectiveProfile = chat.effective_profile ?? this.profiles.profileForProvider(owner, chat.profile ?? primaryProfile, provider);
    const binding = this.profiles.binding(owner, effectiveProfile);
    const prevConfirmed = !binding && (provider === 'codex' || provider === 'claude')
      ? this.confirmedEmail(owner, chat.id, provider, effectiveProfile)
      : undefined;
    const currentPrimary = !binding && effectiveProfile === primaryProfile && (provider === 'codex' || provider === 'claude')
      ? this.profiles.primaryEmail(owner, provider)
      : undefined;
    const primaryAccountChanged = Boolean(prevConfirmed && (!currentPrimary || currentPrimary !== prevConfirmed));
    const switching = Boolean(
      chat.provider_thread &&
        (provider !== (chat.thread_provider || 'codex') ||
          effectiveProfile !== (chat.thread_profile || chat.profile || primaryProfile) ||
          primaryAccountChanged),
    );
    const rebuild = Boolean(
      !chat.provider_thread &&
        this.db
          .prepare("SELECT 1 FROM workspace_turns WHERE owner=? AND chat=? AND (state='completed' OR pause_requested=1) AND state<>'working' LIMIT 1")
          .get(owner, chat.id),
    );
    let previousThread = switching ? null : chat.provider_thread;
    let transferred = switching || rebuild;
    let turnExpectedEmail = binding?.email ?? (typeof expectedEmail === 'string' && expectedEmail.trim() ? expectedEmail.trim().toLowerCase() : undefined);
    try {
      const profileWorkspace = this.profiles.forProvider(owner, effectiveProfile, provider);
      if (!turnExpectedEmail && !binding && previousThread && prevConfirmed) {
        turnExpectedEmail = prevConfirmed;
      }
      const resendRequested=/^(?:(?:please|can you|could you|would you)\s+)*(?:resend(?:\s+(?:(?:the|a|my|another|new|github|verification|sms|text)\s+)*(?:code|sms|text|it))?|send (?:me )?(?:another|a new|a fresh) (?:verification |sms |github )?(?:code|text))(?: please)?[.!?]*$/i.test(prompt.trim());
      // Bind the account hint to this user's explicit request, outside model arguments.
      const addresses = [...new Set(prompt.match(/[\w.+-]+@[\w.-]+\.[a-z]{2,63}/gi) ?? [])];
      const specified = /\b(?:sign|log)[ -]?in(?:to)?\s+(?:to\s+)?(?:Microsoft\s+)?Outlook\s+(?:as|using|with)\s+([\w.+-]+@[\w.-]+\.[a-z]{2,63})\b/i.exec(prompt);
      const outlookEmail = addresses.length===1 && specified?.[1]===addresses[0] ? addresses[0] : undefined;
      const browser = {
        resendRequested,outlookEmail,
        workspace:this.profiles.namespace(owner,browserProfile),
        googleEmail:browserProfile === primaryProfile ? primaryGoogleEmail :
          this.db.prepare('SELECT email FROM profile_google_accounts WHERE owner=? AND profile=?').get(owner,browserProfile)?.email
      };
      const otherBrowserUsed = this.db.prepare(`SELECT 1 FROM workspace_turns WHERE owner=? AND chat=?
        AND COALESCE(browser_profile,?)<>? LIMIT 1`).get(owner,chat.id,chat.profile ?? primaryProfile,browserProfile);
      const originalLoginReference = (anySite = false) => {
        // Private pages are absent from inventory. Reuse only this chat's recorded
        // public sign-in reference in the same browser profile.
        const prior = this.db.prepare(`SELECT json_extract(a.action,'$.tab') AS tab, json_extract(a.action,'$.url') AS url
          FROM workspace_actions a JOIN workspace_turns t ON a.owner=t.owner AND a.request=t.request
          WHERE t.owner=? AND t.chat=? AND COALESCE(t.browser_profile,?)=?
            AND (? OR json_extract(a.action,'$.url')='https://github.com/login')
            AND ((a.state='sign_in_required' AND json_extract(a.action,'$.tool') IN ('browser_read','browser_open','browser_navigate'))
              OR (a.state='completed' AND json_extract(a.action,'$.tool') IN ('browser_choose_account','browser_resume_sms','browser_resend_sms','browser_choose_method','browser_enter_identifier')))
          ORDER BY t.seq DESC,a.rowid DESC LIMIT 1`).get(owner,chat.id,chat.profile ?? primaryProfile,browserProfile,Number(anySite));
        if (/^[0-9a-f]{32}$/i.test(prior?.tab || ''))
          return {tab:prior.tab,url:prior.url};
      };
      const tools = {workspaceTools:true, ...(this.messages.paired(owner) && {imessage:true}),
        ...(this.messages.supportsContacts(owner) && {contacts:true}),
        ...(this.macosRunner.paired(owner) && {macosRunner:true})};
      const sent = new Set();
      const previousSignIn = /sign[ -]?in|log[ -]?in|verif|sms|text message|passkey|code/i.test(prompt)
        ? originalLoginReference(!resendRequested) : undefined;
      const methodSteps = new Set();
      let visualObservation, identifierSubmitted=false;
      let offeredChoice, resumedSms = false, resentSms = false;
      const serverActivity = [];
      const describeAction = (act) => {
        const tool = String(act?.tool || 'tool');
        const title = tool.replaceAll('_', ' ');
        const body = act?.command || act?.url || act?.query || act?.label || act?.text || act?.direction || '';
        return { title: title.slice(0, 120), body: String(body).slice(0, 600) };
      };
      const pushActivity = () => {
        const bounded = serverActivity.slice(-30);
        try {
          this.db.prepare("UPDATE workspace_turns SET activity_json=? WHERE owner=? AND chat=? AND request=? AND state='working'")
            .run(JSON.stringify(bounded), owner, chat.id, request);
        } catch {}
        this.hooks.onTurnDelta?.(owner, chat.id, {
          request,
          delta: '',
          text: live.text,
          source: meta.source || 'server',
          clientId: meta.clientId || null,
          startedAt,
          activity: bounded,
        });
      };
      const handleAction = async (result, actionSignal = signal) => {
        actionSignal.throwIfAborted();
        const actualAccount = typeof result.account === 'string' ? result.account.trim().toLowerCase() : undefined;
        if ((turnExpectedEmail && actualAccount !== turnExpectedEmail) || !model || result.model !== model || !chatID.test(result.thread) || (previousThread && result.thread !== previousThread))
          throw Error('Unverified tool request');
        previousThread = result.thread;
        if (['macos_terminal','macos_status'].includes(result.action?.tool) && !tools.macosRunner) {
          return {stop:{status:'action_stopped',explanation:'This workspace has no paired macOS dev VM.'}};
        }
        if (isContactsTool(result.action?.tool) && !tools.contacts) {
          return {stop:{status:'action_stopped',explanation:'A connected Contacts-capable Mac worker is required.'}};
        }
        if (['imessage_send','imessage_status'].includes(result.action?.tool) && !tools.imessage) {
          return {stop:{status:'action_stopped',explanation:'This workspace has no paired Messages worker.'}};
        }
        if (result.action?.tool === 'imessage_send') {
          const key = JSON.stringify([result.action.recipient,result.action.text]);
          if (sent.has(key)) {
            return {stop:{status:'action_stopped',explanation:'This iMessage was already requested in this turn. No second send was attempted.'}};
          }
          sent.add(key);
        }
        if (['browser_click_at','browser_press_at'].includes(result.action?.tool) &&
            (!visualObservation || Date.now() > visualObservation.expires ||
             !['tab','url','ref'].every(k=>result.action[k]===visualObservation[k]))) {
          return {toolResult:{tool:result.action.tool,ok:false,output:'Get a fresh screenshot of that tab before using visual input.'}};
        }
        const visualExpires=visualObservation?.expires;
        visualObservation = undefined;
        if (['browser_choose_account','browser_enter_identifier','browser_resume_sms','browser_resend_sms','browser_choose_method'].includes(result.action?.tool) && (!offeredChoice ||
            !['tool','tab','url','ref'].every(key => offeredChoice[key] === result.action[key]) ||
            (result.action.tool === 'browser_enter_identifier' && (identifierSubmitted || !outlookEmail)) ||
            (result.action.tool === 'browser_choose_method' && methodSteps.has(result.action.ref.split('.')[0])) ||
            (result.action.tool === 'browser_resume_sms' && resumedSms) || (result.action.tool === 'browser_resend_sms' && (!resendRequested || resentSms)))) {
          return {stop:{status:'action_stopped',explanation:'The account selection has expired. Read the sign-in tab again.'}};
        }
        offeredChoice = undefined;
        if (result.action.tool === 'browser_enter_identifier') identifierSubmitted=true;
        if (identifierSubmitted && result.action.tool === 'browser_read') browser.outlookEmail=undefined;
        if (result.action.tool === 'browser_choose_method') methodSteps.add(result.action.ref.split('.')[0]);
        if (result.action.tool === 'browser_resume_sms') resumedSms = true;
        if (result.action.tool === 'browser_resend_sms') resentSms = true;
        const actSummary = describeAction(result.action);
        const actEntry = { id: `srv-${serverActivity.length + 1}`, kind: 'tool', title: actSummary.title, body: actSummary.body, status: 'running' };
        serverActivity.push(actEntry);
        pushActivity();
        const outcome = await this.actions.perform(owner, chat.id, request, result.action, () => live.changed(), profileWorkspace,actionSignal,{...browser,visualExpires});
        if (actionSignal.aborted) {
          actEntry.status = 'failed';
          pushActivity();
          return {stop:{status:'paused'}};
        }
        if (outcome.stopped) {
          actEntry.status = 'failed';
          pushActivity();
          return {stop:{status:'action_stopped', explanation:outcome.stopped}};
        }
        const receipt = outcome.receipt;
        actEntry.status = receipt.ok ? 'succeeded' : 'failed';
        pushActivity();
        let image;
        if (result.action.tool === 'browser_screenshot' && receipt.ok) {
          if (!/^[a-f0-9]{64}$/.test(receipt.ref) || typeof receipt.image !== 'string' ||
              receipt.image.length > 500000 || !/^\/9j\/[A-Za-z0-9+/]*={0,2}$/.test(receipt.image))
            throw Error('Invalid screenshot receipt');
          image = receipt.image;
          let obsUrl = result.action.url;
          try {
            const parsed = JSON.parse(receipt.output);
            if (typeof parsed?.url === 'string' && parsed.url) obsUrl = parsed.url;
          } catch {}
          visualObservation = {tab:result.action.tab,url:obsUrl,ref:receipt.ref,expires:Date.now()+120000};
        }
        if (['browser_read','browser_open','browser_navigate'].includes(result.action.tool) && receipt.ok)
          offeredChoice = receipt.accountChoice || receipt.signInChoice;
        const outputLimit = ['terminal', 'dev_terminal', 'macos_terminal'].includes(result.action.tool) ? 128_000 : 48_000;
        const output = Buffer.from(receipt.output).subarray(0, outputLimit).toString('utf8');
        const freshInventory = otherBrowserUsed && (result.action.tool === 'browser_tabs' ||
          (result.action.tool === 'browser_read' && !receipt.ok && !receipt.signInRequired));
        const previousSignIn = result.action.tool === 'browser_tabs' ? originalLoginReference(!resendRequested) : undefined;
        return {toolResult:{tool:result.action.tool,ok:receipt.ok,output,...(image && {image}),
          ...(offeredChoice && {nextAction:offeredChoice}),
          ...(freshInventory && {browserProfileChanged:true}),
          ...(offeredChoice?.tool === 'browser_choose_account' && {verifiedAccountMatch:true}),
          ...(previousSignIn && {previousSignIn})}};
      };
      const buildTurnContext = (includeHistory) => {
        const agentInstructions = !previousThread ? (this.hooks.getInstructions?.(owner, chat.id) || '') : '';
        if (!includeHistory && !agentInstructions) return undefined;
        const historyObj = includeHistory ? JSON.parse(transferredHistory(this.db, owner, chat.id)) : null;
        const buildCtx = () => JSON.stringify({ ...(agentInstructions && { agentInstructions }), ...(historyObj ?? {}) });
        let ctx = buildCtx();
        if (Buffer.byteLength(ctx) > 128000 && historyObj) {
          while (historyObj.turns.length > 1 && Buffer.byteLength(ctx) > 128000) {
            historyObj.turns.shift();
            historyObj.partial = true;
            ctx = buildCtx();
          }
          if (Buffer.byteLength(ctx) > 128000) ctx = JSON.stringify({ agentInstructions });
        }
        return ctx;
      };
      const turnImagesPayload = this.imagesPayloadForTurn(owner, request);
      const modelPrompt = prompt.trim()
        ? prompt
        : (turnImagesPayload.length === 1 ? 'See the attached image.' : `See the ${turnImagesPayload.length} attached images.`);
      let context = buildTurnContext(switching || rebuild);
      result = await this.run(profileWorkspace, { ...(turnExpectedEmail && { expectedEmail: turnExpectedEmail }), thread: previousThread, prompt: modelPrompt,
        ...(turnImagesPayload.length && { images: turnImagesPayload }),
        ...(model && {model,...tools}),
        ...(previousSignIn && {previousSignIn}),
        ...(context && {context}) }, append,signal,handleAction);
      if (!binding && !signal.aborted && result?.status === 'identity_mismatch' && previousThread) {
        previousThread = null;
        transferred = true;
        turnExpectedEmail = undefined;
        context = buildTurnContext(true);
        result = await this.run(profileWorkspace, { thread: null, prompt: modelPrompt,
          ...(turnImagesPayload.length && { images: turnImagesPayload }),
          ...(model && {model,...tools}),
          ...(previousSignIn && {previousSignIn}),
          ...(context && {context}) }, append,signal,handleAction);
      }
      while (!signal.aborted && result?.status === 'action') {
        const {stop,toolResult} = await handleAction(result);
        if (stop) { result = stop; break; }
        result = await this.run(profileWorkspace, {...(turnExpectedEmail && { expectedEmail: turnExpectedEmail }),thread:previousThread,toolResult,model,...tools}, append,signal);
      }
    } catch (err) {
      if (!signal.aborted) console.error('Workspace chat turn error', err?.name || 'Error', err?.message || '');
      result = null;
    }
    if (signal.aborted) {
      // A previously dispatched action keeps its own receipt. Never resume the CLI's
      // interrupted thread, which may contain private, unacknowledged partial state.
      this.db.exec('BEGIN IMMEDIATE');
      try {
        const stopped = ['paused','completed','action'].includes(result?.status);
        const error = stopped ? null : 'Pause requested. The worker did not confirm it stopped.';
        const elapsed = Math.max(0, (Date.now() - startedAt) / 1000);
        const switchedMidTurn = this.modelChangedSince(owner, chat.id, startedAt);
        this.db.prepare("UPDATE workspace_turns SET state='interrupted',error=?,worked_for_seconds=? WHERE owner=? AND chat=? AND request=? AND state='working'")
          .run(error,elapsed,owner,chat.id,request);
        if (switchedMidTurn) {
          this.db.prepare('UPDATE workspace_chats SET provider_thread=NULL,thread_provider=NULL,thread_profile=NULL WHERE owner=? AND id=?')
            .run(owner,chat.id);
        } else {
          this.db.prepare('UPDATE workspace_chats SET provider_thread=NULL,thread_provider=NULL,thread_profile=NULL,model=coalesce(?,model) WHERE owner=? AND id=?')
            .run(model ?? null,owner,chat.id);
        }
        this.holdPending(owner,chat.id);
        this.db.exec('COMMIT');
      } catch (err) { this.db.exec('ROLLBACK'); throw err; }
      finally { this.live.delete(chat.id); live.finish(); }
      this.hooks.onTurnSettled?.(owner, chat.id, { request, prompt, images: this.imagesForTurn(owner, request), reply: live.text || null, error: ['paused','completed','action'].includes(result?.status) ? null : 'Pause requested. The worker did not confirm it stopped.', state: ['paused','completed','action'].includes(result?.status) ? 'paused' : 'interrupted', model: null, requestedModel: model ?? null, source: meta.source || 'server', clientId: meta.clientId || null, startedAt, workedForSeconds: Math.max(0, (Date.now() - startedAt) / 1000) });
      this.turnMeta.delete(request);
      return;
    }
    const thread =
      typeof result?.thread === 'string' &&
      chatID.test(result.thread) &&
      (!previousThread || result.thread === previousThread)
        ? result.thread
        : null;
    const normalizedAccount = typeof result?.account === 'string' && result.account.trim()
      ? result.account.trim().toLowerCase()
      : null;
    const valid =
      thread &&
      result.status === 'completed' && (!turnExpectedEmail || normalizedAccount === turnExpectedEmail) &&
      (!model || result.model === model || (result.rerouted === true && modelID.test(result.model ?? ''))) &&
      typeof result.reply === 'string' &&
      result.reply.trim() &&
      Buffer.byteLength(result.reply) <= 8 * 1024 * 1024;
    const messages = {
      action_stopped: result?.explanation,
      identity_mismatch: 'The signed-in provider account differs from the selected email. Open Settings → AI provider accounts and reconnect the correct account.',
      disconnected: 'Connect ' + (provider === 'gemini' ? 'Antigravity' : provider === 'claude' ? 'Claude' : 'Codex') + ' in this workspace and send again.',
      usage_limit: 'This OpenAI account reached its Codex usage limit. Choose another OpenAI account in the model picker or try again after it resets.',
      rate_limited: 'The provider is rate-limiting requests. Wait a little before trying again.',
      context_limit: 'This conversation exceeds the model’s context limit. Start a new chat with a shorter request.',
      session_budget: 'This session has reached its budget. Start a new chat to continue.',
      provider_busy: 'The provider is overloaded. Try again later.',
      provider_auth: 'The provider rejected this account’s sign-in. Reconnect it in Settings → AI provider accounts before trying again.',
      provider_forbidden: 'The provider denied access to this request. Check the selected account and model.',
      tools_unavailable: 'The workspace CLI worker needs an update to use its tools.',
      failed: 'Kolmogor could not determine why the model failed to reply. Your message is saved.',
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
    const workedForSeconds = Math.max(0, (Date.now() - startedAt) / 1000);
    this.db.exec('BEGIN IMMEDIATE');
    try {
      const changed = this.db
        .prepare(
          "UPDATE workspace_turns SET reply=?,state=?,error=?,model=?,provider_email=?,worked_for_seconds=? WHERE owner=? AND request=? AND state='working'",
        )
        .run(valid ? result.reply : null, state, error, valid ? result.model ?? null : null, valid ? normalizedAccount : null, workedForSeconds, owner, request).changes;
      if (valid && effectiveProfile === primaryProfile && normalizedAccount)
        this.profiles.observePrimary(owner, provider, normalizedAccount);
      if (changed && thread && (valid || !transferred)) {
        const switchedMidTurn = this.modelChangedSince(owner, chat.id, startedAt);
        if (switchedMidTurn) {
          this.db
            .prepare('UPDATE workspace_chats SET native_tool_thread=1,provider_thread=?,thread_provider=?,thread_profile=? WHERE owner=? AND id=?')
            .run(thread, provider, effectiveProfile, owner, chat.id);
        } else {
          this.db
            .prepare('UPDATE workspace_chats SET native_tool_thread=1,provider_thread=?,thread_provider=?,thread_profile=?,model=coalesce(?,model) WHERE owner=? AND id=?')
            .run(thread, provider, effectiveProfile, valid ? model ?? result.model ?? null : null, owner, chat.id);
        }
      }
      if (!valid) this.holdPending(owner,chat.id);
      this.db.exec('COMMIT');
    } catch (err) {
      this.db.exec('ROLLBACK');
      throw err;
    } finally {
      this.live.delete(chat.id);
      live.finish();
    }
    this.hooks.onTurnSettled?.(owner, chat.id, { request, prompt, images: this.imagesForTurn(owner, request), reply: valid ? result.reply : null, error, state, model: valid ? result.model ?? null : null, requestedModel: model ?? null, source: meta.source || 'server', clientId: meta.clientId || null, startedAt, workedForSeconds });
    this.turnMeta.delete(request);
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

export async function chatRoute({ chats, workspace, req, res, url, json, authorized, primaryGoogleEmail }) {
  if (url.pathname === '/api/chats/images') {
    if (req.method !== 'POST') throw new ChatError(405, 'Unsupported chat action.');
    const data = await readJSON(req, maxImageUploadBodyBytes, 'Image upload too large.', 'Invalid image upload.');
    return json(201, chats.uploadImage(workspace, data));
  }
  const imageMatch = /^\/api\/chats\/images\/([a-f0-9-]+)$/.exec(url.pathname);
  if (imageMatch) {
    if (req.method !== 'GET') throw new ChatError(405, 'Unsupported chat action.');
    const image = chats.readImage(workspace, imageMatch[1]);
    res.writeHead(200, {
      'Content-Type': image.mimeType,
      'Content-Length': image.byteSize,
      'Cache-Control': 'private, max-age=86400, immutable',
      'X-Content-Type-Options': 'nosniff',
      'Content-Security-Policy': "default-src 'none'",
    });
    return res.end(image.data);
  }
  if (url.pathname === '/api/chats/queues') {
    if (req.method !== 'GET') throw new ChatError(405, 'Unsupported chat action.');
    return json(200, chats.listQueues(workspace));
  }
  // Conversation imports were retired. Existing history remains readable.
  if (url.pathname === '/api/chats/imports' || url.pathname === '/api/chats/import') {
    throw new ChatError(404, 'Chat not found.');
  }
  const queueMatch = /^\/api\/chats\/([a-f0-9-]+)\/queue$/.exec(url.pathname);
  if (queueMatch && chatID.test(queueMatch[1])) {
    if (req.method === 'GET') return json(200, chats.readQueue(workspace, queueMatch[1]));
    if (req.method !== 'POST') throw new ChatError(405, 'Unsupported chat action.');
    const data = await readJSON(req, maxQueuePayloadBytes, 'Queue payload too large.', 'Invalid queue payload.');
    const rawClient = typeof req.headers['x-kolmogor-client-id'] === 'string' ? req.headers['x-kolmogor-client-id'].trim() : '';
    const clientId = rawClient && /^[A-Za-z0-9._:-]{1,96}$/.test(rawClient) ? rawClient : null;
    return json(200, chats.syncQueue(workspace, queueMatch[1], data, { clientId }));
  }
  const resume = /^\/api\/chats\/([a-f0-9-]+)\/queue\/([a-f0-9-]+)\/resume$/.exec(url.pathname);
  if (req.method === 'POST' && resume && chatID.test(resume[1]) && chatID.test(resume[2]))
    return json(200,chats.resumeQueue(workspace,resume[1],resume[2]));
  const pause = /^\/api\/chats\/([a-f0-9-]+)\/turns\/([a-f0-9-]+)\/pause$/.exec(url.pathname);
  if (req.method === 'POST' && pause && chatID.test(pause[1]) && chatID.test(pause[2])) {
    const rawClient = typeof req.headers['x-kolmogor-client-id'] === 'string' ? req.headers['x-kolmogor-client-id'].trim() : '';
    const clientId = rawClient && /^[A-Za-z0-9._:-]{1,96}$/.test(rawClient) ? rawClient : null;
    return json(200, chats.pause(workspace, pause[1], pause[2], { clientId }));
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
  const data = await readJSON(req, 524_288, 'Message too large.', 'Invalid message.');
  return json(202, chats.send(workspace, id, data?.request, data?.prompt, data?.model, data?.profile, data?.browserMode, primaryGoogleEmail, data?.queue, { imageIds: data?.imageIds }));
}
