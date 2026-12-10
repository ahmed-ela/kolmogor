import { createHash, randomUUID } from 'node:crypto';
import { ChatError, chatID } from './chats.mjs';
import { LiveReply } from './reply-stream.mjs';
import { primaryProfile } from './profiles.mjs';

const maxNameBytes = 256;
const maxInstructionsBytes = 4096;
const maxAvatarBytes = 262_144;
const maxMirrorFieldBytes = 262_144;
const maxMirrorErrorBytes = 2048;
const maxActivityItems = 30;
const maxActivityTitleBytes = 240;
const maxActivityBodyBytes = 2048;
const maxActivityJSONBytes = 24 * 1024;
const maxMirrorPayloadBytes = 512 * 1024;
const maxBackfillPayloadBytes = 4 * 1024 * 1024;
const maxBackfillTurns = 200;
const maxAgentPayloadBytes = 512 * 1024;
const maxRetainedEventsPerOwner = 2000;
const maxSyncConnectionsPerOwner = 8;
const staleMacMirrorMs = 3 * 60_000;

const syncModelID = /^[A-Za-z0-9][A-Za-z0-9._:/@ -]{0,160}$/;
const avatarDataURLPattern = /^data:image\/(?:png|jpeg|webp|gif|svg\+xml);base64,[A-Za-z0-9+/]+=*$/;
const clientIDPattern = /^[A-Za-z0-9._:-]{1,96}$/;

function normalizeUUID(value) {
  if (typeof value !== 'string') return null;
  const trimmed = value.trim().toLowerCase();
  return chatID.test(trimmed) ? trimmed : null;
}

function normalizeClientID(value) {
  if (typeof value !== 'string') return null;
  const trimmed = value.trim();
  return clientIDPattern.test(trimmed) ? trimmed : null;
}

const handoffTitle = '[KOLMOGOR_MODEL_SWITCH_HANDOFF_V1] The user switched models mid-conversa';

function isRuntimeHandoffTitle(value) {
  return typeof value === 'string' && value.replace(/\s+/g, ' ').startsWith(handoffTitle);
}

function rejectRuntimeAgent(...titles) {
  if (titles.some(isRuntimeHandoffTitle)) throw new ChatError(409, 'Internal model switches belong to the existing conversation.');
}

function sanitizeName(value, fallback = null) {
  if (value === undefined || value === null) return fallback;
  if (typeof value !== 'string') throw new ChatError(400, 'Invalid agent name.');
  const trimmed = value.trim();
  if (!trimmed) {
    if (fallback !== null) return fallback;
    throw new ChatError(400, 'Agent name cannot be empty.');
  }
  if (/[\r\n]/.test(trimmed) || Buffer.byteLength(trimmed) > maxNameBytes)
    throw new ChatError(400, 'Agent name must be a single line up to 256 bytes.');
  return trimmed;
}

function sanitizeInstructions(value) {
  if (value === undefined || value === null) return '';
  if (typeof value !== 'string') throw new ChatError(400, 'Invalid agent instructions.');
  const trimmed = value.trim();
  if (Buffer.byteLength(trimmed) > maxInstructionsBytes)
    throw new ChatError(400, 'Agent instructions must be 4096 bytes or fewer.');
  return trimmed;
}

function sanitizeAvatar(value) {
  if (value === undefined) return undefined;
  if (value === null || value === '') return null;
  if (typeof value !== 'string' || Buffer.byteLength(value) > maxAvatarBytes || !avatarDataURLPattern.test(value))
    throw new ChatError(400, 'Invalid agent avatar image.');
  return value;
}

function sanitizeModel(value) {
  if (value === undefined) return undefined;
  if (value === null || value === '') return null;
  if (typeof value !== 'string') throw new ChatError(400, 'Invalid model identifier.');
  const trimmed = value.trim();
  if (!trimmed) return null;
  if (!syncModelID.test(trimmed)) return null;
  return trimmed;
}

function sanitizeTitle(value, fallback = 'New conversation') {
  if (typeof value !== 'string') return fallback;
  const clean = Array.from(value.trim().replace(/\s+/gu, ' ')).slice(0, 120).join('');
  return clean || fallback;
}

function normalizeWorkedForSeconds(value) {
  if (typeof value !== 'number' || !Number.isFinite(value) || value < 0) return null;
  return Math.min(value, 30 * 24 * 60 * 60);
}

function sanitizeActivity(raw) {
  if (!Array.isArray(raw)) return null;
  const out = [];
  let usedBytes = 2;
  const seen = new Set();
  for (const item of raw) {
    if (out.length >= maxActivityItems) break;
    if (!item || typeof item !== 'object' || Array.isArray(item)) continue;
    const kind = item.kind === 'tool' ? 'tool' : item.kind === 'reasoning' ? 'reasoning' : null;
    if (!kind) continue;
    const id = typeof item.id === 'string' && item.id.trim() ? item.id.trim().slice(0, 128) : `${kind}-${out.length}`;
    if (seen.has(id)) continue;
    const title = truncateUTF8(typeof item.title === 'string' ? item.title.trim() : kind === 'reasoning' ? 'Thinking' : 'Tool', maxActivityTitleBytes, '…');
    const body = truncateUTF8(typeof item.body === 'string' ? item.body.trim() : '', maxActivityBodyBytes);
    if (!title && !body) continue;
    const status = typeof item.status === 'string' && ['running', 'succeeded', 'failed', 'pending'].includes(item.status) ? item.status : undefined;
    const entry = { id, kind, title, body, ...(status ? { status } : {}) };
    const encodedSize = Buffer.byteLength(JSON.stringify(entry)) + 1;
    if (usedBytes + encodedSize > maxActivityJSONBytes) break;
    usedBytes += encodedSize;
    seen.add(id);
    out.push(entry);
  }
  return out;
}

function parseActivityJSON(raw) {
  if (typeof raw !== 'string' || !raw) return [];
  try {
    const parsed = JSON.parse(raw);
    return Array.isArray(parsed) ? parsed : [];
  } catch {
    return [];
  }
}

function truncateUTF8(value, maxBytes, suffix = '\n…[truncated]') {
  if (typeof value !== 'string') return '';
  if (Buffer.byteLength(value) <= maxBytes) return value;
  const budget = Math.max(0, maxBytes - Buffer.byteLength(suffix));
  let out = Buffer.from(value, 'utf8').subarray(0, budget).toString('utf8');
  if (out.endsWith('\uFFFD')) out = out.slice(0, -1);
  return out + suffix;
}

function normalizeTimestamp(value, fallback = Date.now()) {
  if (typeof value === 'number' && Number.isFinite(value) && value >= 0) {
    // Accept either seconds or milliseconds epoch cleanly.
    return value > 1e11 ? Math.floor(value) : Math.floor(value * 1000);
  }
  return fallback;
}

async function readJSON(req, limit, tooLarge, invalid) {
  const ct = req.headers['content-type']?.split(';')[0]?.trim().toLowerCase();
  if (ct && ct !== 'application/json') throw new ChatError(415, 'Send JSON.');
  let bytes = 0;
  const chunks = [];
  for await (const chunk of req) {
    if ((bytes += chunk.length) > limit) throw new ChatError(413, tooLarge);
    chunks.push(chunk);
  }
  const raw = Buffer.concat(chunks).toString('utf8').trim();
  if (!raw) return {};
  try {
    const parsed = JSON.parse(raw);
    if (!parsed || typeof parsed !== 'object' || Array.isArray(parsed)) throw Error('object');
    return parsed;
  } catch {
    throw new ChatError(400, invalid);
  }
}

export class AgentSyncHub {
  constructor(db) {
    this.db = db;
    this.subscribers = new Map(); // owner -> Set<{ send, close, token }>
    db.exec(`
      CREATE TABLE IF NOT EXISTS workspace_agent_events (
        seq INTEGER PRIMARY KEY AUTOINCREMENT,
        owner TEXT NOT NULL,
        kind TEXT NOT NULL,
        agent_id TEXT,
        chat_id TEXT,
        request TEXT,
        origin_client_id TEXT,
        payload TEXT NOT NULL,
        created_at INTEGER NOT NULL
      );
      CREATE INDEX IF NOT EXISTS workspace_agent_events_owner_seq
        ON workspace_agent_events(owner, seq);
    `);
  }

  latestSeq(owner) {
    const row = this.db
      .prepare('SELECT COALESCE(MAX(seq), 0) AS seq FROM workspace_agent_events WHERE owner=?')
      .get(owner);
    return Number(row?.seq ?? 0);
  }

  oldestRetainedSeq(owner) {
    const row = this.db
      .prepare('SELECT MIN(seq) AS seq FROM workspace_agent_events WHERE owner=?')
      .get(owner);
    return row?.seq == null ? null : Number(row.seq);
  }

  eventsSince(owner, sinceSeq) {
    const latest = this.latestSeq(owner);
    if (!Number.isSafeInteger(sinceSeq) || sinceSeq < 0) return { resync: false, events: [], syncSeq: latest };
    if (sinceSeq >= latest) return { resync: false, events: [], syncSeq: latest };
    const oldest = this.oldestRetainedSeq(owner);
    if (oldest !== null && sinceSeq > 0 && sinceSeq < oldest - 1) {
      return { resync: true, events: [], syncSeq: latest };
    }
    const rows = this.db
      .prepare(
        `SELECT seq, kind, agent_id AS agentId, chat_id AS chatId, request,
                origin_client_id AS originClientId, payload, created_at AS createdAt
         FROM workspace_agent_events
         WHERE owner=? AND seq>?
         ORDER BY seq ASC
         LIMIT 500`,
      )
      .all(owner, sinceSeq);
    if (rows.length >= 500 && rows.at(-1).seq < latest) {
      return { resync: true, events: [], syncSeq: latest };
    }
    const events = rows.map((row) => ({
      seq: Number(row.seq),
      kind: row.kind,
      agentId: row.agentId ?? null,
      chatId: row.chatId ?? null,
      request: row.request ?? null,
      originClientId: row.originClientId ?? null,
      payload: JSON.parse(row.payload),
      createdAt: Number(row.createdAt),
    }));
    return { resync: false, events, syncSeq: latest };
  }

  publish(owner, kind, { agentId = null, chatId = null, request = null, originClientId = null, payload = {}, persist = true } = {}) {
    const createdAt = Date.now();
    let seq = this.latestSeq(owner);
    if (persist) {
      const info = this.db
        .prepare(
          `INSERT INTO workspace_agent_events(owner, kind, agent_id, chat_id, request, origin_client_id, payload, created_at)
           VALUES(?, ?, ?, ?, ?, ?, ?, ?)`,
        )
        .run(owner, kind, agentId, chatId, request, originClientId, JSON.stringify(payload), createdAt);
      seq = Number(info.lastInsertRowid);
      if (seq % 100 === 0) this.prune(owner);
    }
    const envelope = {
      seq,
      kind,
      agentId,
      chatId,
      request,
      originClientId,
      payload,
      createdAt,
    };
    const subs = this.subscribers.get(owner);
    if (subs) {
      for (const sub of [...subs]) {
        try {
          sub.send(envelope);
        } catch {
          sub.close();
        }
      }
    }
    return seq;
  }

  prune(owner) {
    const cutoff = this.db
      .prepare('SELECT seq FROM workspace_agent_events WHERE owner=? ORDER BY seq DESC LIMIT 1 OFFSET ?')
      .get(owner, maxRetainedEventsPerOwner);
    if (cutoff) {
      this.db.prepare('DELETE FROM workspace_agent_events WHERE owner=? AND seq<=?').run(owner, cutoff.seq);
    }
  }

  addSubscriber(owner, sub) {
    let subs = this.subscribers.get(owner);
    if (!subs) {
      subs = new Set();
      this.subscribers.set(owner, subs);
    }
    if (subs.size >= maxSyncConnectionsPerOwner) return false;
    subs.add(sub);
    return true;
  }

  removeSubscriber(owner, sub) {
    const subs = this.subscribers.get(owner);
    if (!subs) return;
    subs.delete(sub);
    if (!subs.size) this.subscribers.delete(owner);
  }

  disconnectSession(token) {
    if (!token) return;
    for (const subs of this.subscribers.values()) {
      for (const sub of [...subs]) {
        if (sub.token === token) sub.close();
      }
    }
  }

  serveSSE({ owner, req, res, url, authorized, token }) {
    const sinceRaw = url.searchParams.get('since') ?? req.headers['last-event-id'];
    const sinceSeq = sinceRaw !== null && sinceRaw !== undefined && sinceRaw !== '' ? Number(sinceRaw) : null;
    const sub = {
      token,
      send(envelope) {
        if (res.destroyed || res.writableEnded) return;
        if (!authorized()) return sub.close();
        if (res.writableLength > 512 * 1024) return sub.close();
        const idLine = envelope.seq ? 'id: ' + envelope.seq + '\n' : '';
        res.write(idLine + 'event: sync\ndata: ' + JSON.stringify(envelope) + '\n\n');
      },
      close() {
        clearInterval(heartbeat);
        hub.removeSubscriber(owner, sub);
        if (!res.destroyed && !res.writableEnded) res.end();
      },
    };
    const hub = this;
    if (!this.addSubscriber(owner, sub)) {
      res.writeHead(429, { 'Retry-After': '3' });
      res.end();
      return;
    }
    res.setTimeout?.(0);
    res.writeHead(200, {
      'Content-Type': 'text/event-stream; charset=utf-8',
      'Cache-Control': 'private, no-store, no-transform',
      'X-Accel-Buffering': 'no',
    });
    const heartbeat = setInterval(() => {
      if (!authorized() || res.destroyed || res.writableEnded || !res.write(': keepalive\n\n')) {
        sub.close();
      }
    }, 15_000);
    res.once('close', () => {
      clearInterval(heartbeat);
      this.removeSubscriber(owner, sub);
    });
    const syncSeq = this.latestSeq(owner);
    res.write('event: ready\ndata: ' + JSON.stringify({ syncSeq }) + '\n\n');
    if (sinceSeq !== null && Number.isSafeInteger(sinceSeq) && sinceSeq >= 0) {
      const catchup = this.eventsSince(owner, sinceSeq);
      if (catchup.resync) {
        res.write('event: resync\ndata: ' + JSON.stringify({ syncSeq: catchup.syncSeq }) + '\n\n');
      } else {
        for (const ev of catchup.events) sub.send(ev);
      }
    }
  }

