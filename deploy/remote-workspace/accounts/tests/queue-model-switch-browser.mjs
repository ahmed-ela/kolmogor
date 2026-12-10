// Run after npm run build. Exercises real accountServer + built iPhone shell (public/iphone.html + public/chat.js)
// for mid-response model switching, follow-up queueing, and revived Mac mirrored turns.
import assert from 'node:assert/strict';
import crypto from 'node:crypto';
import { once } from 'node:events';
import net from 'node:net';
import { Duplex } from 'node:stream';
import { chromium } from 'playwright-core';
import { Accounts } from '../identity.mjs';
import { ConnectionProfiles } from '../profiles.mjs';
import { accountServer } from '../server.mjs';

const reservation = net.createServer();
reservation.listen(0, '127.0.0.1');
await once(reservation, 'listening');
const port = reservation.address().port;
await new Promise((resolve) => reservation.close(resolve));
const origin = 'http://127.0.0.1:' + port;
const accounts = new Accounts(':memory:');

let inFlight = 0;
let maxConcurrent = 0;
const chatCalls = [];
const proAccounts = new Map();
const turn1Started = Promise.withResolvers();
const releaseTurn1 = Promise.withResolvers();

const server = accountServer({
  origin,
  accounts,
  google: {
    url: ({ state }) => origin + '/oauth/callback?code=fixture&state=' + state,
    verify: async (_, tx) => ({
      sub: 'fixture-queue-switch',
      email: 'owner@example.invalid',
      email_verified: true,
      nonce: tx.nonce,
    }),
  },
  broker: {
    async call(_workspace, action, provider) {
      const proAccount = proAccounts.get(_workspace);
      if (provider === 'codex' && proAccount) {
        if (action === 'chat-models') return { account:proAccount,plan:'pro',models:[{id:'gpt-6.2-astra',name:'GPT-6.2-Astra'}] };
        if (action === 'chat-usage') return {account:proAccount,usage:{rateLimits:{primary:{
          usedPercent: proAccount === 'available@example.com' ? 12 : 100
        }}}};
      }
      if (action === 'chat-models' && provider === 'gemini') {
        return { models: [{ id: 'gemini/gemini-fixture', name: 'Gemini Fixture' }] };
      }
      if (action === 'chat-models' && provider === 'claude') {
        return { models: [] };
      }
      if (action === 'chat-models') {
        return {
          plan: 'pro',
          models: [
            { id: 'fixture-a', name: 'Fixture A', isDefault: true },
            { id: 'fixture-b', name: 'Fixture B', isDefault: false },
          ],
        };
      }
      if (action === 'ensure') return { ready: true };
      if (action === 'status') {
        return { ready: true, providers: { codex: 'connected', claude: 'disconnected', antigravity: 'connected', chrome: 'ready' } };
      }
      return {};
    },
    async chat(_owner, { prompt, model }, onDelta) {
      inFlight++;
      maxConcurrent = Math.max(maxConcurrent, inFlight);
      chatCalls.push({ prompt, model });
      try {
        if (prompt === 'First turn') {
          onDelta('Working on turn 1...');
          turn1Started.resolve();
          await releaseTurn1.promise;
          return { status: 'completed', thread: '10000000-0000-4000-8000-000000000011', model, reply: 'Turn 1 complete.' };
        }
        return {
          status: 'completed',
          thread: '20000000-0000-4000-8000-000000000022',
          model,
          reply: `Handled by ${model}: ${prompt}`,
        };
      } finally {
        inFlight--;
      }
    },
    async display() {
      return new Duplex({ read() {}, write(_, __, done) { done(); } });
    },
  },
});

server.listen(port, '127.0.0.1');
await once(server, 'listening');

