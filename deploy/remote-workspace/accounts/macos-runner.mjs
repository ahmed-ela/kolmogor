import { createHash, randomBytes, randomUUID } from 'node:crypto';
import { EventEmitter, once } from 'node:events';

const digest = token => createHash('sha256').update(token).digest('hex');
const offlineOutput = 'The paired macOS dev VM is offline or has no runner connected. Start the macOS dev VM and try again.';
const maxCommandBytes = 65536;
const maxOutputBytes = 64_000;
const maxReceiptBodyBytes = 128 * 1024;
const maxPollBodyBytes = 4096;
const defaultCommandTimeoutSeconds = null;
const defaultPollHoldMs = 15_000;
const defaultReconnectGraceMs = 5_000;
const defaultRecentPollWindowMs = 25_000;
const defaultInactivityGraceMs = 90_000;

function truncateUtf8(text, maxBytes) {
  const buf = Buffer.from(typeof text === 'string' ? text : String(text ?? ''), 'utf8');
  if (buf.length <= maxBytes) return buf.toString('utf8');
  const note = Buffer.from('\n... [output truncated] ...\n', 'utf8');
  const budget = Math.max(0, maxBytes - note.length);
  const head = Math.floor(budget * 0.65);
  const tail = budget - head;
  return Buffer.concat([buf.subarray(0, head), note, buf.subarray(buf.length - tail)]).toString('utf8');
}

function sanitizeCapabilities(raw) {
  if (!raw || typeof raw !== 'object' || Array.isArray(raw)) return null;
  const out = {};
  for (const key of ['os', 'build', 'arch', 'swift', 'xcode', 'node', 'bun', 'gh', 'host', 'workspace']) {
    const val = raw[key];
    if (typeof val === 'string' && val.trim()) {
      out[key] = val.replace(/[\u0000-\u001f\u007f]/g, ' ').trim().slice(0, 160);
    }
  }
  return Object.keys(out).length ? out : null;
}

// Per-owner outbound-polling macOS Tart dev VM runner bridge.
// Scales horizontally across multiple Mac minis with zero inbound ports:
// each user's cloned Tart VM long-polls /api/devices/macos-runner/poll using its per-owner token.
export class MacOSRunnerBridge {
  constructor(db, options = {}) {
    this.db = db;
    this.pollHoldMs = options.pollHoldMs ?? defaultPollHoldMs;
    this.commandTimeoutSeconds = options.commandTimeoutSeconds ?? defaultCommandTimeoutSeconds;
    this.inactivityGraceMs = options.inactivityGraceMs ?? defaultInactivityGraceMs;
    this.reconnectGraceMs = options.reconnectGraceMs ?? defaultReconnectGraceMs;
    this.recentPollWindowMs = options.recentPollWindowMs ?? defaultRecentPollWindowMs;
    this.waiting = new Map();
    this.active = new Map();
    this.lastPoll = new Map();
    this.ownerQueues = new Map();
    this.polls = new EventEmitter();
    this.polls.setMaxListeners(0);
    db.exec(`
      CREATE TABLE IF NOT EXISTS macos_runner_devices (
        owner TEXT PRIMARY KEY,
        token TEXT NOT NULL UNIQUE,
        label TEXT,
        capabilities_json TEXT,
        last_seen INTEGER NOT NULL DEFAULT 0
      )
    `);
  }

  enroll(owner, label = 'macos-dev-vm') {
    const token = randomBytes(32).toString('base64url');
    const cleanLabel = typeof label === 'string' && label.trim()
      ? label.replace(/[\u0000-\u001f\u007f]/g, '').trim().slice(0, 80)
      : 'macos-dev-vm';
    const hash = digest(token);
    this.db.prepare(`
      INSERT INTO macos_runner_devices(owner, token, label, capabilities_json, last_seen)
      VALUES(?, ?, ?, NULL, 0)
      ON CONFLICT(owner) DO UPDATE SET token=excluded.token, label=excluded.label, capabilities_json=NULL, last_seen=0
    `).run(owner, hash, cleanLabel);
    const pending = this.waiting.get(owner);
    if (pending) pending.finish(null);
    return token;
  }

  unpair(owner) {
    this.db.prepare('DELETE FROM macos_runner_devices WHERE owner=?').run(owner);
    const pending = this.waiting.get(owner);
    if (pending) pending.finish(null);
    this.lastPoll.delete(owner);
  }

  paired(owner) {
    return !!this.db.prepare('SELECT 1 FROM macos_runner_devices WHERE owner=?').get(owner);
  }