  handleUpgrade({ wss, owner, req, socket, head, url, isAuthorized, token }) {
    const subs = this.subscribers.get(owner);
    if (subs && subs.size >= maxSyncConnectionsPerOwner) {
      socket.end('HTTP/1.1 429 Too Many Requests\r\nConnection: close\r\n\r\n');
      return;
    }
    const sinceRaw = url.searchParams.get('since');
    const sinceSeq = sinceRaw !== null && sinceRaw !== '' ? Number(sinceRaw) : null;
    wss.handleUpgrade(req, socket, head, (ws) => {
      const hub = this;
      const sub = {
        token,
        send(envelope) {
          if (ws.readyState !== 1) return;
          if (!isAuthorized()) return sub.close();
          if (ws.bufferedAmount > 512 * 1024) return sub.close();
          ws.send(JSON.stringify({ type: 'event', ...envelope }));
        },
        close() {
          clearInterval(authCheck);
          clearInterval(pingTimer);
          hub.removeSubscriber(owner, sub);
          if (ws.readyState === 0 || ws.readyState === 1) ws.close(1000);
        },
      };
      if (!this.addSubscriber(owner, sub)) {
        ws.close(1013, 'Too many sync connections');
        return;
      }
      const authCheck = setInterval(() => {
        if (!isAuthorized()) sub.close();
      }, 5_000);
      const pingTimer = setInterval(() => {
        if (ws.readyState === 1) {
          try {
            ws.ping();
          } catch {
            sub.close();
          }
        }
      }, 25_000);
      ws.on('error', () => sub.close());
      ws.on('close', () => {
        clearInterval(authCheck);
        clearInterval(pingTimer);
        this.removeSubscriber(owner, sub);
      });
      ws.on('message', (raw) => {
        // Clients may send lightweight ping JSON frames if desired.
        try {
          const msg = JSON.parse(String(raw));
          if (msg?.type === 'ping' && ws.readyState === 1) {
            ws.send(JSON.stringify({ type: 'pong', syncSeq: this.latestSeq(owner) }));
          }
        } catch {
          // Ignore malformed keepalive payloads.
        }
      });
      const syncSeq = this.latestSeq(owner);
      ws.send(JSON.stringify({ type: 'ready', syncSeq }));
      if (sinceSeq !== null && Number.isSafeInteger(sinceSeq) && sinceSeq >= 0) {
        const catchup = this.eventsSince(owner, sinceSeq);
        if (catchup.resync) {
          ws.send(JSON.stringify({ type: 'resync', syncSeq: catchup.syncSeq }));
        } else {
          for (const ev of catchup.events) sub.send(ev);
        }
      }
    });
  }
}

export class WorkspaceAgents {
  constructor(db, chats, hub = new AgentSyncHub(db)) {
    this.db = db;
    this.chats = chats;
    this.hub = hub;
    this.macLiveUpdated = new Map(); // `${owner}:${chatId}` -> timestamp ms

    db.exec(`
      CREATE TABLE IF NOT EXISTS workspace_agents (
        owner TEXT NOT NULL,
        id TEXT NOT NULL,
        name TEXT NOT NULL,
        instructions TEXT NOT NULL DEFAULT '',
        avatar_data_url TEXT,
        active_chat_id TEXT,
        model TEXT,
        deleted INTEGER NOT NULL DEFAULT 0,
        created_at INTEGER NOT NULL,
        updated_at INTEGER NOT NULL,
        PRIMARY KEY (owner, id)
      );
      CREATE INDEX IF NOT EXISTS workspace_agents_activity
        ON workspace_agents(owner, deleted, updated_at DESC);
    `);

    for (const [table, columns] of [
      [
        'workspace_chats',
        [
          ['agent_id', 'TEXT'],
          ['archived', 'INTEGER NOT NULL DEFAULT 0'],
          ['client_alias', 'TEXT'],
          ['created_at', 'INTEGER NOT NULL DEFAULT 0'],
        ],
      ],
      [
        'workspace_turns',
        [
          ['source', "TEXT NOT NULL DEFAULT 'server'"],
          ['updated_at', 'INTEGER NOT NULL DEFAULT 0'],
          ['started_at', 'INTEGER'],
          ['worked_for_seconds', 'REAL'],
          ['activity_json', 'TEXT'],
        ],
      ],
    ]) {
      const existing = new Set(db.prepare(`PRAGMA table_info(${table})`).all().map((row) => row.name));
      for (const [column, type] of columns) {
        if (!existing.has(column)) db.exec(`ALTER TABLE ${table} ADD COLUMN ${column} ${type}`);
      }
    }

    db.exec(`
      CREATE TABLE IF NOT EXISTS workspace_chat_aliases (
        owner TEXT NOT NULL, alias TEXT NOT NULL, chat TEXT NOT NULL,
        PRIMARY KEY(owner,alias), FOREIGN KEY(owner,chat) REFERENCES workspace_chats(owner,id)
      );
      CREATE INDEX IF NOT EXISTS workspace_chat_aliases_chat ON workspace_chat_aliases(owner,chat);
      -- Import only unambiguous legacy bindings. Canonical identifiers always win.
      INSERT OR IGNORE INTO workspace_chat_aliases(owner,alias,chat)
        SELECT c.owner,c.client_alias,MIN(c.id) FROM workspace_chats c
        WHERE c.client_alias IS NOT NULL AND NOT EXISTS (
          SELECT 1 FROM workspace_chats canon WHERE canon.owner=c.owner AND canon.id=c.client_alias)
        GROUP BY c.owner,c.client_alias HAVING COUNT(*)=1;
      CREATE TRIGGER IF NOT EXISTS workspace_chat_reserved_id BEFORE INSERT ON workspace_chats
        WHEN EXISTS(SELECT 1 FROM workspace_chat_aliases WHERE owner=NEW.owner AND alias=NEW.id) BEGIN
          SELECT RAISE(ABORT,'Conversation identifier is already a runtime alias');
        END;
      CREATE TRIGGER IF NOT EXISTS workspace_chat_alias_collision BEFORE INSERT ON workspace_chat_aliases
        WHEN EXISTS(SELECT 1 FROM workspace_chats WHERE owner=NEW.owner AND id=NEW.alias AND id<>NEW.chat) BEGIN
          SELECT RAISE(ABORT,'Runtime alias is already a conversation identifier');
        END;
      CREATE TRIGGER IF NOT EXISTS workspace_chat_alias_insert AFTER INSERT ON workspace_chats
        WHEN NEW.client_alias IS NOT NULL AND NEW.client_alias<>NEW.id BEGIN
          INSERT INTO workspace_chat_aliases(owner,alias,chat) VALUES(NEW.owner,NEW.client_alias,NEW.id);
        END;
      CREATE TRIGGER IF NOT EXISTS workspace_chat_alias_update AFTER UPDATE OF client_alias ON workspace_chats
        WHEN NEW.client_alias IS NOT NULL AND NEW.client_alias<>NEW.id BEGIN
          INSERT INTO workspace_chat_aliases(owner,alias,chat) VALUES(NEW.owner,NEW.client_alias,NEW.id)
            ON CONFLICT(owner,alias) DO UPDATE SET chat=CASE WHEN chat=excluded.chat THEN chat
              ELSE RAISE(ABORT,'Conversation alias already bound') END;
        END;
      CREATE INDEX IF NOT EXISTS workspace_chats_agent
        ON workspace_chats(owner, agent_id, archived, updated DESC);
      CREATE INDEX IF NOT EXISTS workspace_chats_alias
        ON workspace_chats(owner, client_alias)
        WHERE client_alias IS NOT NULL;
    `);

    this.migrateLegacyChats();
    // Older sync clients could reassign a deleted conversation to a synthetic
    // model-handoff agent. Retire only that one-chat placeholder; keep its turns.
    db.exec(`UPDATE workspace_agents AS a SET deleted=1
      WHERE a.deleted=0 AND instr(a.name,'[KOLMOGOR_MODEL_SWITCH_HANDOFF_V1]')=1
        AND a.avatar_data_url IS NULL AND a.instructions=''
        AND EXISTS (SELECT 1 FROM workspace_agents d WHERE d.owner=a.owner AND d.deleted=1
          AND d.active_chat_id=a.active_chat_id AND d.id<>a.id)
        AND (SELECT COUNT(*) FROM workspace_chats c WHERE c.owner=a.owner AND c.agent_id=a.id)=1
        AND EXISTS (SELECT 1 FROM workspace_chats c WHERE c.owner=a.owner AND c.agent_id=a.id AND c.id=a.active_chat_id)
      `);
    this.repairRuntimeImports();
  }

  repairRuntimeImports() {
    // A runtime-only replay may have a fresh UUID on every import. Its generated
    // title, self-bound chat, and lack of a custom profile identify the legacy row.
    const imports = this.db.prepare(`SELECT a.owner,a.id,c.id AS chat,c.client_alias AS alias,a.name
      FROM workspace_agents a JOIN workspace_chats c ON c.owner=a.owner AND c.agent_id=a.id AND c.id=a.id
      WHERE a.deleted=0 AND a.active_chat_id=c.id AND a.avatar_data_url IS NULL AND a.instructions=''
        AND a.name LIKE '[KOLMOGOR_MODEL_SWITCH_HANDOFF_V1]%'
        AND NOT EXISTS(SELECT 1 FROM workspace_chats h WHERE h.owner=a.owner AND h.agent_id=a.id AND h.id<>c.id)`).all();
    this.db.exec('BEGIN IMMEDIATE');
    try {
      for (const row of imports.filter(row => isRuntimeHandoffTitle(row.name))) {
        this.db.prepare('UPDATE workspace_agents SET deleted=1 WHERE owner=? AND id=?').run(row.owner,row.id);
        this.hub.publish(row.owner,'agent_deleted',{agentId:row.id,chatId:row.chat,
          payload:{agentId:row.id,chatIds:[row.chat,row.alias].filter(Boolean),updatedAt:Date.now()}});
      }
      // Old metadata PUTs could promote an empty runtime chat over the actual
      // conversation. Only revert a recorded metadata switch, never Start Fresh.
      const displaced = this.db.prepare(`SELECT a.owner,a.id,a.active_chat_id AS current
        FROM workspace_agents a JOIN workspace_chats c ON c.owner=a.owner AND c.id=a.active_chat_id AND c.agent_id=a.id
        WHERE a.deleted=0 AND c.client_alias IS NULL
          AND NOT EXISTS(SELECT 1 FROM workspace_turns t WHERE t.owner=c.owner AND t.chat=c.id)
          AND EXISTS(SELECT 1 FROM workspace_chats h WHERE h.owner=a.owner AND h.agent_id=a.id AND h.id<>c.id)`).all();
      for (const row of displaced) {
        const events = this.db.prepare(`SELECT kind,json_extract(payload,'$.agent.activeChatId') AS chat
          FROM workspace_agent_events WHERE owner=? AND agent_id=? AND kind IN ('agent_upserted','agent_started_fresh')
          ORDER BY seq DESC`).all(row.owner,row.id);
        if (events[0]?.chat !== row.current) continue;
        const priorIndex = events.findIndex(event => event.chat && event.chat !== row.current);
        if (priorIndex < 1 || events.slice(0,priorIndex).some(event => event.kind === 'agent_started_fresh')) continue;
        const prior = this.resolveChat(row.owner,events[priorIndex].chat);
        if (!prior || prior.agentId !== row.id || !prior.clientAlias) continue;
        this.db.prepare('UPDATE workspace_agents SET active_chat_id=? WHERE owner=? AND id=?').run(prior.id,row.owner,row.id);
        this.db.prepare('UPDATE workspace_chats SET archived=1 WHERE owner=? AND id=?').run(row.owner,row.current);
        const agent = this.buildAgentDTO(row.owner,row.id);
        this.hub.publish(row.owner,'agent_upserted',{agentId:row.id,chatId:prior.id,payload:{agent}});
      }
      this.db.exec('COMMIT');
    } catch (error) {
      this.db.exec('ROLLBACK');
      throw error;
    }
  }

  migrateLegacyChats() {
    const orphans = this.db
      .prepare('SELECT id, owner, title, model, updated FROM workspace_chats WHERE agent_id IS NULL')
      .all();
    if (!orphans.length) return;
    const now = Date.now();
    this.db.exec('BEGIN IMMEDIATE');
    try {
      const insertAgent = this.db.prepare(
        `INSERT OR IGNORE INTO workspace_agents(owner, id, name, instructions, avatar_data_url, active_chat_id, model, deleted, created_at, updated_at)
         VALUES(?, ?, ?, '', NULL, ?, ?, 0, ?, ?)`,
      );
      const linkChat = this.db.prepare(
        'UPDATE workspace_chats SET agent_id=?, created_at=CASE WHEN created_at=0 THEN ? ELSE created_at END WHERE owner=? AND id=? AND agent_id IS NULL',
      );
      for (const chat of orphans) {
        // Order legacy agents deterministically by existing monotonic `updated` counter.
        const ts = now - Math.max(0, 100000 - Number(chat.updated || 0)) * 1000;
        const name = sanitizeTitle(chat.title, 'New agent');
        insertAgent.run(chat.owner, chat.id, name, chat.id, chat.model ?? null, ts, ts);
        linkChat.run(chat.id, ts, chat.owner, chat.id);
      }
      this.db.exec('COMMIT');
    } catch (err) {
      this.db.exec('ROLLBACK');
      throw err;
    }
  }