const macChrome = '/Applications/Google Chrome.app/Contents/MacOS/Google Chrome';
let browser;
try {
  browser = await chromium.launch({
    executablePath:
      process.env.CHROME_BIN || (process.platform === 'darwin' ? macChrome : '/usr/bin/google-chrome'),
    headless: true,
  });
  const context = await browser.newContext({
    viewport: { width: 390, height: 844 },
    isMobile: true,
    hasTouch: true,
    userAgent: 'Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 Mobile/15E148 KolmogorPhoneUI/1',
  });
  const page = await context.newPage();
  page.setDefaultTimeout(10_000);

  const pageErrors = [];
  const apiRequests = [];
  page.on('pageerror', (err) => pageErrors.push(err.message));
  page.on('request', (req) => {
    const url = new URL(req.url());
    if (url.origin === origin && url.pathname.startsWith('/api/agents/')) {
      apiRequests.push({ method: req.method(), path: url.pathname });
    }
  });
  await page.route('**/*', async (route) => {
    if (new URL(route.request().url()).origin === origin) await route.continue();
    else await route.abort();
  });

  // 1. Sign in & open a new agent on the real iPhone shell
  await page.goto(origin);
  await page.getByRole('link', { name: 'Sign in with Google' }).click();
  await page.locator('#new-chat').waitFor({ state: 'visible' });
  await page.locator('#new-chat').click();
  await page.locator('#new-agent-name').fill('Queue Switch Agent');
  await page.locator('#new-agent-form button[type="submit"]').click();

  const picker = page.locator('#chat-model');
  const input = page.locator('#chat-input');
  const sendBtn = page.locator('#chat-send');
  await page.waitForFunction(() => document.querySelector('#chat-model')?.value === 'fixture-a');

  // 2. Send Turn 1 and wait until it is actively streaming on the server
  await input.fill('First turn');
  await sendBtn.click();
  await turn1Started.promise;
  await page.locator('#live-reply').filter({ hasText: 'Working on turn 1...' }).waitFor();
  assert.equal(await input.getAttribute('placeholder'), 'Queue a message');

  // 3. Switch model mid-response (Codex -> Gemini) and verify picker does NOT revert
  const patchDone = page.waitForResponse(
    (res) => res.request().method() === 'PATCH' && /^\/api\/agents\/[0-9a-f-]+$/.test(new URL(res.url()).pathname) && res.status() === 200,
  );
  await picker.selectOption('gemini/gemini-fixture');
  await patchDone;
  assert.equal(await picker.inputValue(), 'gemini/gemini-fixture');

  // 4. Send follow-up while Turn 1 is still running -> MUST queue (NOT POST /messages immediately!)
  const messagePostsBefore = apiRequests.filter((r) => r.method === 'POST' && r.path.endsWith('/messages')).length;
  const queuePostsBefore = apiRequests.filter((r) => r.method === 'POST' && r.path.endsWith('/queue')).length;

  await input.fill('Second turn after model switch');
  assert.equal(await sendBtn.getAttribute('aria-label'), 'Queue message');
  await sendBtn.click();

  await page.locator('#chat-queue').waitFor({ state: 'visible' });
  await page.locator('#queued-prompts').getByText('Second turn after model switch', { exact: true }).waitFor();

  const messagePostsAfter = apiRequests.filter((r) => r.method === 'POST' && r.path.endsWith('/messages')).length;
  const queuePostsAfter = apiRequests.filter((r) => r.method === 'POST' && r.path.endsWith('/queue')).length;
  assert.equal(messagePostsAfter, messagePostsBefore, 'Follow-up must not POST /messages while responding');
  assert.equal(queuePostsAfter, queuePostsBefore + 1, 'Follow-up must persist to synced queue');
  assert.equal(chatCalls.length, 1, 'Broker must not start Turn 2 before Turn 1 finishes');
  assert.equal(await picker.inputValue(), 'gemini/gemini-fixture');

  // 5. Release Turn 1 -> Turn 2 auto-drains on the switched Gemini model, picker stays on Gemini
  releaseTurn1.resolve();
  await page.getByText('Turn 1 complete.', { exact: true }).waitFor();
  await page.getByText('Handled by gemini/gemini-fixture: Second turn after model switch', { exact: true }).waitFor();
  await page.locator('#chat-queue').waitFor({ state: 'hidden' });

  assert.equal(maxConcurrent, 1, 'Turns within one chat must stay strictly serialized');
  assert.deepEqual(chatCalls, [
    { prompt: 'First turn', model: 'fixture-a' },
    { prompt: 'Second turn after model switch', model: 'gemini/gemini-fixture' },
  ]);
  assert.equal(await picker.inputValue(), 'gemini/gemini-fixture');

  // 6. Scenario 2: Prematurely retired Mac turn revived by live mirror update restores working state & queues follow-up
  const { agentId, chatId } = await page.evaluate(() => {
    const id = localStorage.getItem('kolmogor.activeAgent') || localStorage.getItem('kolmogor.agent');
    return { agentId: id };
  }).then(async ({ agentId }) => {
    const row = accounts.db.prepare('SELECT id, active_chat_id AS chatId FROM workspace_agents WHERE deleted=0 LIMIT 1').get();
    return { agentId: agentId || row.id, chatId: row.chatId };
  });
  const macReq = crypto.randomUUID();
  const cookies = await context.cookies();
  const cookieHeader = cookies.map((c) => `${c.name}=${c.value}`).join('; ');

  // Insert an aged Mac-mirrored working turn (>3 min stale, no in-memory heartbeat) and reload mobile page
  // so GET /api/agents/:id/chats/:chatId exercises real retireStaleMacMirrors().
  const ownerRow = accounts.db.prepare('SELECT owner FROM workspace_agents WHERE id=?').get(agentId);
  const staleTs = Date.now() - 240_000;
  accounts.db
    .prepare(
      `INSERT INTO workspace_turns(owner, chat, request, fingerprint, prompt, requested_model, model, state, source, started_at, updated_at)
       VALUES(?, ?, ?, ?, 'Long Mac turn', 'gemini/gemini-fixture', 'gemini/gemini-fixture', 'working', 'mac', ?, ?)`,
    )
    .run(ownerRow.owner, chatId, macReq, 'fp-stale-mac-' + macReq, staleTs - 10_000, staleTs);
  await page.reload();
  await page.getByText('Mac disconnected before finishing this reply.', { exact: true }).waitFor();
  assert.equal(await input.getAttribute('placeholder'), 'Message');

  // Mac sends a live mirror update -> server revives working turn and Mobile immediately returns to Queue mode
  const mirrorReviveRes = await fetch(`${origin}/api/agents/${agentId}/chats/${chatId}/turns/${macReq}/mirror`, {
    method: 'PATCH',
    headers: { 'content-type': 'application/json', origin, cookie: cookieHeader, 'x-kolmogor-client-id': 'mac-test' },
    body: JSON.stringify({
      state: 'working',
      reply: 'Mac is still working cleanly.',
      activity: [{ id: 'tool-35', kind: 'tool', title: 'Tool 35', body: 'ok', status: 'succeeded' }],
    }),
  });
  assert.equal(mirrorReviveRes.status, 200);

  await page.locator('#live-reply').filter({ hasText: 'Mac is still working cleanly.' }).waitFor();
  await page.waitForFunction(() => document.querySelector('#chat-input')?.getAttribute('placeholder') === 'Queue a message');

  // Switch model to fixture-b while revived Mac turn is running and send follow-up -> MUST queue, NOT invoke server broker!
  await picker.selectOption('fixture-b');
  await input.fill('Wait for Mac to finish');
  await sendBtn.click();
  await page.locator('#chat-queue').waitFor({ state: 'visible' });
  await page.locator('#queued-prompts').getByText('Wait for Mac to finish', { exact: true }).waitFor();
  assert.equal(chatCalls.length, 2, 'Queued message during revived Mac turn must not run concurrently on server');

  const profiles = new ConnectionProfiles(accounts.db);
  for (const email of ['available@example.com','exhausted@example.com']) {
    const {id} = profiles.addProvider(ownerRow.owner,'codex',email);
    proAccounts.set(profiles.namespace(ownerRow.owner,id),email);
  }
  await page.reload();
  const available = picker.locator('optgroup[label="available@example.com · PRO"] option');
  const exhausted = picker.locator('optgroup[label="exhausted@example.com · PRO"] option');
  await available.waitFor({state:'attached'});
  assert.match(await available.textContent(), /88% left/);
  assert.match(await exhausted.textContent(), /0% left/);
  assert.equal(await exhausted.isDisabled(),true);
  const selected = await available.getAttribute('value');
  const saved = page.waitForResponse(res => res.request().method() === 'PATCH' &&
    res.url().endsWith('/api/agents/' + agentId) && res.status() === 200);
  await picker.selectOption(selected);
  await saved;
  await page.reload();
  await page.waitForFunction(value => document.querySelector('#chat-model')?.value === value, selected);
  assert.equal(accounts.db.prepare('SELECT codex_profile FROM workspace_chats WHERE id=?').get(chatId).codex_profile,
    selected.split(':')[0]);

  assert.deepEqual(pageErrors, [], 'No page errors during mobile model-switch queueing flow');
  console.log('Verified mobile mid-response model switch, follow-up queueing, switched-model drain, and revived Mac turn queueing.');
} finally {
  await browser?.close();
  server.closeAllConnections();
  await new Promise((resolve) => server.close(resolve));
  accounts.db.close();
}