  online(owner) {
    const row = this.db.prepare('SELECT token FROM macos_runner_devices WHERE owner=?').get(owner);
    if (!row) return false;
    if (this.waiting.get(owner)?.hash === row.token) return true;
    const last = this.lastPoll.get(owner);
    return !!last && last.hash === row.token && Date.now() - last.time < this.recentPollWindowMs;
  }

  status(owner) {
    const row = this.db.prepare('SELECT token, label, capabilities_json, last_seen FROM macos_runner_devices WHERE owner=?').get(owner);
    if (!row) {
      return { ok: true, output: JSON.stringify({ paired: false, online: false }, null, 2) };
    }
    const waiting = this.waiting.get(owner)?.hash === row.token;
    const last = this.lastPoll.get(owner);
    const activeJob = [...this.active.values()].some(j => j.owner === owner && j.hash === row.token);
    const online = waiting || activeJob || (!!last && last.hash === row.token && Date.now() - last.time < this.recentPollWindowMs);
    let capabilities = null;
    if (row.capabilities_json) {
      try { capabilities = JSON.parse(row.capabilities_json); } catch { capabilities = null; }
    }
    return {
      ok: true,
      output: JSON.stringify({
        paired: true,
        online,
        busy: activeJob,
        label: row.label || 'macos-dev-vm',
        lastSeen: row.last_seen || null,
        ...(capabilities ? { capabilities } : {}),
      }, null, 2),
    };
  }

  async _readJson(req, limit) {
    const chunks = [];
    let bytes = 0;
    for await (const chunk of req) {
      bytes += chunk.length;
      if (bytes > limit) return { tooLarge: true };
      chunks.push(chunk);
    }
    if (!bytes) return { empty: true, data: null };
    try {
      return { data: JSON.parse(Buffer.concat(chunks).toString('utf8')) };
    } catch {
      return { invalid: true };
    }
  }

  async route(path, req, res, json) {
    const token = /^Bearer ([A-Za-z0-9_-]{43})$/.exec(req.headers.authorization || '')?.[1];
    const hash = token && digest(token);
    const device = hash && this.db.prepare('SELECT owner, capabilities_json FROM macos_runner_devices WHERE token=?').get(hash);
    if (!device || req.headers.origin || req.headers.cookie) return json(403, {});
    if (req.method !== 'POST') return json(405, {});
    const { owner } = device;

    if (path === '/api/devices/macos-runner/poll') {
      const parsed = await this._readJson(req, maxPollBodyBytes);
      if (parsed.tooLarge) return json(413, {});
      if (parsed.invalid) return json(400, {});
      const capabilities = sanitizeCapabilities(parsed.data?.capabilities ?? parsed.data);
      const now = Date.now();
      const capJson = capabilities ? JSON.stringify(capabilities) : null;
      if (capJson && capJson !== device.capabilities_json) {
        this.db.prepare('UPDATE macos_runner_devices SET capabilities_json=?, last_seen=? WHERE owner=? AND token=?')
          .run(capJson, now, owner, hash);
      } else {
        this.db.prepare('UPDATE macos_runner_devices SET last_seen=? WHERE owner=? AND token=?')
          .run(now, owner, hash);
      }
      const pending = this.waiting.get(owner);
      if (pending?.hash === hash) return json(409, {});
      pending?.finish(null);
      const finish = job => {
        clearTimeout(timer);
        res.off('close', close);
        if (this.waiting.get(owner)?.finish === finish) this.waiting.delete(owner);
        if (!res.destroyed) json(200, job);
      };
      const close = () => finish(null);
      const timer = setTimeout(close, this.pollHoldMs);
      this.waiting.set(owner, { hash, finish, capabilities });
      res.once('close', close);
      this.lastPoll.set(owner, { time: now, hash });
      this.polls.emit(owner);
      return;
    }

    if (path === '/api/devices/macos-runner/heartbeat') {
      const parsed = await this._readJson(req, maxPollBodyBytes);
      if (parsed.tooLarge) return json(413, {});
      if (parsed.invalid || !parsed.data || typeof parsed.data.id !== 'string') return json(400, {});
      const job = this.active.get(parsed.data.id);
      if (!job || job.owner !== owner || job.hash !== hash) return json(409, {});
      this.lastPoll.set(owner, { time: Date.now(), hash });
      this.db.prepare('UPDATE macos_runner_devices SET last_seen=? WHERE owner=? AND token=?')
        .run(Date.now(), owner, hash);
      job.heartbeat();
      return json(200, { ok: true, aborted: job.aborted });
    }

    if (path !== '/api/devices/macos-runner/receipt') return json(404, {});
    const parsed = await this._readJson(req, maxReceiptBodyBytes);
    if (parsed.tooLarge) return json(413, {});
    if (parsed.invalid || !parsed.data || typeof parsed.data.id !== 'string') return json(400, {});
    const receipt = parsed.data;
    const job = this.active.get(receipt.id);
    if (!job || job.owner !== owner || job.hash !== hash) return json(409, {});
    if (typeof receipt.ok !== 'boolean' || typeof receipt.output !== 'string') return json(400, {});
    this.lastPoll.set(owner, { time: Date.now(), hash });
    this.db.prepare('UPDATE macos_runner_devices SET last_seen=? WHERE owner=? AND token=?')
      .run(Date.now(), owner, hash);
    const output = truncateUtf8(receipt.output, maxOutputBytes);
    job.finish({ ok: receipt.ok, output });
    return json(200, { accepted: true });
  }

