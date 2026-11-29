import test from 'node:test';
import assert from 'node:assert/strict';
import { DatabaseSync } from 'node:sqlite';
import { randomUUID } from 'node:crypto';
import { mkdtempSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { setImmediate } from 'node:timers/promises';
import { WorkspaceChats } from '../chats.mjs';

const all = Number.MAX_SAFE_INTEGER;
test('deduplicates sends, serializes a thread, scopes every read and resumes only the stored provider thread', async () => {
  const db = new DatabaseSync(':memory:');
  const calls = [];
  const reply = Promise.withResolvers();
  const store = new WorkspaceChats(db, (owner, turn) => {
    calls.push({ owner, turn });
    return reply.promise;
  });
  const key = randomUUID(),
    worker = randomUUID();
  const first = store.send('alice', null, key, 'remember birch');
  assert.deepEqual(store.send('alice', null, key, 'remember birch'), first);
  assert.equal(calls.length, 1);
  assert.throws(() => store.send('alice', null, key, 'other'), { status: 409 });
  assert.throws(() => store.send('alice', first.id, randomUUID(), 'concurrent'), { status: 409 });
  assert.deepEqual(store.list('bob', all).chats, []);
  assert.throws(() => store.read('bob', first.id, all), { status: 404 });
  assert.throws(() => store.send('bob', first.id, randomUUID(), 'other'), { status: 404 });
  reply.resolve({ thread: worker, status: 'completed', reply: 'birch' });
  await setImmediate();
  assert.equal(store.read('alice', first.id, all).turns[0].reply, 'birch');
  store.send('alice', first.id, randomUUID(), 'repeat');
  assert.deepEqual(calls[1], { owner: 'alice', turn: { thread: worker, prompt: 'repeat' } });
  await setImmediate();
  db.close();
});

test('reopening a real SQLite file preserves history and interrupts an uncertain send without replay', async (t) => {
  const dir = mkdtempSync(join(tmpdir(), 'kg-chat-'));
  t.after(() => rmSync(dir, { recursive: true, force: true }));
  const path = join(dir, 'state.sqlite'),
    worker = randomUUID(),
    key = randomUUID();
  let db = new DatabaseSync(path),
    calls = 0;
  let store = new WorkspaceChats(db, async () =>
    ++calls === 1
      ? { status: 'completed', thread: worker, reply: 'first reply' }
      : new Promise(() => {}),
  );
  const chat = store.send('a', null, randomUUID(), 'hello');
  await setImmediate();
  store.send('a', chat.id, key, 'unfinished');
  db.close();
  db = new DatabaseSync(path);
  store = new WorkspaceChats(db, () => assert.fail('No replay'));
  const { turns } = store.read('a', chat.id, all);
  assert.deepEqual(
    turns.map((t) => t.state),
    ['completed', 'interrupted'],
  );
  assert.equal(turns[0].reply, 'first reply');
  assert.equal(store.send('a', chat.id, key, 'unfinished').id, chat.id);
  db.close();
});

test('bounded pages return every turn and every chat, and an unverified provider result is never shown as a reply', async () => {
  const db = new DatabaseSync(':memory:'),
    worker = randomUUID();
  const store = new WorkspaceChats(db, async (_owner, { thread, prompt }) => ({
    thread: thread || worker,
    status: 'completed',
    reply: prompt,
  }));
  const first = store.send('a', null, randomUUID(), 'first');
  await setImmediate();
  for (let n = 0; n < 32; n++) {
    store.send('a', first.id, randomUUID(), 'turn ' + n);
    await setImmediate();
    store.send('a', null, randomUUID(), 'chat ' + n);
    await setImmediate();
  }
  const page = store.list('a', all),
    tail = store.list('a', page.next);
  assert.equal(new Set([...page.chats, ...tail.chats].map((c) => c.id)).size, 33);
  const latest = store.read('a', first.id, all),
    older = store.read('a', first.id, latest.next);
  assert.equal(older.turns[0].prompt, 'first');
  assert.equal(older.turns.length + latest.turns.length, 33);
  store.run = async () => ({ status: 'completed', thread: randomUUID(), reply: 'wrong thread' });
  store.send('a', first.id, randomUUID(), 'last');
  await setImmediate();
  const bad = store.read('a', first.id, all).turns.at(-1);
  assert.equal(bad.state, 'interrupted');
  assert.equal(bad.reply, null);
  db.close();
});

test('imports Codex chats idempotently, isolates accounts, transfers history on first reply and retries context after interruption', async () => {
  const db = new DatabaseSync(':memory:');
  const calls = [];
  let attempt = 0;
  const workerThread = randomUUID();
  const store = new WorkspaceChats(db, async (owner, turn) => {
    calls.push({ owner, turn });
    attempt += 1;
    if (attempt === 1) return { status: 'interrupted', thread: randomUUID() };
    return { status: 'completed', thread: turn.thread || workerThread, model: turn.model, reply: 'recalled' };
  });
  const ownerA = 'a'.repeat(64);
  const ownerB = 'b'.repeat(64);
  const sourceThread = randomUUID();
  const payload = {
    sourceOwner: ownerA,
    sourceThread,
    title: '  Imported   research  ',
    model: 'claude/claude-sonnet-4-6',
    sourceUpdatedAt: 1764000000,
    turns: [
      { prompt: 'remember cedar', reply: 'cedar noted', model: 'gpt-5.4' },
      { prompt: 'follow up', reply: 'confirmed', model: 'claude/claude-sonnet-4-6' },
      { prompt: 'pending in codex', reply: null, error: 'Reply unconfirmed' },
    ],
  };

  const first = store.importChat('alice', payload);
  assert.equal(first.created, true);
  assert.deepEqual(store.importChat('alice', payload), { id: first.id, created: false });
  assert.deepEqual(store.importedSources('alice', ownerA), { threads: [sourceThread] });
  assert.deepEqual(store.importedSources('bob', ownerA), { threads: [] });

  const otherSource = store.importChat('alice', { ...payload, sourceOwner: ownerB, turns: [] });
  assert.equal(otherSource.created, true);
  assert.notEqual(otherSource.id, first.id);

  const bobCopy = store.importChat('bob', payload);
  assert.equal(bobCopy.created, true);
  assert.notEqual(bobCopy.id, first.id);

  const page = store.list('alice', all);
  assert.equal(page.chats.length, 2);
  assert.ok(page.chats[0].updated > page.chats[1].updated);

  const read = store.read('alice', first.id, all);
  assert.equal(read.title, 'Imported research');
  assert.equal(read.model, null);
  assert.deepEqual(
    read.turns.map((t) => [t.prompt, t.reply, t.state, t.model]),
    [
      ['remember cedar', 'cedar noted', 'completed', 'gpt-5.4'],
      ['follow up', 'confirmed', 'completed', 'claude/claude-sonnet-4-6'],
      ['pending in codex', null, 'interrupted', null],
    ],
  );

  // First continuation interrupts: must not bind the failed thread, so retry still transfers history.
  store.send('alice', first.id, randomUUID(), 'what tree?', 'gpt-5.4');
  await setImmediate();
  assert.equal(calls[0].turn.thread, null);
  assert.deepEqual(JSON.parse(calls[0].turn.context), {
    partial: false,
    turns: [
      { prompt: 'remember cedar', reply: 'cedar noted' },
      { prompt: 'follow up', reply: 'confirmed' },
    ],
  });

  store.send('alice', first.id, randomUUID(), 'what tree again?', 'gpt-5.4');
  await setImmediate();
  assert.equal(calls[1].turn.thread, null);
  assert.deepEqual(JSON.parse(calls[1].turn.context), {
    partial: false,
    turns: [
      { prompt: 'remember cedar', reply: 'cedar noted' },
      { prompt: 'follow up', reply: 'confirmed' },
    ],
  });

  // Subsequent reply on the same provider resumes workerThread without re-sending context.
  store.send('alice', first.id, randomUUID(), 'next step', 'gpt-5.4');
  await setImmediate();
  assert.equal(calls[2].turn.thread, workerThread);
  assert.equal(calls[2].turn.context, undefined);
  db.close();
});

test('persists queued prompts in SQLite across restart, drains FIFO on completion, pauses on failure/restart and enforces timestamps', async (t) => {
  const dir = mkdtempSync(join(tmpdir(), 'kg-queue-'));
  t.after(() => rmSync(dir, { recursive: true, force: true }));
  const path = join(dir, 'state.sqlite');
  const worker = randomUUID();
  const pending = [];
  let db = new DatabaseSync(path);
  let store = new WorkspaceChats(db, (_owner, turn) => {
    const deferred = Promise.withResolvers();
    pending.push({ turn, deferred });
    return deferred.promise;
  });

  // Sync a Mac-side queue for a chat ID that has no remote workspace_chats row yet.
  const localChat = randomUUID();
  const synced = store.syncQueue('alice', localChat, {
    paused: false,
    updatedAtMs: 2000,
    items: [
      { id: 'item-1', text: 'First local follow-up', status: 'queued' },
      { id: 'item-2', text: 'Uncertain item', status: 'failed', error: 'Check first', deliveryUncertain: true },
    ],
  });
  assert.equal(synced.applied, true);
  assert.equal(synced.items.length, 2);
  assert.deepEqual(store.listQueues('bob').queues, {});

  // Stale write with an older timestamp must not clobber newer queue state.
  const stale = store.syncQueue('alice', localChat, { paused: false, updatedAtMs: 1000, items: [] });
  assert.equal(stale.applied, false);
  assert.equal(store.readQueue('alice', localChat).items.length, 2);

  // Newer empty tombstone clears items and blocks older resurrection.
  const cleared = store.syncQueue('alice', localChat, { paused: false, updatedAtMs: 3000, items: [] });
  assert.equal(cleared.applied, true);
  assert.deepEqual(store.readQueue('alice', localChat).items, []);
  assert.equal(
    store.syncQueue('alice', localChat, { paused: false, updatedAtMs: 2500, items: [{ id: 'old', text: 'stale' }] }).applied,
    false,
  );

  // Remote chat: enqueue two follow-ups while a turn is working, then verify FIFO drain on completion.
  const first = store.send('alice', null, randomUUID(), 'initial turn', 'gpt-5.4');
  const afterOne = store.enqueue('alice', first.id, { id: 'q-1', prompt: 'second turn', model: 'gpt-5.4' });
  const afterTwo = store.enqueue('alice', first.id, { id: 'q-2', prompt: 'third turn', model: 'gpt-5.4' });
  assert.deepEqual(afterOne.items.map((i) => i.text), ['second turn']);
  assert.deepEqual(afterTwo.items.map((i) => i.text), ['second turn', 'third turn']);
  assert.equal(pending.length, 1);

  // Resolve initial turn: q-1 drains automatically while q-2 stays queued.
  pending[0].deferred.resolve({ status: 'completed', thread: worker, model: 'gpt-5.4', reply: 'reply 1' });
  await setImmediate();
  assert.equal(pending.length, 2);
  assert.equal(pending[1].turn.prompt, 'second turn');
  assert.deepEqual(store.readQueue('alice', first.id).items.map((i) => i.text), ['third turn']);

  // Simulate server crash/restart while second turn is working and third turn is still queued.
  db.close();
  db = new DatabaseSync(path);
  const resumedCalls = [];
  store = new WorkspaceChats(db, async (_owner, turn) => {
    resumedCalls.push(turn);
    return { status: 'completed', thread: worker, model: 'gpt-5.4', reply: 'reply 3' };
  });

  // On restart, working turn becomes interrupted and queued follow-up is preserved AND paused (never auto-fired).
  const reopened = store.read('alice', first.id, all);
  assert.deepEqual(reopened.turns.map((turn) => turn.state), ['completed', 'interrupted']);
  assert.equal(reopened.queue.paused, true);
  assert.deepEqual(reopened.queue.items.map((i) => i.text), ['third turn']);
  assert.equal(resumedCalls.length, 0);

  // Explicit resume drains q-2.
  const afterResume = store.resumeQueue('alice', first.id);
  assert.equal(afterResume.paused, false);
  assert.deepEqual(afterResume.items, []);
  await setImmediate();
  assert.equal(resumedCalls.length, 1);
  assert.equal(resumedCalls[0].prompt, 'third turn');
  assert.equal(store.read('alice', first.id, all).turns.at(-1).reply, 'reply 3');

  // Enqueue and delete leaves queue empty and unpaused.
  const extra = store.enqueue('alice', first.id, { id: 'q-3', prompt: 'wait' });
  assert.equal(extra.items.length, 0); // idle chat drained immediately
  await setImmediate();
  const syncedAgain = store.syncQueue('alice', first.id, {
    paused: true,
    updatedAtMs: Date.now() + 1000,
    items: [{ id: 'del-me', text: 'drop me', status: 'queued' }],
  });
  assert.equal(syncedAgain.items.length, 1);
  const deleted = store.deleteQueuedItem('alice', first.id, 'del-me');
  assert.deepEqual(deleted.items, []);
  assert.equal(deleted.paused, false);
  db.close();
});