  chatHooks() {
    return {
      onBeforeDrain: (owner) => {
        this.retireStaleMacMirrors(owner);
      },
      resolveChatId: (owner, rawChatId) => {
        const chatRow = this.resolveChat(owner, rawChatId);
        return chatRow?.id ?? rawChatId;
      },
      onTurnPauseRequested: (owner, chatId, info) => {
        const agentId = this.agentIdForChat(owner, chatId);
        const now = Date.now();
        this.hub.publish(owner, 'turn_pause_requested', {
          agentId,
          chatId,
          request: info.request,
          originClientId: info.clientId ?? null,
          payload: {
            request: info.request,
            source: info.source || 'server',
            pauseRequested: true,
            updatedAt: now,
          },
        });
      },
      getInstructions: (owner, chatId) => {
        const row = this.db
          .prepare(
            `SELECT a.instructions
             FROM workspace_chats c
             JOIN workspace_agents a ON a.owner=c.owner AND a.id=c.agent_id
             WHERE c.owner=? AND c.id=? AND a.deleted=0`,
          )
          .get(owner, chatId);
        return row?.instructions?.trim() || '';
      },
      onChatCreated: (owner, chatId, title, model) => {
        const existing = this.db
          .prepare('SELECT agent_id FROM workspace_chats WHERE owner=? AND id=?')
          .get(owner, chatId);
        if (existing?.agent_id) return;
        const now = Date.now();
        const name = sanitizeTitle(title, 'New agent');
        this.db
          .prepare(
            `INSERT OR IGNORE INTO workspace_agents(owner, id, name, instructions, avatar_data_url, active_chat_id, model, deleted, created_at, updated_at)
             VALUES(?, ?, ?, '', NULL, ?, ?, 0, ?, ?)`,
          )
          .run(owner, chatId, name, chatId, model ?? null, now, now);
        this.db
          .prepare('UPDATE workspace_chats SET agent_id=?, created_at=CASE WHEN created_at=0 THEN ? ELSE created_at END WHERE owner=? AND id=?')
          .run(chatId, now, owner, chatId);
        const agent = this.buildAgentDTO(owner, chatId, { includeTurns: false });
        if (agent) {
          this.hub.publish(owner, 'agent_upserted', {
            agentId: agent.id,
            chatId,
            payload: { agent },
          });
        }
      },
      onTurnStarted: (owner, chatId, info) => {
        const agentId = this.agentIdForChat(owner, chatId);
        const now = Date.now();
        const startedAt = normalizeTimestamp(info.startedAt, now);
        this.db.prepare('UPDATE workspace_turns SET source=?, started_at=coalesce(started_at, ?), updated_at=? WHERE owner=? AND request=?').run(
          info.source || 'server',
          startedAt,
          now,
          owner,
          info.request,
        );
        if (agentId) {
          const turnModel = sanitizeModel(info.model);
          if (turnModel) {
            this.db
              .prepare('UPDATE workspace_agents SET model=?, updated_at=? WHERE owner=? AND id=?')
              .run(turnModel, now, owner, agentId);
          } else {
            this.db
              .prepare('UPDATE workspace_agents SET updated_at=? WHERE owner=? AND id=?')
              .run(now, owner, agentId);
          }
        }
        this.hub.publish(owner, 'turn_started', {
          agentId,
          chatId,
          request: info.request,
          originClientId: info.clientId ?? null,
          payload: {
            seq: info.seq ?? null,
            request: info.request,
            prompt: info.prompt,
            images: Array.isArray(info.images) ? info.images : this.chats.imagesForTurn(owner, info.request),
            model: info.model ?? null,
            requestedModel: info.model ?? null,
            state: 'working',
            source: info.source || 'server',
            startedAt,
            updatedAt: now,
          },
        });
      },
      onTurnDelta: (owner, chatId, info) => {
        const agentId = this.agentIdForChat(owner, chatId);
        this.hub.publish(owner, 'turn_delta', {
          agentId,
          chatId,
          request: info.request,
          originClientId: info.clientId ?? null,
          persist: false,
          payload: {
            request: info.request,
            delta: info.delta ?? '',
            text: info.text ?? '',
            source: info.source || 'server',
            ...(info.startedAt ? { startedAt: info.startedAt } : {}),
            ...(Array.isArray(info.activity) ? { activity: info.activity } : {}),
          },
        });
      },
      onTurnSettled: (owner, chatId, info) => {
        const agentId = this.agentIdForChat(owner, chatId);
        const now = Date.now();
        const worked = normalizeWorkedForSeconds(info.workedForSeconds);
        this.db
          .prepare('UPDATE workspace_turns SET updated_at=?, worked_for_seconds=coalesce(worked_for_seconds, ?) WHERE owner=? AND request=?')
          .run(now, worked, owner, info.request);
        const turnRow = this.db
          .prepare(
            `SELECT seq, request, prompt, reply,
                    CASE WHEN state='interrupted' AND pause_requested=1 AND error IS NULL THEN 'paused' ELSE state END AS state,
                    pause_requested AS pauseRequested, error, requested_model AS requestedModel, model, source,
                    updated_at AS updatedAt, started_at AS startedAt, worked_for_seconds AS workedForSeconds, activity_json AS activityJson
             FROM workspace_turns WHERE owner=? AND chat=? AND request=?`,
          )
          .get(owner, chatId, info.request);
        const finalState = turnRow?.state ?? info.state ?? 'completed';
        const finalSource = turnRow?.source ?? info.source ?? 'server';
        const finalStartedAt = typeof turnRow?.startedAt === 'number' && turnRow.startedAt > 0 ? turnRow.startedAt : normalizeTimestamp(info.startedAt, now);
        const switchedMidTurn = this.chats.modelChangedSince(owner, chatId, finalStartedAt);
        if (agentId) {
          const turnModel = sanitizeModel(info.model);
          if (turnModel && !switchedMidTurn) {
            this.db
              .prepare('UPDATE workspace_agents SET model=?, updated_at=? WHERE owner=? AND id=?')
              .run(turnModel, now, owner, agentId);
          } else {
            this.db
              .prepare('UPDATE workspace_agents SET updated_at=? WHERE owner=? AND id=?')
              .run(now, owner, agentId);
          }
        }
        const finalWorked =
          normalizeWorkedForSeconds(turnRow?.workedForSeconds) ??
          worked ??
          (finalStartedAt ? Math.max(0, (now - finalStartedAt) / 1000) : null);
        const finalActivity = parseActivityJSON(turnRow?.activityJson);
        this.hub.publish(owner, 'turn_settled', {
          agentId,
          chatId,
          request: info.request,
          originClientId: info.clientId ?? null,
          payload: {
            seq: turnRow?.seq ?? info.seq ?? null,
            request: info.request,
            prompt: turnRow?.prompt ?? info.prompt ?? '',
            images: Array.isArray(info.images) ? info.images : this.chats.imagesForTurn(owner, info.request),
            reply: turnRow?.reply ?? info.reply ?? null,
            error: turnRow?.error ?? info.error ?? null,
            state: finalState,
            model: turnRow?.model ?? info.model ?? null,
            requestedModel: turnRow?.requestedModel ?? info.requestedModel ?? null,
            source: finalSource,
            startedAt: finalStartedAt,
            workedForSeconds: finalWorked,
            activity: finalActivity,
            updatedAt: now,
          },
        });
        if (finalSource !== 'mac' && agentId) {
          this.advanceSyncedQueueAfterServerTurn(owner, agentId, chatId, finalState, turnRow?.model ?? turnRow?.requestedModel ?? null);
        }
      },
      onQueueUpdated: (owner, queueKey, queue, meta = {}) => {
        if (meta.suppressBroadcast) return;
        const chatRow = this.resolveChat(owner, meta.canonicalChatId || queueKey);
        const canonicalChatId = chatRow?.id ?? meta.canonicalChatId ?? queueKey;
        const agentId = meta.agentId ?? chatRow?.agentId ?? this.agentIdForChat(owner, canonicalChatId);
        const serverQueueCount = chatRow
          ? Number(
              this.db
                .prepare('SELECT COUNT(*) AS n FROM workspace_prompt_queue WHERE owner=? AND chat=?')
                .get(owner, canonicalChatId)?.n ?? 0,
            )
          : 0;
        this.hub.publish(owner, 'queue_updated', {
          agentId,
          chatId: canonicalChatId,
          originClientId: meta.clientId ?? null,
          payload: {
            agentId,
            chatId: canonicalChatId,
            queueKey,
            paused: Boolean(queue.paused),
            updatedAtMs: Number(queue.updatedAtMs ?? 0),
            items: Array.isArray(queue.items) ? queue.items : [],
            queuedCount: (Array.isArray(queue.items) ? queue.items.length : 0) + serverQueueCount,
          },
        });
      },
      onPromptQueueUpdated: (owner, chatId, meta = {}) => {
        const chatRow = this.resolveChat(owner, chatId);
        const canonicalChatId = chatRow?.id ?? chatId;
        const agentId = chatRow?.agentId ?? this.agentIdForChat(owner, canonicalChatId);
        const syncedQueue = chatRow
          ? this.readSyncedQueueForChat(owner, chatRow)
          : { key: canonicalChatId, ...this.chats.readQueue(owner, canonicalChatId) };
        const serverQueue = this.db
          .prepare('SELECT request, prompt, model FROM workspace_prompt_queue WHERE owner=? AND chat=? ORDER BY position')
          .all(owner, canonicalChatId);
        const heldRow = this.db
          .prepare('SELECT queue_held AS queueHeld FROM workspace_chats WHERE owner=? AND id=?')
          .get(owner, canonicalChatId);
        this.hub.publish(owner, 'queue_updated', {
          agentId,
          chatId: canonicalChatId,
          originClientId: meta.clientId ?? null,
          payload: {
            agentId,
            chatId: canonicalChatId,
            queueKey: syncedQueue.key,
            paused: Boolean(syncedQueue.paused),
            updatedAtMs: Number(syncedQueue.updatedAtMs ?? 0),
            items: syncedQueue.items,
            serverQueue,
            queueHeld: Boolean(heldRow?.queueHeld),
            queuedCount: syncedQueue.items.length + serverQueue.length,
          },
        });
      },
    };
  }

  readSyncedQueueForChat(owner, chatRow) {
    const primaryKey = chatRow.id;
    const aliasKey = chatRow.clientAlias && chatRow.clientAlias !== primaryKey ? chatRow.clientAlias : null;
    const primary = this.chats.readQueue(owner, primaryKey);
    if (!aliasKey) {
      return { key: primaryKey, ...primary };
    }
    const alias = this.chats.readQueue(owner, aliasKey);
    // Prefer whichever key has the fresher queue timestamp; on a tie (e.g. both empty),
    // prefer the active client alias so writes target the thread Mac currently owns.
    if (alias.updatedAtMs > primary.updatedAtMs || (alias.updatedAtMs === primary.updatedAtMs && (alias.items.length > 0 || primary.items.length === 0))) {
      return { key: aliasKey, ...alias };
    }
    return { key: primaryKey, ...primary };
  }

  advanceSyncedQueueAfterServerTurn(owner, agentId, chatId, settledState, fallbackModel = null) {
    try {
      const chatRow = this.resolveChat(owner, chatId);
      if (!chatRow) return;
      const synced = this.readSyncedQueueForChat(owner, chatRow);
      if (!synced.items.length) return;
      if (settledState !== 'completed') {
        if (!synced.paused) {
          this.syncAgentQueue(owner, agentId, chatRow.id, { paused: true, items: synced.items }, 'server-queue-hold');
        }
        return;
      }
      if (synced.paused) return;
      // Do not drain if a server prompt-queue item or another working turn is already active.
      const workingNow = this.db
        .prepare("SELECT 1 FROM workspace_turns WHERE owner=? AND chat=? AND state='working' LIMIT 1")
        .get(owner, chatRow.id);
      if (workingNow) return;
      const pendingServer = this.db
        .prepare('SELECT 1 FROM workspace_prompt_queue WHERE owner=? AND chat=? LIMIT 1')
        .get(owner, chatRow.id);
      if (pendingServer) return;

      const first = synced.items[0];
      if (!first || first.status !== 'queued' || first.deliveryUncertain) {
        this.syncAgentQueue(owner, agentId, chatRow.id, { paused: true, items: synced.items }, 'server-queue-hold');
        return;
      }
      const remaining = synced.items.slice(1);
      this.syncAgentQueue(owner, agentId, chatRow.id, { paused: false, items: remaining }, 'server-queue-drain');
      try {
        const modelToUse = first.model || chatRow.model || fallbackModel || undefined;
        const browserMode = chatRow.browserProfile === 'primary' && chatRow.profile !== 'primary' ? 'primary' : 'model';
        this.chats.send(
          owner,
          chatRow.id,
          randomUUID(),
          first.text,
          modelToUse,
          undefined,
          first.browserMode ?? browserMode,
          undefined,
          true,
          { source: 'phone', clientId: 'server-queue-drain', imageIds: first.imageIds, codexProfile: first.codexProfile },
        );
      } catch (err) {
        const failedFirst = {
          ...first,
          status: 'failed',
          error: truncateUTF8(err?.message || 'Could not start queued message.', 512, '…'),
          deliveryUncertain: false,
        };
        this.syncAgentQueue(
          owner,
          agentId,
          chatRow.id,
          { paused: true, items: [failedFirst, ...remaining] },
          'server-queue-hold',
        );
      }
    } catch {
      // Best-effort queue advancement after server turn settlement.
    }
  }

  agentIdForChat(owner, chatId) {
    return this.resolveChat(owner, chatId)?.agentId ?? null;
  }

  checkChatOwner(chat, agentId) {
    if (chat?.agentId && chat.agentId !== agentId)
      throw new ChatError(409, 'This conversation already belongs to another agent.');
  }

  resolveChat(owner, rawChatId) {
    const id = normalizeUUID(rawChatId);
    if (!id) return null;
    return this.db
      .prepare(
        `SELECT id,agent_id AS agentId,title,model,updated,archived,client_alias AS clientAlias,
                created_at AS createdAt,profile,browser_profile AS browserProfile
           FROM workspace_chats WHERE owner=? AND id=COALESCE(
             (SELECT id FROM workspace_chats WHERE owner=? AND id=?),
             (SELECT chat FROM workspace_chat_aliases WHERE owner=? AND alias=?))`,
      )
      .get(owner, owner, id, owner, id);
  }

  validateHandoffOrigin(owner, payload, agentId, chatId) {
    if (payload.handoffOrigin === undefined) return false;
    const origin = payload.handoffOrigin;
    const parentAgent = normalizeUUID(origin?.agentID);
    const parentChat = normalizeUUID(origin?.chatID);
    if (!parentAgent || !parentChat) throw new ChatError(400, 'Invalid runtime handoff origin.');
    if (parentAgent !== agentId || parentChat !== chatId)
      throw new ChatError(409, 'A runtime handoff must sync to its original conversation.');
    const chat = this.resolveChat(owner, parentChat);
    this.checkChatOwner(chat, parentAgent);
    if (chat && chat.id !== parentChat) throw new ChatError(409, 'A runtime alias cannot be used as a parent conversation.');
    return true;
  }

  nextChatActivity(owner) {
    const row = this.db
      .prepare('SELECT COALESCE(MAX(updated), 0) + 1 AS next FROM workspace_chats WHERE owner=?')
      .get(owner);
    return Number(row?.next ?? 1);
  }

  loadTurns(owner, chatId, limit = 30, before = Number.MAX_SAFE_INTEGER) {
    const rows = this.db
      .prepare(
        `SELECT seq, request, prompt, reply,
                CASE WHEN state='interrupted' AND pause_requested=1 AND error IS NULL THEN 'paused' ELSE state END AS state,
                pause_requested AS pauseRequested, error, requested_model AS requestedModel, model, source,
                updated_at AS updatedAt, started_at AS startedAt, worked_for_seconds AS workedForSeconds, activity_json AS activityJson
         FROM workspace_turns
         WHERE owner=? AND chat=? AND seq<?
         ORDER BY seq DESC
         LIMIT ?`,
      )
      .all(owner, chatId, before, limit + 1);
    const turns = rows.slice(0, limit).reverse();
    const imagesByReq = this.chats.imagesByRequests(owner, turns.map((t) => t.request));
    for (const turn of turns) {
      turn.actions = this.chats.actions.list(owner, chatId, turn.request);
      turn.images = imagesByReq.get(turn.request) ?? [];
      turn.startedAt = typeof turn.startedAt === 'number' && turn.startedAt > 0 ? turn.startedAt : null;
      turn.workedForSeconds = normalizeWorkedForSeconds(turn.workedForSeconds);
      turn.activity = parseActivityJSON(turn.activityJson);
      delete turn.activityJson;
      if (turn.state === 'working') {
        const live = this.chats.live.get(chatId);
        if (live && live.request === turn.request && live.text) {
          turn.liveReply = live.text;
        }
      }
    }
    return {
      turns,
      next: rows.length > limit ? turns[0].seq : null,
    };
  }