  async run(owner, command, signal) {
    if (typeof command !== 'string' || !command.trim() || command.includes('\0') || Buffer.byteLength(command, 'utf8') > maxCommandBytes) {
      throw Error('Invalid macOS terminal command');
    }
    signal?.throwIfAborted();
    const prev = this.ownerQueues.get(owner) || Promise.resolve();
    const next = prev.catch(() => {}).then(() => this._runOne(owner, command, signal));
    const tail = next.catch(() => {});
    this.ownerQueues.set(owner, tail);
    try {
      return await next;
    } finally {
      if (this.ownerQueues.get(owner) === tail) this.ownerQueues.delete(owner);
    }
  }

  async _runOne(owner, command, signal) {
    signal?.throwIfAborted();
    const row = this.db.prepare('SELECT token FROM macos_runner_devices WHERE owner=?').get(owner);
    if (!row) return { ok: false, output: offlineOutput };
    if (!this.waiting.has(owner) && Date.now() - (this.lastPoll.get(owner)?.time || 0) < this.recentPollWindowMs) {
      try {
        const waitSignal = signal
          ? AbortSignal.any([signal, AbortSignal.timeout(this.reconnectGraceMs)])
          : AbortSignal.timeout(this.reconnectGraceMs);
        await once(this.polls, owner, { signal: waitSignal });
      } catch (err) {
        if (signal?.aborted) throw err;
        if (err.name !== 'AbortError' && err.name !== 'TimeoutError') throw err;
      }
    }
    signal?.throwIfAborted();
    const poll = this.waiting.get(owner);
    const current = this.db.prepare('SELECT token FROM macos_runner_devices WHERE owner=?').get(owner);
    if (!poll || !current || current.token !== poll.hash) {
      return { ok: false, output: offlineOutput };
    }
    const id = randomUUID();
    const hasWallTimeout = Number.isFinite(this.commandTimeoutSeconds) && this.commandTimeoutSeconds > 0;
    const maxWallMs = hasWallTimeout ? (this.commandTimeoutSeconds + 30) * 1000 : null;
    return new Promise((resolve) => {
      let settled = false;
      const onAbort = () => {
        if (job) job.aborted = true;
        finish({ ok: false, output: 'Command cancelled.' });
      };
      const finish = (result) => {
        if (settled) return;
        settled = true;
        if (wallTimer) clearTimeout(wallTimer);
        clearTimeout(idleTimer);
        signal?.removeEventListener('abort', onAbort);
        this.active.delete(id);
        resolve(result || { ok: false, output: 'The macOS dev VM command timed out before returning a receipt.' });
      };
      const resetIdle = () => {
        clearTimeout(idleTimer);
        const idleMs = Math.max(this.inactivityGraceMs, 100);
        idleTimer = setTimeout(() => finish(null), maxWallMs !== null ? Math.min(maxWallMs, idleMs) : idleMs);
      };
      let idleTimer;
      const wallTimer = maxWallMs !== null ? setTimeout(() => finish(null), maxWallMs) : null;
      resetIdle();
      const job = {
        owner,
        hash: poll.hash,
        aborted: false,
        heartbeat: resetIdle,
        finish,
      };
      this.active.set(id, job);
      signal?.addEventListener('abort', onAbort, { once: true });
      poll.finish({ id, command, timeoutSeconds: hasWallTimeout ? this.commandTimeoutSeconds : null });
    });
  }
}
