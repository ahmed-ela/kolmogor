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

test('usage limits, throttling and unknown failures survive reopen as distinct messages', async (t) => {
  const dir = mkdtempSync(join(tmpdir(), 'kg-errors-'));
  t.after(() => rmSync(dir, {recursive:true,force:true}));
  const path = join(dir,'state.sqlite');
  let db = new DatabaseSync(path);
  const statuses = ['usage_limit','rate_limited','failed','interrupted'];
  const store = new WorkspaceChats(db, async () => ({status:statuses.shift(),thread:randomUUID()}));
  const cases = [];
  for (const [state,message] of [
    ['failed', /Codex usage limit/], ['failed', /rate-limiting requests/],
    ['failed', /could not determine why/], ['interrupted', /did not confirm/],
  ]) {
    const request = randomUUID();
    const chat = store.send('alice',null,request,'hi');
    await setImmediate();
    cases.push({id:chat.id,request,state,message});
  }
  db.close();
  db = new DatabaseSync(path);
  t.after(() => db.close());
  const reopened = new WorkspaceChats(db, () => assert.fail('An old turn must not be sent again'));
  for (const {id,request,state,message} of cases) {
    const [turn] = reopened.read('alice',id,all).turns;
    assert.equal(turn.state,state);
    assert.match(turn.error,message);
    assert.equal(turn.reply,null);
    assert.equal(reopened.send('alice',null,request,'hi').id,id);
  }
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
    model: 'browser/chatgpt/model/latest',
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

  const otherSource = store.importChat('alice', { ...payload, sourceOwner: ownerB, model: 'claude/claude-sonnet-4-6', turns: [] });
  assert.equal(otherSource.created, true);
  assert.notEqual(otherSource.id, first.id);
  assert.equal(store.read('alice', otherSource.id, all).model, 'claude/claude-sonnet-4-6');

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

test('persists synced Mac follow-up queues across SQLite reopen with owner isolation and monotonic timestamps', (t) => {
  const dir = mkdtempSync(join(tmpdir(), 'kg-mac-queue-'));
  t.after(() => rmSync(dir, { recursive: true, force: true }));
  const path = join(dir, 'state.sqlite');
  let db = new DatabaseSync(path);
  let store = new WorkspaceChats(db, async () => ({ status: 'completed', thread: randomUUID(), reply: 'ok' }));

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

  // Reopen SQLite file and confirm durability.
  db.close();
  db = new DatabaseSync(path);
  store = new WorkspaceChats(db, async () => ({ status: 'completed', thread: randomUUID(), reply: 'ok' }));
  assert.deepEqual(store.readQueue('alice', localChat).items.map((i) => i.text), ['First local follow-up', 'Uncertain item']);

  // Newer empty tombstone clears items and blocks older resurrection.
  const cleared = store.syncQueue('alice', localChat, { paused: false, updatedAtMs: 3000, items: [] });
  assert.equal(cleared.applied, true);
  assert.deepEqual(store.readQueue('alice', localChat).items, []);
  assert.equal(
    store.syncQueue('alice', localChat, { paused: false, updatedAtMs: 2500, items: [{ id: 'old', text: 'stale' }] }).applied,
    false,
  );
  db.close();
});