  buildAgentDTO(owner, agentId, { includeTurns = false } = {}) {
    const row = this.db
      .prepare(
        `SELECT id, name, instructions, avatar_data_url AS avatarDataUrl, active_chat_id AS activeChatId,
                model, deleted, created_at AS createdAt, updated_at AS updatedAt
         FROM workspace_agents WHERE owner=? AND id=?`,
      )
      .get(owner, agentId);
    if (!row) return null;

    const chats = this.db
      .prepare(
        `SELECT c.id, c.title, c.model, c.updated, c.archived, c.client_alias AS clientAlias, c.created_at AS createdAt,
                (SELECT COUNT(*) FROM workspace_turns t WHERE t.owner=c.owner AND t.chat=c.id) AS turnCount
         FROM workspace_chats c
         WHERE c.owner=? AND c.agent_id=?
         ORDER BY c.updated DESC, c.created_at DESC`,
      )
      .all(owner, agentId);

    const activeRow =
      chats.find((c) => c.id === row.activeChatId) ??
      chats.find((c) => !c.archived) ??
      chats[0] ??
      null;

    let activeChat = null;
    if (activeRow) {
      const latestTurn = this.db
        .prepare(
          `SELECT seq, request, prompt, reply, state, source, updated_at AS updatedAt
           FROM workspace_turns WHERE owner=? AND chat=? ORDER BY seq DESC LIMIT 1`,
        )
        .get(owner, activeRow.id);
      const workingTurn = this.db
        .prepare(
          `SELECT request, source, pause_requested AS pauseRequested, started_at AS startedAt FROM workspace_turns WHERE owner=? AND chat=? AND state='working' ORDER BY seq DESC LIMIT 1`,
        )
        .get(owner, activeRow.id);
      const turnsPage = includeTurns ? this.loadTurns(owner, activeRow.id, 30) : null;
      const syncedQueue = this.readSyncedQueueForChat(owner, activeRow);
      const serverQueueCount = Number(
        this.db
          .prepare('SELECT COUNT(*) AS n FROM workspace_prompt_queue WHERE owner=? AND chat=?')
          .get(owner, activeRow.id)?.n ?? 0,
      );
      activeChat = {
        id: activeRow.id,
        aliasId: activeRow.clientAlias ?? null,
        title: activeRow.title,
        model: activeRow.model ?? row.model ?? null,
        updated: Number(activeRow.updated ?? 0),
        createdAt: Number(activeRow.createdAt ?? row.createdAt),
        turnCount: Number(activeRow.turnCount ?? 0),
        queuedCount: syncedQueue.items.length + serverQueueCount,
        working: Boolean(workingTurn),
        workingRequest: workingTurn?.request ?? null,
        workingSource: workingTurn?.source ?? null,
        workingPauseRequested: Boolean(workingTurn?.pauseRequested),
        workingStartedAt: typeof workingTurn?.startedAt === 'number' && workingTurn.startedAt > 0 ? workingTurn.startedAt : null,
        lastPrompt: latestTurn?.prompt ?? null,
        lastReply: latestTurn?.reply ?? null,
        ...(includeTurns ? { turns: turnsPage.turns, next: turnsPage.next } : {}),
      };
    }

    const history = chats
      .filter((c) => !activeRow || c.id !== activeRow.id)
      .map((c) => ({
        id: c.id,
        aliasId: c.clientAlias ?? null,
        title: c.title,
        model: c.model ?? null,
        updated: Number(c.updated ?? 0),
        createdAt: Number(c.createdAt ?? 0),
        turnCount: Number(c.turnCount ?? 0),
      }));

    return {
      id: row.id,
      name: row.name,
      instructions: row.instructions ?? '',
      avatarDataUrl: row.avatarDataUrl ?? null,
      activeChatId: activeRow?.id ?? (row.deleted ? null : row.activeChatId) ?? null,
      activeChatAlias: activeRow?.clientAlias ?? null,
      model: row.model ?? activeRow?.model ?? null,
      deleted: Boolean(row.deleted),
      createdAt: Number(row.createdAt),
      updatedAt: Number(row.updatedAt),
      activeChat,
      history,
    };
  }

  list(owner, { includeDeleted = false, includeTurns = false, limit = 100 } = {}) {
    if (this.retireStaleMacMirrors(owner) > 0) {
      this.chats.drain(owner);
    }
    const capped = Math.max(1, Math.min(200, Number(limit) || 100));
    const rows = this.db
      .prepare(
        `SELECT id FROM workspace_agents
         WHERE owner=? ${includeDeleted ? '' : 'AND deleted=0'}
         ORDER BY deleted ASC, updated_at DESC
         LIMIT ?`,
      )
      .all(owner, capped);
    const agents = rows.map((r) => this.buildAgentDTO(owner, r.id, { includeTurns })).filter(Boolean);
    return { agents, syncSeq: this.hub.latestSeq(owner) };
  }

  get(owner, rawAgentId) {
    const id = normalizeUUID(rawAgentId);
    if (!id) throw new ChatError(404, 'Agent not found.');
    const agent = this.buildAgentDTO(owner, id, { includeTurns: true });
    if (!agent || agent.deleted) throw new ChatError(404, 'Agent not found.');
    return { agent, syncSeq: this.hub.latestSeq(owner) };
  }

  create(owner, payload, clientId = null) {
    const id = normalizeUUID(payload.id) ?? randomUUID();
    const activeChatId = normalizeUUID(payload.activeChatId) ?? randomUUID();
    if (payload.handoffOrigin !== undefined) throw new ChatError(409, 'Runtime handoffs cannot create agents.');
    const name = sanitizeName(payload.name, 'New agent');
    const instructions = sanitizeInstructions(payload.instructions);
    const avatarDataUrl = sanitizeAvatar(payload.avatarDataUrl) ?? null;
    const model = sanitizeModel(payload.model) ?? null;
    const now = Date.now();
    const profile = typeof payload.profile === 'string' && payload.profile ? payload.profile : primaryProfile;
    this.chats.profiles.namespace(owner, profile);

    this.db.exec('BEGIN IMMEDIATE');
    try {
      const existing = this.db
        .prepare('SELECT id, deleted FROM workspace_agents WHERE owner=? AND id=?')
        .get(owner, id);
      if (existing?.deleted) throw new ChatError(409, 'This agent was deleted.');
      if (existing) {
        this.db.exec('COMMIT');
        const agent = this.buildAgentDTO(owner, id, { includeTurns: true });
        return { created: false, agent, syncSeq: this.hub.latestSeq(owner) };
      }
      const nextAct = this.nextChatActivity(owner);
      const existingChat = this.resolveChat(owner, activeChatId);
      this.checkChatOwner(existingChat, id);
      const canonicalChatId = existingChat ? existingChat.id : activeChatId;
      if (!existingChat) {
        this.db
          .prepare(
            `INSERT INTO workspace_chats(id, owner, title, model, profile, browser_profile, agent_id, archived, created_at, updated)
             VALUES(?, ?, ?, ?, ?, ?, ?, 0, ?, ?)`,
          )
          .run(canonicalChatId, owner, sanitizeTitle(payload.title || name, 'New conversation'), model, profile, profile, id, now, nextAct);
      } else {
        this.db
          .prepare('UPDATE workspace_chats SET agent_id=?, archived=0 WHERE owner=? AND id=?')
          .run(id, owner, canonicalChatId);
      }
      this.db
        .prepare(
          `INSERT INTO workspace_agents(owner, id, name, instructions, avatar_data_url, active_chat_id, model, deleted, created_at, updated_at)
           VALUES(?, ?, ?, ?, ?, ?, ?, 0, ?, ?)
           ON CONFLICT(owner, id) DO UPDATE SET
             name=excluded.name,
             instructions=excluded.instructions,
             avatar_data_url=excluded.avatar_data_url,
             active_chat_id=excluded.active_chat_id,
             model=coalesce(excluded.model, workspace_agents.model),
             deleted=0,
             updated_at=excluded.updated_at`,
        )
        .run(owner, id, name, instructions, avatarDataUrl, canonicalChatId, model, now, now);
      this.db.exec('COMMIT');
    } catch (err) {
      this.db.exec('ROLLBACK');
      throw err;
    }

    const agent = this.buildAgentDTO(owner, id, { includeTurns: true });
    const syncSeq = this.hub.publish(owner, 'agent_upserted', {
      agentId: id,
      chatId: agent.activeChatId,
      originClientId: clientId,
      payload: { agent },
    });
    return { created: true, agent, syncSeq };
  }

  upsert(owner, rawAgentId, payload, clientId = null) {
    const id = normalizeUUID(rawAgentId);
    if (!id) throw new ChatError(400, 'Invalid agent identifier.');
    const now = Date.now();
    const updatedAt = normalizeTimestamp(payload.updatedAt, now);
    const hasName = payload.name !== undefined;
    const hasInstructions = payload.instructions !== undefined;
    const hasAvatar = payload.avatarDataUrl !== undefined;
    const hasModel = payload.model !== undefined;
    const requestedChatId = normalizeUUID(payload.activeChatId);
    const requestedAlias = normalizeUUID(payload.activeChatAlias);

    const existing = this.db
      .prepare('SELECT * FROM workspace_agents WHERE owner=? AND id=?')
      .get(owner, id);

    // Sync is never an explicit restore, regardless of clock skew or force.
    if (existing?.deleted) {
      return {
        agent: this.buildAgentDTO(owner, id, { includeTurns: false }),
        skippedDeleted: true,
        syncSeq: this.hub.latestSeq(owner),
      };
    }

    const handoff = this.validateHandoffOrigin(owner, payload, id, requestedChatId);
    if (handoff && requestedAlias) {
      const bound = this.resolveChat(owner, requestedAlias);
      if (bound && bound.id !== requestedChatId)
        throw new ChatError(409, 'Runtime alias belongs to a different conversation.');
    }
    if (!existing && !handoff) rejectRuntimeAgent(payload.name, payload.title);
    const name = hasName
      ? sanitizeName(payload.name, existing?.name || 'New agent')
      : existing?.name || 'New agent';
    const instructions = hasInstructions
      ? sanitizeInstructions(payload.instructions)
      : existing?.instructions ?? '';
    const avatarDataUrl = hasAvatar ? sanitizeAvatar(payload.avatarDataUrl) : existing?.avatar_data_url ?? null;
    const model = hasModel ? sanitizeModel(payload.model) : existing?.model ?? null;

    let canonicalChatId = existing?.active_chat_id ?? null;
    let changed = !existing;

    this.db.exec('BEGIN IMMEDIATE');
    try {
      if (requestedChatId || requestedAlias) {
        const byID = requestedChatId && this.resolveChat(owner, requestedChatId);
        const byAlias = requestedAlias && this.resolveChat(owner, requestedAlias);
        this.checkChatOwner(byID, id);
        this.checkChatOwner(byAlias, id);
        if (byID && byAlias && byID.id !== byAlias.id)
          throw new ChatError(409, 'These identifiers refer to different conversations.');
        const found = byID || byAlias;
        if (found) {
          canonicalChatId = found.id;
          if (found.agentId !== id) {
            this.db.prepare('UPDATE workspace_chats SET agent_id=?, archived=0 WHERE owner=? AND id=?').run(id, owner, found.id);
            changed = true;
          }
          const aliasCandidate =
            requestedAlias && requestedAlias !== found.id
              ? requestedAlias
              : requestedChatId && requestedChatId !== found.id
                ? requestedChatId
                : null;
          if (aliasCandidate && found.clientAlias !== aliasCandidate) {
            this.db.prepare('UPDATE workspace_chats SET client_alias=? WHERE owner=? AND id=?').run(aliasCandidate, owner, found.id);
          }
        } else {
          canonicalChatId = requestedChatId ?? requestedAlias;
          const nextAct = this.nextChatActivity(owner);
          this.db
            .prepare(
              `INSERT INTO workspace_chats(id, owner, title, model, profile, browser_profile, agent_id, archived, client_alias, created_at, updated)
               VALUES(?, ?, ?, ?, ?, ?, ?, 0, ?, ?, ?)`,
            )
            .run(
              canonicalChatId,
              owner,
              sanitizeTitle(payload.title || name, 'New conversation'),
              model,
              primaryProfile,
              primaryProfile,
              id,
              requestedAlias && requestedAlias !== canonicalChatId ? requestedAlias : null,
              updatedAt,
              nextAct,
            );
          changed = true;
        }
      } else if (!canonicalChatId) {
        canonicalChatId = randomUUID();
        const nextAct = this.nextChatActivity(owner);
        this.db
          .prepare(
            `INSERT INTO workspace_chats(id, owner, title, model, profile, browser_profile, agent_id, archived, created_at, updated)
             VALUES(?, ?, ?, ?, ?, ?, ?, 0, ?, ?)`,
          )
          .run(
            canonicalChatId,
            owner,
            sanitizeTitle(payload.title || name, 'New conversation'),
            model,
            primaryProfile,
            primaryProfile,
            id,
            updatedAt,
            nextAct,
          );
        changed = true;
      }

      if (Array.isArray(payload.history)) {
        for (const item of payload.history.slice(0, 64)) {
          const histId = normalizeUUID(item?.id);
          if (!histId || histId === canonicalChatId) continue;
          const existingHist = this.resolveChat(owner, histId);
          if (existingHist) {
            if (!existingHist.agentId) {
              this.db
                .prepare('UPDATE workspace_chats SET agent_id=?, archived=1 WHERE owner=? AND id=?')
                .run(id, owner, existingHist.id);
            }
          } else {
            this.db
              .prepare(
                `INSERT INTO workspace_chats(id, owner, title, model, profile, browser_profile, agent_id, archived, created_at, updated)
                 VALUES(?, ?, ?, ?, ?, ?, ?, 1, ?, 0)`,
              )
              .run(histId, owner, sanitizeTitle(item?.title, 'Previous conversation'), model, primaryProfile, primaryProfile, id, updatedAt);
          }
        }
      }

      if (!existing) {
        this.db
          .prepare(
            `INSERT INTO workspace_agents(owner, id, name, instructions, avatar_data_url, active_chat_id, model, deleted, created_at, updated_at)
             VALUES(?, ?, ?, ?, ?, ?, ?, 0, ?, ?)`,
          )
          .run(owner, id, name, instructions, avatarDataUrl, canonicalChatId, model, updatedAt, Math.max(updatedAt, now));
      } else {
        const shouldApplyMeta = updatedAt >= Number(existing.updated_at) || payload.force === true;
        const nextName = shouldApplyMeta ? name : existing.name;
        const nextInstructions = shouldApplyMeta ? instructions : (existing.instructions || instructions);
        const nextAvatar = shouldApplyMeta ? avatarDataUrl : (existing.avatar_data_url ?? avatarDataUrl);
        const nextModel = shouldApplyMeta ? model : (existing.model ?? model);
        const nextActive = existing.active_chat_id || canonicalChatId;
        if (
          nextName !== existing.name ||
          nextInstructions !== existing.instructions ||
          nextAvatar !== existing.avatar_data_url ||
          nextModel !== existing.model ||
          nextActive !== existing.active_chat_id ||
          existing.deleted
        ) {
          changed = true;
          this.db
            .prepare(
              `UPDATE workspace_agents
               SET name=?, instructions=?, avatar_data_url=?, active_chat_id=?, model=?, deleted=0, updated_at=?
               WHERE owner=? AND id=?`,
            )
            .run(nextName, nextInstructions, nextAvatar, nextActive, nextModel, Math.max(updatedAt, Number(existing.updated_at), now), owner, id);
        }
        if (shouldApplyMeta && hasModel && nextActive === canonicalChatId && nextModel) {
          const activeRow = this.resolveChat(owner, nextActive);
          if (activeRow && activeRow.model !== nextModel) {
            this.db.prepare('UPDATE workspace_chats SET model=? WHERE owner=? AND id=?').run(nextModel, owner, activeRow.id);
            const workingTurn = this.db
              .prepare("SELECT started_at AS startedAt FROM workspace_turns WHERE owner=? AND chat=? AND state='working' LIMIT 1")
              .get(owner, activeRow.id);
            this.chats.noteModelChanged(
              owner,
              activeRow.id,
              workingTurn?.startedAt ? Math.max(now, Number(workingTurn.startedAt) + 1) : now,
            );
            changed = true;
          }
        }
      }
      this.db.exec('COMMIT');
    } catch (err) {
      this.db.exec('ROLLBACK');
      throw err;
    }

    const agent = this.buildAgentDTO(owner, id, { includeTurns: false });
    const syncSeq = changed
      ? this.hub.publish(owner, 'agent_upserted', {
          agentId: id,
          chatId: agent.activeChatId,
          originClientId: clientId,
          payload: { agent },
        })
      : this.hub.latestSeq(owner);
    return { agent, syncSeq };
  }

  update(owner, rawAgentId, patch, clientId = null) {
    const id = normalizeUUID(rawAgentId);
    if (!id) throw new ChatError(404, 'Agent not found.');
    const existing = this.db
      .prepare('SELECT * FROM workspace_agents WHERE owner=? AND id=? AND deleted=0')
      .get(owner, id);
    if (!existing) throw new ChatError(404, 'Agent not found.');
    const name = patch.name !== undefined ? sanitizeName(patch.name) : existing.name;
    const instructions = patch.instructions !== undefined ? sanitizeInstructions(patch.instructions) : existing.instructions;
    const avatarDataUrl = patch.avatarDataUrl !== undefined ? sanitizeAvatar(patch.avatarDataUrl) : existing.avatar_data_url;
    const model = patch.model !== undefined ? sanitizeModel(patch.model) : existing.model;
    this.chats.validateCodexProfile(owner, patch.codexProfile, patch.model);
    if (patch.codexProfile !== undefined && (!patch.chatId || patch.chatId !== existing.active_chat_id))
      throw new ChatError(409, 'Open the active conversation to change its account.');
    const now = Date.now();
    this.db
      .prepare(
        'UPDATE workspace_agents SET name=?, instructions=?, avatar_data_url=?, model=?, updated_at=? WHERE owner=? AND id=?',
      )
      .run(name, instructions, avatarDataUrl, model, now, owner, id);
    if (patch.model !== undefined) {
      const targetChat =
        (patch.chatId ? this.resolveChat(owner, patch.chatId) : null) ||
        (existing.active_chat_id ? this.resolveChat(owner, existing.active_chat_id) : null);
      if (targetChat && (!targetChat.agentId || targetChat.agentId === id)) {
        this.db.prepare('UPDATE workspace_chats SET model=?,codex_profile=COALESCE(?,codex_profile) WHERE owner=? AND id=?')
          .run(model, patch.codexProfile ?? null, owner, targetChat.id);
        const workingTurn = this.db
          .prepare("SELECT started_at AS startedAt FROM workspace_turns WHERE owner=? AND chat=? AND state='working' LIMIT 1")
          .get(owner, targetChat.id);
        this.chats.noteModelChanged(
          owner,
          targetChat.id,
          workingTurn?.startedAt ? Math.max(now, Number(workingTurn.startedAt) + 1) : now,
        );
      }
    }
    const agent = this.buildAgentDTO(owner, id, { includeTurns: false });
    const syncSeq = this.hub.publish(owner, 'agent_upserted', {
      agentId: id,
      chatId: agent.activeChatId,
      originClientId: clientId,
      payload: { agent },
    });
    return { agent, syncSeq };
  }

  startFresh(owner, rawAgentId, payload = {}, clientId = null) {
    const id = normalizeUUID(rawAgentId);
    if (!id) throw new ChatError(404, 'Agent not found.');
    const existing = this.db
      .prepare('SELECT * FROM workspace_agents WHERE owner=? AND id=? AND deleted=0')
      .get(owner, id);
    if (!existing) throw new ChatError(404, 'Agent not found.');
    const previousChatId = existing.active_chat_id;
    const newChatId = normalizeUUID(payload.newChatId) ?? randomUUID();
    if (previousChatId && newChatId === previousChatId) {
      throw new ChatError(400, 'New conversation identifier must differ from the current one.');
    }
    const now = Date.now();
    const model = sanitizeModel(payload.model) ?? existing.model ?? null;
    const title = sanitizeTitle(payload.title || existing.name, 'New conversation');
    const profile = typeof payload.profile === 'string' && payload.profile ? payload.profile : primaryProfile;
    this.chats.profiles.namespace(owner, profile);

    this.db.exec('BEGIN IMMEDIATE');
    try {
      if (previousChatId) {
        const working = this.db
          .prepare("SELECT 1 FROM workspace_turns WHERE owner=? AND chat=? AND state='working'")
          .get(owner, previousChatId);
        if (working && !payload.force) {
          throw new ChatError(409, 'Wait for the current reply to finish before starting fresh.');
        }
        this.db
          .prepare('UPDATE workspace_chats SET archived=1 WHERE owner=? AND id=?')
          .run(owner, previousChatId);
      }
      const existingNew = this.resolveChat(owner, newChatId);
      this.checkChatOwner(existingNew, id);
      const canonicalNewId = existingNew ? existingNew.id : newChatId;
      const nextAct = this.nextChatActivity(owner);
      if (!existingNew) {
        this.db
          .prepare(
            `INSERT INTO workspace_chats(id, owner, title, model, profile, browser_profile, agent_id, archived, created_at, updated)
             VALUES(?, ?, ?, ?, ?, ?, ?, 0, ?, ?)`,
          )
          .run(canonicalNewId, owner, title, model, profile, profile, id, now, nextAct);
      } else {
        this.db
          .prepare('UPDATE workspace_chats SET agent_id=?, archived=0, updated=? WHERE owner=? AND id=?')
          .run(id, nextAct, owner, canonicalNewId);
      }
      this.db
        .prepare('UPDATE workspace_agents SET active_chat_id=?, updated_at=? WHERE owner=? AND id=?')
        .run(canonicalNewId, now, owner, id);
      this.db.exec('COMMIT');
    } catch (err) {
      this.db.exec('ROLLBACK');
      throw err;
    }

    const agent = this.buildAgentDTO(owner, id, { includeTurns: true });
    const syncSeq = this.hub.publish(owner, 'agent_started_fresh', {
      agentId: id,
      chatId: agent.activeChatId,
      originClientId: clientId,
      payload: {
        agent,
        previousChatId,
        activeChatId: agent.activeChatId,
      },
    });
    return { agent, previousChatId, activeChatId: agent.activeChatId, syncSeq };
  }

  delete(owner, rawAgentId, clientId = null) {
    const id = normalizeUUID(rawAgentId);
    if (!id) throw new ChatError(404, 'Agent not found.');
    const existing = this.db
      .prepare('SELECT id, deleted FROM workspace_agents WHERE owner=? AND id=?')
      .get(owner, id);
    if (!existing) throw new ChatError(404, 'Agent not found.');
    const chatRows = this.db
      .prepare('SELECT id, client_alias AS alias FROM workspace_chats WHERE owner=? AND agent_id=?')
      .all(owner, id);
    const aliases = this.db.prepare(`SELECT a.alias FROM workspace_chat_aliases a JOIN workspace_chats c
      ON c.owner=a.owner AND c.id=a.chat WHERE c.owner=? AND c.agent_id=?`).all(owner,id);
    const chatIds = [...new Set([...chatRows.map(row => row.id), ...aliases.map(row => row.alias)])];
    const now = Date.now();
    this.db.exec('BEGIN IMMEDIATE');
    try {
      this.db
        .prepare('UPDATE workspace_agents SET deleted=1, updated_at=? WHERE owner=? AND id=?')
        .run(now, owner, id);
      for (const r of chatRows) {
        this.db.prepare('DELETE FROM workspace_prompt_queue WHERE owner=? AND chat=?').run(owner, r.id);
        this.db.prepare('DELETE FROM workspace_queued_prompts WHERE owner=? AND chat=?').run(owner, r.id);
        const live = this.chats.live.get(r.id);
        if (live?.controller) live.controller.abort();
      }
      this.db.exec('COMMIT');
    } catch (err) {
      this.db.exec('ROLLBACK');
      throw err;
    }
    const syncSeq = this.hub.publish(owner, 'agent_deleted', {
      agentId: id,
      chatId: chatRows[0]?.id ?? null,
      originClientId: clientId,
      payload: { agentId: id, chatIds, updatedAt: now },
    });
    return { deleted: true, agentId: id, chatIds, syncSeq };
  }

  rebindChat(owner, rawAgentId, rawChatId, rawAliasId) {
    const agentId = normalizeUUID(rawAgentId);
    const chatId = normalizeUUID(rawChatId);
    const aliasId = normalizeUUID(rawAliasId);
    if (!agentId || !chatId || !aliasId) throw new ChatError(400, 'Invalid chat binding.');
    const chat = this.resolveChat(owner, chatId);
    if (!chat) throw new ChatError(404, 'Chat not found.');
    this.checkChatOwner(chat, agentId);
    const alias = this.resolveChat(owner, aliasId);
    if (alias && alias.id !== chat.id) throw new ChatError(409, 'This identifier belongs to another conversation.');
    if (chat.id !== aliasId) {
      this.db
        .prepare('UPDATE workspace_chats SET client_alias=? WHERE owner=? AND id=?')
        .run(aliasId, owner, chat.id);
    }
    return { chatId: chat.id, aliasId };
  }

  readConversation(owner, rawAgentId, rawChatId, before = Number.MAX_SAFE_INTEGER) {
    const agentId = normalizeUUID(rawAgentId);
    if (!agentId) throw new ChatError(404, 'Agent not found.');
    const agent = this.buildAgentDTO(owner, agentId, { includeTurns: false });
    if (!agent || agent.deleted) throw new ChatError(404, 'Agent not found.');
    const chat = this.resolveChat(owner, rawChatId);
    if (!chat || (chat.agentId && chat.agentId !== agentId)) throw new ChatError(404, 'Conversation not found.');
    if (this.retireStaleMacMirrors(owner, chat.id) > 0) {
      this.chats.drain(owner);
    }
    const page = this.chats.read(owner, chat.id, before);
    const syncedQueue = this.readSyncedQueueForChat(owner, chat);
    return {
      agent,
      chat: {
        ...page,
        agentId,
        archived: Boolean(chat.archived),
        syncedQueue,
      },
      syncSeq: this.hub.latestSeq(owner),
    };
  }

  readAgentQueue(owner, rawAgentId, rawChatId) {
    const agentId = normalizeUUID(rawAgentId);
    if (!agentId) throw new ChatError(404, 'Agent not found.');
    const chat = this.resolveChat(owner, rawChatId);
    if (!chat || (chat.agentId && chat.agentId !== agentId)) throw new ChatError(404, 'Conversation not found.');
    const syncedQueue = this.readSyncedQueueForChat(owner, chat);
    const serverQueue = this.db
      .prepare('SELECT request, prompt, model FROM workspace_prompt_queue WHERE owner=? AND chat=? ORDER BY position')
      .all(owner, chat.id);
    const heldRow = this.db
      .prepare('SELECT queue_held AS queueHeld FROM workspace_chats WHERE owner=? AND id=?')
      .get(owner, chat.id);
    return {
      agentId,
      chatId: chat.id,
      syncedQueue,
      queue: serverQueue,
      queueHeld: Boolean(heldRow?.queueHeld),
      syncSeq: this.hub.latestSeq(owner),
    };
  }

  syncAgentQueue(owner, rawAgentId, rawChatId, payload, clientId = null) {
    const agentId = normalizeUUID(rawAgentId);
    if (!agentId) throw new ChatError(404, 'Agent not found.');
    const agent = this.db
      .prepare('SELECT id, deleted FROM workspace_agents WHERE owner=? AND id=?')
      .get(owner, agentId);
    if (!agent || agent.deleted) throw new ChatError(404, 'Agent not found.');
    const chat = this.resolveChat(owner, rawChatId);
    if (!chat || (chat.agentId && chat.agentId !== agentId)) throw new ChatError(404, 'Conversation not found.');
    const current = this.readSyncedQueueForChat(owner, chat);
    const targetKey = chat.clientAlias || chat.id;
    const otherKey = targetKey === chat.id ? null : chat.id;
    const requestedTs =
      typeof payload?.updatedAtMs === 'number' && Number.isSafeInteger(payload.updatedAtMs) && payload.updatedAtMs >= 0
        ? payload.updatedAtMs
        : null;
    const updatedAtMs = requestedTs ?? Math.max(Date.now(), current.updatedAtMs + 1);
    const result = this.chats.syncQueue(
      owner,
      targetKey,
      {
        paused: Boolean(payload?.paused),
        updatedAtMs,
        items: Array.isArray(payload?.items) ? payload.items : [],
      },
      { clientId, agentId, canonicalChatId: chat.id },
    );
    if (result.applied && otherKey) {
      const other = this.chats.readQueue(owner, otherKey);
      if (other.items.length > 0 || other.updatedAtMs < updatedAtMs) {
        this.chats.syncQueue(
          owner,
          otherKey,
          { paused: false, updatedAtMs, items: [] },
          { clientId, agentId, canonicalChatId: chat.id, suppressBroadcast: true },
        );
      }
    }
    return {
      agentId,
      chatId: chat.id,
      syncedQueue: { key: targetKey, paused: result.paused, updatedAtMs: result.updatedAtMs, items: result.items },
      applied: result.applied,
      syncSeq: this.hub.latestSeq(owner),
    };
  }

  removeServerQueuedPrompt(owner, rawAgentId, rawChatId, rawRequest, clientId = null) {
    const agentId = normalizeUUID(rawAgentId);
    const request = normalizeUUID(rawRequest);
    if (!agentId || !request) throw new ChatError(404, 'Queued message not found.');
    const chat = this.resolveChat(owner, rawChatId);
    if (!chat || (chat.agentId && chat.agentId !== agentId)) throw new ChatError(404, 'Conversation not found.');
    const result = this.chats.removePromptQueueItem(owner, chat.id, request);
    return {
      agentId,
      chatId: chat.id,
      ...result,
      syncSeq: this.hub.latestSeq(owner),
    };
  }

  sendMessage(owner, rawAgentId, payload, primaryGoogleEmail, clientId = null) {
    const agentId = normalizeUUID(rawAgentId);
    if (!agentId) throw new ChatError(404, 'Agent not found.');
    const existing = this.db
      .prepare('SELECT id, name, active_chat_id AS activeChatId, model, deleted FROM workspace_agents WHERE owner=? AND id=?')
      .get(owner, agentId);
    if (!existing || existing.deleted) throw new ChatError(404, 'Agent not found.');
    let chatId = existing.activeChatId;
    if (!chatId || !this.resolveChat(owner, chatId)) {
      chatId = randomUUID();
      const now = Date.now();
      const nextAct = this.nextChatActivity(owner);
      const initialProfile = typeof payload?.profile === 'string' && payload.profile ? payload.profile : primaryProfile;
      this.chats.profiles.namespace(owner, initialProfile);
      this.db
        .prepare(
          `INSERT INTO workspace_chats(id, owner, title, model, profile, browser_profile, agent_id, archived, created_at, updated)
           VALUES(?, ?, ?, ?, ?, ?, ?, 0, ?, ?)`,
        )
        .run(chatId, owner, sanitizeTitle(payload?.prompt, existing.name), existing.model ?? null, initialProfile, initialProfile, agentId, now, nextAct);
      this.db
        .prepare('UPDATE workspace_agents SET active_chat_id=?, updated_at=? WHERE owner=? AND id=?')
        .run(chatId, now, owner, agentId);
    }
    // If the active chat had an empty/placeholder title and 0 turns, title it from the first prompt.
    const turnCount = this.db
      .prepare('SELECT COUNT(*) AS n FROM workspace_turns WHERE owner=? AND chat=?')
      .get(owner, chatId).n;
    if (turnCount === 0) {
      const promptText = typeof payload?.prompt === 'string' ? payload.prompt.trim() : '';
      const imgCount = Array.isArray(payload?.imageIds) ? payload.imageIds.length : 0;
      if (promptText || imgCount > 0) {
        const chatTitle = promptText
          ? sanitizeTitle(promptText, existing.name)
          : (imgCount === 1 ? 'Image' : `${imgCount} images`);
        this.db.prepare('UPDATE workspace_chats SET title=? WHERE owner=? AND id=?').run(chatTitle, owner, chatId);
      }
    }
    // If a stale Mac-mirrored working turn was abandoned > 3 minutes ago, retire it before queuing/sending.
    this.retireStaleMacMirror(owner, chatId);
    const result = this.chats.send(
      owner,
      chatId,
      payload?.request,
      payload?.prompt,
      payload?.model,
      payload?.profile,
      payload?.browserMode,
      primaryGoogleEmail,
      payload?.queue ?? true,
      { source: payload?.source === 'phone' ? 'phone' : 'server', clientId, imageIds: payload?.imageIds, codexProfile: payload?.codexProfile },
    );
    return { ...result, agentId };
  }

  retireStaleMacMirrors(owner, chatId = null) {
    const rows = chatId
      ? this.db
          .prepare(
            `SELECT seq, chat, request, prompt, reply, model, requested_model AS requestedModel,
                    started_at AS startedAt, updated_at AS updatedAt, activity_json AS activityJson
             FROM workspace_turns
             WHERE owner=? AND chat=? AND state='working' AND source='mac'`,
          )
          .all(owner, chatId)
      : this.db
          .prepare(
            `SELECT seq, chat, request, prompt, reply, model, requested_model AS requestedModel,
                    started_at AS startedAt, updated_at AS updatedAt, activity_json AS activityJson
             FROM workspace_turns
             WHERE owner=? AND state='working' AND source='mac'`,
          )
          .all(owner);
    const now = Date.now();
    let retired = 0;
    for (const working of rows) {
      const key = owner + ':' + working.chat;
      const lastSeen = Math.max(Number(working.updatedAt || 0), this.macLiveUpdated.get(key) || 0);
      if (now - lastSeen < staleMacMirrorMs) continue;
      const live = this.chats.live.get(working.chat);
      const partial = live?.request === working.request && live.text ? live.text : null;
      const startedAt = typeof working.startedAt === 'number' && working.startedAt > 0 ? working.startedAt : null;
      const workedForSeconds = startedAt ? Math.max(0, (now - startedAt) / 1000) : null;
      const info = this.db
        .prepare("UPDATE workspace_turns SET state='interrupted', reply=coalesce(?, reply), error='Mac disconnected before finishing this reply.', worked_for_seconds=coalesce(worked_for_seconds, ?), updated_at=? WHERE owner=? AND chat=? AND request=? AND state='working' AND source='mac'")
        .run(partial, workedForSeconds, now, owner, working.chat, working.request);
      if (live?.request === working.request) {
        this.chats.live.delete(working.chat);
        live.finish();
      }
      this.macLiveUpdated.delete(key);
      if (info.changes > 0) {
        retired++;
        const agentId = this.agentIdForChat(owner, working.chat);
        this.hub.publish(owner, 'turn_settled', {
          agentId,
          chatId: working.chat,
          request: working.request,
          payload: {
            seq: Number(working.seq),
            request: working.request,
            prompt: working.prompt,
            images: this.chats.imagesForTurn(owner, working.request),
            reply: partial ?? working.reply ?? null,
            error: 'Mac disconnected before finishing this reply.',
            state: 'interrupted',
            model: working.model ?? null,
            requestedModel: working.requestedModel ?? null,
            source: 'mac',
            startedAt,
            workedForSeconds,
            activity: parseActivityJSON(working.activityJson),
            updatedAt: now,
          },
        });
      }
    }
    return retired;
  }

  retireStaleMacMirror(owner, chatId) {
    return this.retireStaleMacMirrors(owner, chatId);
  }

  mirrorTurnStart(owner, rawAgentId, rawChatId, payload, clientId = null) {
    const agentId = normalizeUUID(rawAgentId);
    const chatInput = normalizeUUID(rawChatId);
    const request = normalizeUUID(payload?.request);
    if (!agentId || !chatInput || !request) throw new ChatError(400, 'Invalid mirror turn identifiers.');
    const rawImageIds = Array.isArray(payload.imageIds)
      ? payload.imageIds.map((id) => normalizeUUID(id)).filter(Boolean).slice(0, 4)
      : [];
    const hasImages = rawImageIds.length > 0;
    const rawPrompt = typeof payload.prompt === 'string' ? payload.prompt : '';
    if (typeof payload.prompt !== 'string' || (!rawPrompt.trim() && !hasImages) || Buffer.byteLength(rawPrompt) > maxMirrorFieldBytes)
      throw new ChatError(400, 'Invalid mirrored prompt.');
    const state = payload.state ?? 'working';
    if (!['working', 'completed', 'failed', 'interrupted'].includes(state))
      throw new ChatError(400, 'Invalid mirrored turn state.');
    const reply =
      payload.reply === undefined || payload.reply === null
        ? null
        : typeof payload.reply === 'string' && Buffer.byteLength(payload.reply) <= maxMirrorFieldBytes
          ? payload.reply
          : (() => { throw new ChatError(400, 'Invalid mirrored reply.'); })();
    const errorText =
      payload.error === undefined || payload.error === null
        ? null
        : typeof payload.error === 'string' && Buffer.byteLength(payload.error) <= maxMirrorErrorBytes
          ? payload.error
          : (() => { throw new ChatError(400, 'Invalid mirrored error.'); })();
    const model = sanitizeModel(payload.model) ?? null;
    const source = payload.source === 'phone' ? 'phone' : 'mac';
    const now = Date.now();
    const updatedAt = normalizeTimestamp(payload.updatedAt, now);
    const startedAt = normalizeTimestamp(payload.startedAt, updatedAt);
    const workedForSeconds = normalizeWorkedForSeconds(payload.workedForSeconds);
    const activity = sanitizeActivity(payload.activity);
    const activityJson = activity ? JSON.stringify(activity) : null;

    // Ensure agent + chat exist so mirroring works even on first message before explicit upsert completes.
    let agentRow = this.db.prepare('SELECT id, deleted, active_chat_id FROM workspace_agents WHERE owner=? AND id=?').get(owner, agentId);
    const handoff = this.validateHandoffOrigin(owner, payload, agentId, chatInput);
    if (!agentRow && !handoff) rejectRuntimeAgent(payload.agentName, payload.title, payload.prompt);
    if (agentRow?.deleted) throw new ChatError(404, 'Agent was deleted.');
    let chatRow = this.resolveChat(owner, chatInput);
    this.checkChatOwner(chatRow, agentId);
    const canonicalChatId = chatRow ? chatRow.id : chatInput;
    const promptTitle = sanitizeTitle(payload.title || payload.prompt, 'New conversation');
    const fingerprint = createHash('sha256')
      .update(JSON.stringify(['mirror', agentId, canonicalChatId, request]))
      .digest('hex');

    let seq = null;
    let wasCreated = false;
    this.db.exec('BEGIN IMMEDIATE');
    try {
      if (!chatRow) {
        const nextAct = this.nextChatActivity(owner);
        this.db
          .prepare(
            `INSERT INTO workspace_chats(id, owner, title, model, profile, browser_profile, agent_id, archived, created_at, updated)
             VALUES(?, ?, ?, ?, ?, ?, ?, 0, ?, ?)`,
          )
          .run(canonicalChatId, owner, promptTitle, model, primaryProfile, primaryProfile, agentId, updatedAt, nextAct);
      } else {
        const nextAct = this.nextChatActivity(owner);
        const turnCount = this.db
          .prepare('SELECT COUNT(*) AS n FROM workspace_turns WHERE owner=? AND chat=?')
          .get(owner, canonicalChatId).n;
        this.db
          .prepare(
            `UPDATE workspace_chats
             SET agent_id=coalesce(agent_id, ?),
                 title=CASE WHEN ?=0 AND (title='' OR title='New conversation' OR title='Untitled task' OR title='New agent') THEN ? ELSE title END,
                 provider_thread=NULL,
                 thread_provider=NULL,
                 updated=?
             WHERE owner=? AND id=?`,
          )
          .run(agentId, turnCount, promptTitle, nextAct, owner, canonicalChatId);
      }
      if (!agentRow) {
        this.db
          .prepare(
            `INSERT INTO workspace_agents(owner, id, name, instructions, avatar_data_url, active_chat_id, model, deleted, created_at, updated_at)
             VALUES(?, ?, ?, ?, NULL, ?, ?, 0, ?, ?)`,
          )
          .run(owner, agentId, sanitizeName(payload.agentName, promptTitle), sanitizeInstructions(payload.instructions), canonicalChatId, model, updatedAt, now);
      } else {
        this.db
          .prepare('UPDATE workspace_agents SET updated_at=? WHERE owner=? AND id=?')
          .run(now, owner, agentId);
      }

      // If another Mac-mirrored working turn is lingering on this chat, interrupt it cleanly so chat_inflight stays valid.
      if (state === 'working') {
        const existingWorking = this.db
          .prepare("SELECT request, source FROM workspace_turns WHERE owner=? AND chat=? AND state='working'")
          .get(owner, canonicalChatId);
        if (existingWorking && existingWorking.request !== request) {
          if (existingWorking.source === 'mac') {
            this.db
              .prepare("UPDATE workspace_turns SET state='interrupted', error='Superseded by a newer turn from Mac.', updated_at=? WHERE owner=? AND chat=? AND request=? AND state='working'")
              .run(now, owner, canonicalChatId, existingWorking.request);
            const oldLive = this.chats.live.get(canonicalChatId);
            if (oldLive?.request === existingWorking.request) {
              this.chats.live.delete(canonicalChatId);
              oldLive.finish();
            }
          } else {
            throw new ChatError(409, 'A server reply is already in progress on this conversation.');
          }
        }
      }

      const existingTurn = this.db
        .prepare('SELECT seq, state FROM workspace_turns WHERE owner=? AND request=?')
        .get(owner, request);
      if (!existingTurn) {
        const info = this.db
          .prepare(
            `INSERT INTO workspace_turns(owner, chat, request, fingerprint, prompt, reply, error, state, requested_model, model, browser_profile, source, updated_at, started_at, worked_for_seconds, activity_json)
             VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`,
          )
          .run(owner, canonicalChatId, request, fingerprint, payload.prompt, reply, errorText, state, model, model, primaryProfile, source, now, startedAt, workedForSeconds, activityJson);
        seq = Number(info.lastInsertRowid);
        wasCreated = true;
      } else {
        seq = Number(existingTurn.seq);
        this.db
          .prepare(
            `UPDATE workspace_turns
             SET reply=coalesce(?, reply), error=?, state=?, model=coalesce(?, model),
                 started_at=coalesce(started_at, ?),
                 worked_for_seconds=coalesce(?, worked_for_seconds),
                 activity_json=coalesce(?, activity_json),
                 updated_at=?
             WHERE owner=? AND request=?`,
          )
          .run(reply, errorText, state, model, startedAt, workedForSeconds, activityJson, now, owner, request);
      }
      if (hasImages) {
        this.chats.attachUploadedImages(owner, canonicalChatId, request, rawImageIds);
      }
      this.db.exec('COMMIT');
    } catch (err) {
      this.db.exec('ROLLBACK');
      throw err;
    }

    const turnImages = this.chats.imagesForTurn(owner, request);
    const key = owner + ':' + canonicalChatId;
    if (state === 'working') {
      this.macLiveUpdated.set(key, now);
      let live = this.chats.live.get(canonicalChatId);
      if (!live || live.request !== request) {
        live = new LiveReply();
        live.request = request;
        this.chats.live.set(canonicalChatId, live);
      }
      if (reply && reply.length > live.text.length && reply.startsWith(live.text)) {
        try { live.append(reply.slice(live.text.length)); } catch { /* bounded preview */ }
      }
      const syncSeq = this.hub.publish(owner, 'turn_started', {
        agentId,
        chatId: canonicalChatId,
        request,
        originClientId: clientId,
        payload: {
          seq,
          request,
          prompt: payload.prompt,
          ...(turnImages.length ? { images: turnImages } : {}),
          reply,
          model,
          requestedModel: model,
          state: 'working',
          source,
          startedAt,
          ...(activity ? { activity } : {}),
          updatedAt: now,
        },
      });
      return { ok: true, created: wasCreated, agentId, chatId: canonicalChatId, request, seq, syncSeq };
    }

    // Terminal state right away
    this.macLiveUpdated.delete(key);
    const live = this.chats.live.get(canonicalChatId);
    if (live?.request === request) {
      this.chats.live.delete(canonicalChatId);
      live.finish();
    }
    const syncSeq = this.hub.publish(owner, 'turn_settled', {
      agentId,
      chatId: canonicalChatId,
      request,
      originClientId: clientId,
      payload: {
        seq,
        request,
        prompt: payload.prompt,
        ...(turnImages.length ? { images: turnImages } : {}),
        reply,
        error: errorText,
        state,
        model,
        requestedModel: model,
        source,
        startedAt,
        workedForSeconds,
        activity: activity ?? [],
        updatedAt: now,
      },
    });
    this.chats.drain(owner);
    return { ok: true, created: wasCreated, agentId, chatId: canonicalChatId, request, seq, syncSeq };
  }

  mirrorTurnUpdate(owner, rawAgentId, rawChatId, rawRequest, payload, clientId = null) {
    const agentId = normalizeUUID(rawAgentId);
    const chatInput = normalizeUUID(rawChatId);
    const request = normalizeUUID(rawRequest);
    if (!agentId || !chatInput || !request) throw new ChatError(400, 'Invalid mirror update identifiers.');
    const chatRow = this.resolveChat(owner, chatInput);
    const canonicalChatId = chatRow ? chatRow.id : chatInput;
    const turn = this.db
      .prepare('SELECT seq, chat, prompt, reply, error, state, pause_requested AS pauseRequested, model, requested_model AS requestedModel, source, started_at AS startedAt, worked_for_seconds AS workedForSeconds, activity_json AS activityJson FROM workspace_turns WHERE owner=? AND chat=? AND request=?')
      .get(owner, canonicalChatId, request);
    if (!turn) throw new ChatError(404, 'Mirrored turn not found.');

    const state = payload.state ?? turn.state;
    if (!['working', 'completed', 'failed', 'interrupted'].includes(state))
      throw new ChatError(400, 'Invalid mirrored turn state.');
    const delta = typeof payload.delta === 'string' ? payload.delta : '';
    const reply =
      payload.reply !== undefined
        ? payload.reply === null
          ? null
          : typeof payload.reply === 'string' && Buffer.byteLength(payload.reply) <= maxMirrorFieldBytes
            ? payload.reply
            : (() => { throw new ChatError(400, 'Invalid mirrored reply.'); })()
        : undefined;
    const errorText =
      payload.error !== undefined
        ? payload.error === null
          ? null
          : typeof payload.error === 'string' && Buffer.byteLength(payload.error) <= maxMirrorErrorBytes
            ? payload.error
            : (() => { throw new ChatError(400, 'Invalid mirrored error.'); })()
        : state === 'completed' || state === 'working'
          ? null
          : turn.error;
    const model = payload.model !== undefined ? sanitizeModel(payload.model) : turn.model;
    const now = Date.now();
    const startedAt =
      typeof turn.startedAt === 'number' && turn.startedAt > 0
        ? turn.startedAt
        : normalizeTimestamp(payload.startedAt, now);
    const incomingActivity = payload.activity !== undefined ? sanitizeActivity(payload.activity) : null;
    const nextActivity = incomingActivity ?? parseActivityJSON(turn.activityJson);
    const nextActivityJson = incomingActivity !== null ? JSON.stringify(incomingActivity) : turn.activityJson ?? null;
    const key = owner + ':' + canonicalChatId;

    if (state === 'working') {
      const canRevive =
        turn.state === 'interrupted' &&
        !turn.pauseRequested &&
        (turn.source || 'mac') === 'mac';
      if (turn.state !== 'working' && !canRevive) {
        return { ok: true, agentId, chatId: canonicalChatId, request, syncSeq: this.hub.latestSeq(owner) };
      }
      let revived = false;
      if (canRevive) {
        const otherWorking = this.db
          .prepare("SELECT 1 FROM workspace_turns WHERE owner=? AND chat=? AND state='working' AND request<>? LIMIT 1")
          .get(owner, canonicalChatId, request);
        if (otherWorking) {
          return { ok: true, agentId, chatId: canonicalChatId, request, syncSeq: this.hub.latestSeq(owner) };
        }
        revived = true;
      }
      this.macLiveUpdated.set(key, now);
      let live = this.chats.live.get(canonicalChatId);
      if (!live || live.request !== request) {
        live = new LiveReply();
        live.request = request;
        this.chats.live.set(canonicalChatId, live);
      }
      let emittedDelta = delta;
      if (reply !== undefined && reply !== null) {
        if (reply.startsWith(live.text)) {
          emittedDelta = reply.slice(live.text.length);
          if (emittedDelta) {
            try { live.append(emittedDelta); } catch { /* preview cap */ }
          }
        } else {
          // Full replacement preview if text diverged
          live.text = reply.slice(0, 8 * 1024 * 1024);
          live.bytes = Buffer.byteLength(live.text);
          emittedDelta = delta;
        }
      } else if (delta) {
        try { live.append(delta); } catch { /* preview cap */ }
      }
      if (revived) {
        this.db
          .prepare("UPDATE workspace_turns SET state='working', error=NULL, worked_for_seconds=NULL, started_at=coalesce(started_at, ?), activity_json=?, updated_at=? WHERE owner=? AND request=?")
          .run(startedAt, nextActivityJson, now, owner, request);
        const turnImages = this.chats.imagesForTurn(owner, request);
        this.hub.publish(owner, 'turn_started', {
          agentId,
          chatId: canonicalChatId,
          request,
          originClientId: clientId,
          payload: {
            seq: Number(turn.seq),
            request,
            prompt: turn.prompt,
            ...(turnImages.length ? { images: turnImages } : {}),
            reply: reply ?? (live.text || null),
            model: model ?? turn.model ?? null,
            requestedModel: turn.requestedModel ?? model ?? null,
            state: 'working',
            source: turn.source || 'mac',
            startedAt,
            ...(nextActivity.length ? { activity: nextActivity } : {}),
            updatedAt: now,
          },
        });
      } else {
        this.db
          .prepare('UPDATE workspace_turns SET error=NULL, started_at=coalesce(started_at, ?), activity_json=?, updated_at=? WHERE owner=? AND request=?')
          .run(startedAt, nextActivityJson, now, owner, request);
      }
      const isHeartbeatOnly = !revived && !emittedDelta && reply === undefined && incomingActivity === null;
      if (isHeartbeatOnly) {
        return { ok: true, agentId, chatId: canonicalChatId, request, syncSeq: this.hub.latestSeq(owner) };
      }
      const syncSeq = this.hub.publish(owner, 'turn_delta', {
        agentId,
        chatId: canonicalChatId,
        request,
        originClientId: clientId,
        persist: false,
        payload: {
          request,
          delta: emittedDelta,
          text: reply ?? live.text,
          source: turn.source || 'mac',
          startedAt,
          ...(incomingActivity !== null ? { activity: incomingActivity } : {}),
        },
      });
      return { ok: true, agentId, chatId: canonicalChatId, request, syncSeq };
    }

    const finalReply = reply !== undefined ? reply : (this.chats.live.get(canonicalChatId)?.text || turn.reply || null);
    const effectivePauseRequested = Boolean(turn.pauseRequested || payload.pauseRequested === true);
    const workedForSeconds =
      normalizeWorkedForSeconds(payload.workedForSeconds) ??
      normalizeWorkedForSeconds(turn.workedForSeconds) ??
      (startedAt ? Math.max(0, (now - startedAt) / 1000) : null);
    this.db.exec('BEGIN IMMEDIATE');
    try {
      const nextAct = this.nextChatActivity(owner);
      this.db
        .prepare(
          `UPDATE workspace_turns
           SET reply=?, error=?, state=?, pause_requested=?, model=coalesce(?, model),
               started_at=coalesce(started_at, ?),
               worked_for_seconds=?,
               activity_json=?,
               updated_at=?
           WHERE owner=? AND chat=? AND request=?`,
        )
        .run(finalReply, errorText, state, effectivePauseRequested ? 1 : 0, model, startedAt, workedForSeconds, nextActivityJson, now, owner, canonicalChatId, request);
      this.db
        .prepare('UPDATE workspace_chats SET provider_thread=NULL, thread_provider=NULL, updated=? WHERE owner=? AND id=?')
        .run(nextAct, owner, canonicalChatId);
      this.db
        .prepare('UPDATE workspace_agents SET updated_at=? WHERE owner=? AND id=?')
        .run(now, owner, agentId);
      this.db.exec('COMMIT');
    } catch (err) {
      this.db.exec('ROLLBACK');
      throw err;
    } finally {
      this.macLiveUpdated.delete(key);
      const live = this.chats.live.get(canonicalChatId);
      if (live?.request === request) {
        this.chats.live.delete(canonicalChatId);
        live.finish();
      }
    }

    const turnImages = this.chats.imagesForTurn(owner, request);
    const publishedState = state === 'interrupted' && effectivePauseRequested && !errorText ? 'paused' : state;
    const syncSeq = this.hub.publish(owner, 'turn_settled', {
      agentId,
      chatId: canonicalChatId,
      request,
      originClientId: clientId,
      payload: {
        seq: Number(turn.seq),
        request,
        prompt: turn.prompt,
        ...(turnImages.length ? { images: turnImages } : {}),
        reply: finalReply,
        error: errorText,
        state: publishedState,
        pauseRequested: effectivePauseRequested,
        model: model ?? turn.model ?? null,
        requestedModel: turn.requestedModel ?? null,
        source: turn.source || 'mac',
        startedAt,
        workedForSeconds,
        activity: nextActivity,
        updatedAt: now,
      },
    });
    this.chats.drain(owner);
    return { ok: true, agentId, chatId: canonicalChatId, request, syncSeq };
  }

  pauseTurn(owner, rawAgentId, rawChatId, rawRequest, clientId = null) {
    const agentId = normalizeUUID(rawAgentId);
    const request = normalizeUUID(rawRequest);
    if (!agentId || !request) throw new ChatError(404, 'Chat turn not found.');
    const chat = this.resolveChat(owner, rawChatId);
    if (!chat || (chat.agentId && chat.agentId !== agentId)) throw new ChatError(404, 'Conversation not found.');
    const result = this.chats.pause(owner, chat.id, request, { clientId });
    return { ...result, agentId, chatId: chat.id, request, syncSeq: this.hub.latestSeq(owner) };
  }

  backfillTurns(owner, rawAgentId, rawChatId, payload, clientId = null) {
    const agentId = normalizeUUID(rawAgentId);
    const chatInput = normalizeUUID(rawChatId);
    if (!agentId || !chatInput) throw new ChatError(400, 'Invalid backfill identifiers.');
    if (!Array.isArray(payload?.turns) || payload.turns.length > maxBackfillTurns)
      throw new ChatError(400, 'Invalid backfill turns payload.');

    const existingAgent = this.db
      .prepare('SELECT id, deleted FROM workspace_agents WHERE owner=? AND id=?')
      .get(owner, agentId);
    const handoff = this.validateHandoffOrigin(owner, payload, agentId, chatInput);
    if (!existingAgent && !handoff) rejectRuntimeAgent(payload.agentName, payload.title, payload.turns[0]?.prompt);
    if (existingAgent?.deleted) throw new ChatError(404, 'Agent was deleted.');
    let chatRow = this.resolveChat(owner, chatInput);
    this.checkChatOwner(chatRow, agentId);
    const canonicalChatId = chatRow ? chatRow.id : chatInput;
    const now = Date.now();
    const cleaned = [];
    for (const raw of payload.turns) {
      if (!raw || typeof raw !== 'object' || Array.isArray(raw))
        throw new ChatError(400, 'Invalid backfill turn.');
      const request = normalizeUUID(raw.request);
      if (!request) throw new ChatError(400, 'Each backfill turn requires a UUID request.');
      const prompt = typeof raw.prompt === 'string' ? truncateUTF8(raw.prompt, maxMirrorFieldBytes) : '';
      const reply = typeof raw.reply === 'string' ? truncateUTF8(raw.reply, maxMirrorFieldBytes) : null;
      const error = typeof raw.error === 'string' ? truncateUTF8(raw.error, maxMirrorErrorBytes) : null;
      const imageIds = Array.isArray(raw.imageIds)
        ? raw.imageIds.map((id) => normalizeUUID(id)).filter(Boolean).slice(0, 4)
        : [];
      if (!prompt.trim() && !(reply && reply.trim()) && !(error && error.trim()) && !imageIds.length) continue;
      const state = ['completed', 'failed', 'interrupted'].includes(raw.state)
        ? raw.state
        : reply && reply.trim()
          ? 'completed'
          : 'interrupted';
      const model = sanitizeModel(raw.model) ?? null;
      const updatedAt = normalizeTimestamp(raw.updatedAt, now);
      const startedAt = raw.startedAt !== undefined ? normalizeTimestamp(raw.startedAt, updatedAt) : null;
      const workedForSeconds = normalizeWorkedForSeconds(raw.workedForSeconds);
      const activity = sanitizeActivity(raw.activity);
      const activityJson = activity && activity.length ? JSON.stringify(activity) : null;
      const fingerprint = createHash('sha256')
        .update(JSON.stringify(['backfill', agentId, canonicalChatId, request]))
        .digest('hex');
      cleaned.push({ request, prompt, reply, error, state, model, updatedAt, startedAt, workedForSeconds, activityJson, fingerprint, imageIds });
    }

    let inserted = 0;
    let updated = 0;
    let reordered = false;
    this.db.exec('BEGIN IMMEDIATE');
    try {
      if (!chatRow) {
        const title = sanitizeTitle(payload.title || cleaned[0]?.prompt, 'Conversation');
        const nextAct = this.nextChatActivity(owner);
        this.db
          .prepare(
            `INSERT INTO workspace_chats(id, owner, title, model, profile, browser_profile, agent_id, archived, created_at, updated)
             VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`,
          )
          .run(canonicalChatId, owner, title, cleaned.at(-1)?.model ?? null, primaryProfile, primaryProfile, agentId, payload.archived ? 1 : 0, now, nextAct);
      } else if (typeof payload.title === 'string' && payload.title.trim()) {
        const nextTitle = sanitizeTitle(payload.title, chatRow.title);
        if (
          nextTitle !== chatRow.title &&
          (!chatRow.title || chatRow.title === 'New conversation' || chatRow.title === 'Conversation')
        ) {
          this.db.prepare('UPDATE workspace_chats SET title=? WHERE owner=? AND id=?').run(nextTitle, owner, canonicalChatId);
        }
      }
      if (!existingAgent) {
        const name = sanitizeName(payload.agentName, sanitizeTitle(payload.title || cleaned[0]?.prompt, 'New agent'));
        this.db
          .prepare(
            `INSERT INTO workspace_agents(owner, id, name, instructions, avatar_data_url, active_chat_id, model, deleted, created_at, updated_at)
             VALUES(?, ?, ?, '', NULL, ?, ?, 0, ?, ?)`,
          )
          .run(owner, agentId, name, canonicalChatId, cleaned.at(-1)?.model ?? null, now, now);
      }

      const existingRows = this.db
        .prepare('SELECT seq, request, prompt, reply, state, updated_at FROM workspace_turns WHERE owner=? AND chat=? ORDER BY seq ASC')
        .all(owner, canonicalChatId);
      const existingRequests = new Set(existingRows.map((r) => r.request));
      const existingByPrompt = new Map();
      for (const r of existingRows) {
        const pKey = typeof r.prompt === 'string' ? r.prompt.trim() : '';
        if (!pKey) continue;
        const list = existingByPrompt.get(pKey) ?? [];
        list.push(r);
        existingByPrompt.set(pKey, list);
      }

      const insertTurn = this.db.prepare(
        `INSERT OR IGNORE INTO workspace_turns(owner, chat, request, fingerprint, prompt, reply, error, state, requested_model, model, browser_profile, source, updated_at, started_at, worked_for_seconds, activity_json)
         VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 'mac', ?, ?, ?, ?)`,
      );
      const fillMissingReply = this.db.prepare(
        `UPDATE workspace_turns SET reply=?, state=?, model=coalesce(?, model), worked_for_seconds=coalesce(worked_for_seconds, ?), activity_json=coalesce(activity_json, ?) WHERE owner=? AND request=?`,
      );

      for (const t of cleaned) {
        if (existingRequests.has(t.request)) {
          if (t.imageIds.length) {
            this.chats.attachUploadedImages(owner, canonicalChatId, t.request, t.imageIds);
          }
          continue;
        }
        const pKey = t.prompt.trim();
        const rKey = (t.reply ?? '').trim();
        if (pKey && existingByPrompt.has(pKey)) {
          const matches = existingByPrompt.get(pKey);
          const exactMatch = matches.find(
            (m) =>
              (m.reply ?? '').trim() === rKey ||
              m.state === 'working' ||
              ((m.reply ?? '').trim() && !rKey),
          );
          if (exactMatch) continue;
          const emptyReplyMatch = rKey ? matches.find((m) => !(m.reply ?? '').trim() && m.state !== 'working') : null;
          if (emptyReplyMatch) {
            fillMissingReply.run(t.reply, t.state, t.model, t.workedForSeconds, t.activityJson, owner, emptyReplyMatch.request);
            emptyReplyMatch.reply = t.reply;
            emptyReplyMatch.state = t.state;
            updated += 1;
            continue;
          }
        }
        const res = insertTurn.run(
          owner,
          canonicalChatId,
          t.request,
          t.fingerprint,
          t.prompt,
          t.reply,
          t.error,
          t.state,
          t.model,
          t.model,
          primaryProfile,
          t.updatedAt,
          t.startedAt,
          t.workedForSeconds,
          t.activityJson,
        );
        if (Number(res.changes || 0) > 0) {
          if (t.imageIds.length) {
            this.chats.attachUploadedImages(owner, canonicalChatId, t.request, t.imageIds);
          }
          inserted += 1;
          existingRequests.add(t.request);
          if (pKey) {
            const list = existingByPrompt.get(pKey) ?? [];
            list.push({ request: t.request, prompt: t.prompt, reply: t.reply, state: t.state, updated_at: t.updatedAt });
            existingByPrompt.set(pKey, list);
          }
        }
      }

      if (inserted > 0) {
        // Keep workspace_turns.seq strictly chronological within this chat so older
        // backfilled history always appears BEFORE newer live-mirrored turns without
        // breaking workspace_turn_actions FOREIGN KEY(owner, request).
        const allRows = this.db
          .prepare('SELECT seq, request, updated_at FROM workspace_turns WHERE owner=? AND chat=? ORDER BY seq ASC')
          .all(owner, canonicalChatId);
        const ordered = [...allRows].sort((a, b) => {
          const ta = Number(a.updated_at || 0) || Number.MAX_SAFE_INTEGER;
          const tb = Number(b.updated_at || 0) || Number.MAX_SAFE_INTEGER;
          return ta !== tb ? ta - tb : Number(a.seq) - Number(b.seq);
        });
        const needsReorder = ordered.some((row, idx) => row.request !== allRows[idx].request);
        if (needsReorder) {
          const slots = allRows.map((row) => Number(row.seq));
          this.db.prepare('UPDATE workspace_turns SET seq = -seq WHERE owner=? AND chat=?').run(owner, canonicalChatId);
          const assignSeq = this.db.prepare('UPDATE workspace_turns SET seq = ? WHERE owner=? AND request=?');
          for (let i = 0; i < ordered.length; i++) {
            assignSeq.run(slots[i], owner, ordered[i].request);
          }
          reordered = true;
        }
      }

      if (inserted > 0 || updated > 0) {
        const nextAct = this.nextChatActivity(owner);
        this.db
          .prepare('UPDATE workspace_chats SET provider_thread=NULL, thread_provider=NULL, updated=? WHERE owner=? AND id=?')
          .run(nextAct, owner, canonicalChatId);
        this.db
          .prepare('UPDATE workspace_agents SET updated_at=MAX(updated_at, ?) WHERE owner=? AND id=?')
          .run(now, owner, agentId);
      }
      this.db.exec('COMMIT');
    } catch (err) {
      this.db.exec('ROLLBACK');
      throw err;
    }

    const total = this.db
      .prepare('SELECT COUNT(*) AS n FROM workspace_turns WHERE owner=? AND chat=?')
      .get(owner, canonicalChatId).n;
    const syncSeq =
      inserted > 0 || updated > 0
        ? this.hub.publish(owner, 'chat_updated', {
            agentId,
            chatId: canonicalChatId,
            originClientId: clientId,
            payload: { agentId, chatId: canonicalChatId, inserted, updated, total, reordered },
          })
        : this.hub.latestSeq(owner);
    return { inserted, updated, total, reordered, syncSeq };
  }
}

export async function agentRoute({ agents, workspace, req, res, url, json, authorized, primaryGoogleEmail, token }) {
  const headerClientId = normalizeClientID(req.headers['x-kolmogor-client-id']);

  if (url.pathname === '/api/agents/events') {
    if (req.method !== 'GET') throw new ChatError(405, 'Unsupported agent action.');
    return agents.hub.serveSSE({ owner: workspace, req, res, url, authorized, token });
  }

  if (url.pathname === '/api/agents') {
    if (req.method === 'GET') {
      const includeDeleted = url.searchParams.get('includeDeleted') === '1';
      const includeTurns = url.searchParams.get('includeTurns') === '1';
      const limit = Number(url.searchParams.get('limit') ?? 100);
      return json(200, agents.list(workspace, { includeDeleted, includeTurns, limit }));
    }
    if (req.method === 'POST') {
      const data = await readJSON(req, maxAgentPayloadBytes, 'Agent payload too large.', 'Invalid agent payload.');
      const clientId = normalizeClientID(data.clientId) ?? headerClientId;
      const result = agents.create(workspace, data, clientId);
      return json(result.created ? 201 : 200, result);
    }
    throw new ChatError(405, 'Unsupported agent action.');
  }

  const mirrorPatch = /^\/api\/agents\/([a-f0-9-]+)\/chats\/([a-f0-9-]+)\/turns\/([a-f0-9-]+)\/mirror$/i.exec(url.pathname);
  if (mirrorPatch) {
    if (req.method !== 'PATCH' && req.method !== 'POST') throw new ChatError(405, 'Unsupported agent action.');
    const data = await readJSON(req, maxMirrorPayloadBytes, 'Mirrored turn too large.', 'Invalid mirrored turn.');
    const clientId = normalizeClientID(data.clientId) ?? headerClientId;
    return json(200, agents.mirrorTurnUpdate(workspace, mirrorPatch[1], mirrorPatch[2], mirrorPatch[3], data, clientId));
  }

  const pauseTurn = /^\/api\/agents\/([a-f0-9-]+)\/chats\/([a-f0-9-]+)\/turns\/([a-f0-9-]+)\/pause$/i.exec(url.pathname);
  if (pauseTurn) {
    if (req.method !== 'POST') throw new ChatError(405, 'Unsupported agent action.');
    const data = await readJSON(req, 4096, 'Pause payload too large.', 'Invalid pause payload.');
    const clientId = normalizeClientID(data.clientId) ?? headerClientId;
    return json(200, agents.pauseTurn(workspace, pauseTurn[1], pauseTurn[2], pauseTurn[3], clientId));
  }

  const mirrorStart = /^\/api\/agents\/([a-f0-9-]+)\/chats\/([a-f0-9-]+)\/turns\/mirror$/i.exec(url.pathname);
  if (mirrorStart) {
    if (req.method !== 'POST') throw new ChatError(405, 'Unsupported agent action.');
    const data = await readJSON(req, maxMirrorPayloadBytes, 'Mirrored turn too large.', 'Invalid mirrored turn.');
    const clientId = normalizeClientID(data.clientId) ?? headerClientId;
    return json(200, agents.mirrorTurnStart(workspace, mirrorStart[1], mirrorStart[2], data, clientId));
  }

  const backfill = /^\/api\/agents\/([a-f0-9-]+)\/chats\/([a-f0-9-]+)\/turns\/backfill$/i.exec(url.pathname);
  if (backfill) {
    if (req.method !== 'POST') throw new ChatError(405, 'Unsupported agent action.');
    const data = await readJSON(req, maxBackfillPayloadBytes, 'Backfill payload too large.', 'Invalid backfill payload.');
    const clientId = normalizeClientID(data.clientId) ?? headerClientId;
    return json(200, agents.backfillTurns(workspace, backfill[1], backfill[2], data, clientId));
  }

  const rebind = /^\/api\/agents\/([a-f0-9-]+)\/chats\/([a-f0-9-]+)\/rebind$/i.exec(url.pathname);
  if (rebind) {
    if (req.method !== 'POST') throw new ChatError(405, 'Unsupported agent action.');
    const data = await readJSON(req, 4096, 'Rebind payload too large.', 'Invalid rebind payload.');
    return json(200, agents.rebindChat(workspace, rebind[1], rebind[2], data.aliasId));
  }

  const promptQueueDelete = /^\/api\/agents\/([a-f0-9-]+)\/chats\/([a-f0-9-]+)\/prompt-queue\/([a-f0-9-]+)$/i.exec(url.pathname);
  if (promptQueueDelete) {
    if (req.method !== 'DELETE') throw new ChatError(405, 'Unsupported agent action.');
    const clientId = normalizeClientID(url.searchParams.get('clientId')) ?? headerClientId;
    return json(200, agents.removeServerQueuedPrompt(workspace, promptQueueDelete[1], promptQueueDelete[2], promptQueueDelete[3], clientId));
  }

  const chatQueue = /^\/api\/agents\/([a-f0-9-]+)\/chats\/([a-f0-9-]+)\/queue$/i.exec(url.pathname);
  if (chatQueue) {
    if (req.method === 'GET') {
      return json(200, agents.readAgentQueue(workspace, chatQueue[1], chatQueue[2]));
    }
    if (req.method === 'POST' || req.method === 'PUT') {
      const data = await readJSON(req, maxMirrorPayloadBytes, 'Queue payload too large.', 'Invalid queue payload.');
      const clientId = normalizeClientID(data.clientId) ?? headerClientId;
      return json(200, agents.syncAgentQueue(workspace, chatQueue[1], chatQueue[2], data, clientId));
    }
    throw new ChatError(405, 'Unsupported agent action.');
  }

  const readChat = /^\/api\/agents\/([a-f0-9-]+)\/chats\/([a-f0-9-]+)$/i.exec(url.pathname);
  if (readChat) {
    if (req.method !== 'GET') throw new ChatError(405, 'Unsupported agent action.');
    const before = Number(url.searchParams.get('before') ?? Number.MAX_SAFE_INTEGER);
    if (!Number.isSafeInteger(before) || before < 1) throw new ChatError(400, 'Invalid page.');
    return json(200, agents.readConversation(workspace, readChat[1], readChat[2], before));
  }

  const startFresh = /^\/api\/agents\/([a-f0-9-]+)\/start-fresh$/i.exec(url.pathname);
  if (startFresh) {
    if (req.method !== 'POST') throw new ChatError(405, 'Unsupported agent action.');
    const data = await readJSON(req, 8192, 'Start-fresh payload too large.', 'Invalid start-fresh payload.');
    const clientId = normalizeClientID(data.clientId) ?? headerClientId;
    return json(200, agents.startFresh(workspace, startFresh[1], data, clientId));
  }

  const sendMsg = /^\/api\/agents\/([a-f0-9-]+)\/messages$/i.exec(url.pathname);
  if (sendMsg) {
    if (req.method !== 'POST') throw new ChatError(405, 'Unsupported agent action.');
    const data = await readJSON(req, 524_288, 'Message too large.', 'Invalid message.');
    const clientId = normalizeClientID(data.clientId) ?? headerClientId;
    return json(202, agents.sendMessage(workspace, sendMsg[1], data, primaryGoogleEmail, clientId));
  }

  const single = /^\/api\/agents\/([a-f0-9-]+)$/i.exec(url.pathname);
  if (single) {
    const id = single[1];
    if (req.method === 'GET') return json(200, agents.get(workspace, id));
    if (req.method === 'PUT') {
      const data = await readJSON(req, maxAgentPayloadBytes, 'Agent payload too large.', 'Invalid agent payload.');
      const clientId = normalizeClientID(data.clientId) ?? headerClientId;
      return json(200, agents.upsert(workspace, id, data, clientId));
    }
    if (req.method === 'PATCH') {
      const data = await readJSON(req, maxAgentPayloadBytes, 'Agent payload too large.', 'Invalid agent payload.');
      const clientId = normalizeClientID(data.clientId) ?? headerClientId;
      return json(200, agents.update(workspace, id, data, clientId));
    }
    if (req.method === 'DELETE') {
      const queryClientId = normalizeClientID(url.searchParams.get('clientId'));
      const clientId = queryClientId ?? headerClientId;
      return json(200, agents.delete(workspace, id, clientId));
    }
    throw new ChatError(405, 'Unsupported agent action.');
  }

  throw new ChatError(404, 'Agent route not found.');
}
