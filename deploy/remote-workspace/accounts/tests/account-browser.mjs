// Runs against a disposable account database. No provider credentials or external network required.
import assert from 'node:assert/strict';
import { once } from 'node:events';
import net from 'node:net';
import {createServer} from 'node:http';
import { Duplex } from 'node:stream';
import { chromium } from 'playwright-core';
import { workspaceAccount } from '../browser-account.cjs';
import { Accounts, workspaceFor } from '../identity.mjs';
import { ConnectionProfiles } from '../profiles.mjs';
import { accountServer } from '../server.mjs';
import actions from '../browser-action.cjs';

const reservation = net.createServer();
reservation.listen(0, '127.0.0.1');
await once(reservation, 'listening');
const port = reservation.address().port;
await new Promise((resolve) => reservation.close(resolve));
const origin = 'http://127.0.0.1:' + port;
const chooser = createServer((req,res) => {
  const state = new URL(req.url,'http://localhost').searchParams.get('state');
  const callback = origin + '/oauth/callback?code=work&amp;state=' + encodeURIComponent(state);
  res.writeHead(200,{'Content-Type':'text/html'});
  res.end('<h1>Choose an account</h1><a href="'+callback+'">work@example.invalid</a>');
});
chooser.listen(0,'127.0.0.1');
await once(chooser,'listening');
const chooserOrigin = 'http://oauth.localhost:' + chooser.address().port;
const accounts = new Accounts(':memory:');
const providers = { codex: 'disconnected', claude: 'disconnected', antigravity: 'disconnected', chrome: 'ready' };
const starts = [];
const primary = workspaceFor('fixture'), viewers = [], authorizations = [];
const connectedSlots = new Map();
function slot(workspace) {
  const profiles = new ConnectionProfiles(accounts.db);
  return accounts.db.prepare('SELECT owner,provider,profile,email FROM provider_accounts').all().find(p=>profiles.namespace(p.owner,p.profile)===workspace);
}
let second, showGoogleChooser = false;
const streamIntro = '## Plan\n\n- **First**\n- Second\n\n```text\n  two';
const streamPrompt = '**A streamed fixture**';
const streamRest = ' spaces\n```\n\n> A note with `code` and [docs](https://example.com/).'
  + '\n\n| Fruit | Count |\n|---|---:|\n| Pear | 2 |\n\n<i>literal</i> ![sample](https://example.com/sample.png)';
const firstChunk = Promise.withResolvers();
const lastChunk = Promise.withResolvers();
let sendCount = 0, push;
const offlineGate = Promise.withResolvers(), offlineDone = Promise.withResolvers(), offlineCalls = [];
let executed = 0;
const observedTab = {tab:'fixture-observed-id',url:'https://github.com/login'};
const handoffs = [], statusChecks = [], mobileLayouts = [], viewportChanges = [];
const viewerKeyDowns = [];
const viewerClicks = [];
let sheetStep = {host:'github.com',step:'github-passkey'};
let signInTabAvailable = true;
const finishRedirectedTurn = Promise.withResolvers();

const server = accountServer({
  origin,
  accounts,
  google: {
    url: ({ state }) => (showGoogleChooser ? chooserOrigin + '/?state=' : origin + '/oauth/callback?code=fixture&state=') + state,
    verify: async (code, tx) => ({
      sub: code,
      email: code === 'fixture' ? 'owner@example.invalid' : 'work@example.invalid',
      email_verified: true,
      nonce: tx.nonce,
    }),
  },
  broker: {
    async call(workspace, action, provider, code, data) {
      if (action === 'browser-view-size') {
        assert.equal(workspace,mobileLayouts.at(-1).workspace);
        assert.equal(data.view,mobileLayouts.at(-1).view);
        viewportChanges.push(data);
        return {ready:true};
      }
      if (action === 'browser-sign-in-status') {
        assert.equal(slot(workspace)?.provider,'codex');
        assert.deepEqual(data,observedTab);
        statusChecks.push(workspace);
        const view = mobileLayouts.at(-1);
        if (view && sheetStep?.step === 'github-sms') {
          const {width,height} = viewportChanges.at(-1) ?? view;
          return {ready:true,status:{...sheetStep,keyboardField:{width,height,left:20,top:8,right:250,bottom:48}}};
        }
        return sheetStep ? {ready:true,status:sheetStep} : {ready:false};
      }
      if (action === 'browser-sign-in') {
        assert.equal(slot(workspace)?.provider,'codex');
        assert.deepEqual(data,observedTab);
        handoffs.push(workspace);
        return {ready:signInTabAvailable,password:'fixture-viewer',inset:90};
      }
      const binding = slot(workspace);
      if (action === 'chat-usage') {
        if (provider !== 'codex') return {};
        return {account:binding ? connectedSlots.get(workspace) : undefined,usage:{rateLimitsByLimitId:{
          codex:{primary:{usedPercent:binding ? 87 : 38,windowDurationMins:300}},
          'fixture-b':{primary:{usedPercent:100,windowDurationMins:300}},
        }}};
      }
      if (binding) {
        const actual = connectedSlots.get(workspace);
        if (action==='ensure') return {ready:true};
        if (action==='status') return {ready:true,providers:{[binding.provider]:actual ? 'connected':'disconnected'}};
        assert.equal(provider,binding.provider);
        if (action==='identity') return {account:actual};
        if (action==='start' || action==='switch') {
          return {url:provider==='codex'?'https://auth.openai.com/codex/device':'https://claude.ai/oauth/authorize',message:'Approve the synthetic account.'};
        }
        if (action==='chat-models') return {account:actual,models: actual ? [{id:provider==='codex'?'personal-model':'claude/claude-fixture',name:'Account model'}] : []};
        throw Error('Unexpected operation');
      }
      if (workspace !== primary) {
        second ??= workspace;
        assert.equal(workspace, second);
        if (action === 'chat-models') return {models:provider === 'gemini' ? [{id:'gemini/secondary-model',name:'Secondary Model'}] : []};
        if (action === 'ensure') return {ready:true};
        if (action === 'status') return {ready:true,providers:{codex:'disconnected',claude:'disconnected',antigravity:'disconnected',chrome:'ready'}};
        if (action === 'start' && provider === 'chrome') return {password:'fixture-secondary'};
        if (action === 'authorize') { authorizations.push([workspace,provider]); return {password:'fixture-secondary'}; }
      }
      if (action === 'chat-models' && provider === 'claude') return {models:[{id:'claude/claude-fixture',name:'Claude Fixture'}]};
      if (action === 'chat-models' && provider === 'gemini') return {models:[{id:'gemini/gemini-fixture',name:'Gemini Fixture'}]};
      if (action === 'chat-models') return {plan:'pro',models:[
        {id:'fixture-a', name:'Fixture A', isDefault:true}, {id:'fixture-b', name:'Fixture B', isDefault:false}
      ]};
      if (action === 'ensure') return { ready: true };
      if (action === 'status') return { ready: true, providers };
      if (action === 'code') {
        assert.ok(['claude', 'antigravity'].includes(provider));
        assert.equal(code, 'fixture-' + provider);
        providers[provider] = 'connected';
        return { submitted: true };
      }
      starts.push(provider);
      if (provider === 'chrome') return { password: 'fixture' };
      providers[provider] = 'pending';
      return {
        url:
          provider === 'codex'
            ? 'https://auth.openai.com/codex/device'
            : provider === 'claude' ? 'https://claude.ai/oauth/authorize?fixture' : 'https://accounts.google.com/o/oauth2/auth?fixture',
        ...(provider === 'codex' && {userCode:'AB12-CD34'}),
        acceptsCode: provider !== 'codex',
        message: 'Approve the synthetic connection.',
      };
    },
    async tool(_owner, action) {
      if (action.tool === 'browser_tabs') {
        assert.equal(_owner,primary);
        return {ok:true,output:'primary-browser-inventory'};
      }
      if (action.tool === 'browser_read') {
        assert.equal(slot(_owner)?.provider,'codex');
        assert.deepEqual(action,{tool:'browser_read',...observedTab});
        return {ok:false,signInRequired:true,output:'Private sign-in page.'};
      }
      assert.deepEqual(action,{tool:'terminal',command:'printf fixture'});
      executed++;
      return {ok:true,output:'terminal-receipt-39'};
    },
    async chat(owner,{thread,prompt,toolResult,model,context,expectedEmail}, onDelta,signal) {
      if (prompt === 'Pause the fixture') {
        onDelta('Saved partial text');
        await new Promise(resolve=>signal.addEventListener('abort',resolve,{once:true}));
        onDelta(' late');
        return {status:'paused'};
      }
      if (prompt === 'After pausing') return {status:'completed',model,thread:crypto.randomUUID(),reply:'Continued'};
      if (slot(owner)) {
        assert.equal(expectedEmail,connectedSlots.get(owner));
        if (prompt === 'Check Primary Chrome') return {status:'action',model,account:expectedEmail,thread,action:{tool:'browser_tabs'}};
        if (toolResult?.output.includes('primary-browser-inventory')) return {status:'completed',model,account:expectedEmail,thread,reply:'Checked Primary Chrome.'};
        if (prompt === 'Check the redirected tab') return {status:'action',model,account:expectedEmail,thread,action:{tool:'browser_read',...observedTab}};
        if (toolResult) {
          await finishRedirectedTurn.promise;
          return {status:'completed',model,account:expectedEmail,thread,reply:'Finish the sign-in.'};
        }
        return {status:'completed',thread:thread || crypto.randomUUID(),model,account:expectedEmail,reply:'Reply from '+model};
      }
      if (prompt === 'Confirm second profile') {
        assert.equal(owner,second); assert.equal(model,'gemini/secondary-model');
        return {status:'completed',thread:crypto.randomUUID(),model,reply:'Account two replied'};
      }
      assert.equal(owner,primary);
      const session = '10000000-0000-4000-8000-000000000003';
      if (prompt === 'An exhausted account fixture') return {status:'usage_limit',thread:session};
      if (prompt === 'Run the approval fixture')
        return {status:'action',model,thread:session,action:{tool:'terminal',command:'printf fixture'}};
      if (toolResult) {
        assert.equal(thread,session); assert.ok(toolResult.output.includes('terminal-receipt-39'));
        return {status:'completed',model,thread,reply:'Received terminal-receipt-39'};
      }
      if (prompt.startsWith('Offline queue ')) {
        offlineCalls.push(prompt);
        if (prompt === 'Offline queue first') await offlineGate.promise;
        else assert.equal(thread,session);
        if (prompt === 'Offline queue third') offlineDone.resolve();
        return {status:'completed',model,thread:session,reply:'Finished: '+prompt};
      }
      if (prompt === streamPrompt) {
        sendCount++;
        push = onDelta;
        onDelta(streamIntro);
        firstChunk.resolve();
        await lastChunk.promise;
        return {status:'completed',thread:session,model,reply:streamIntro+streamRest};
      }
      if (prompt === 'A long layout fixture')
        return { status:'completed', thread:session, model, reply:'A readable paragraph on a narrow screen. '.repeat(240) };
      if (model==='gemini/gemini-fixture') {
        assert.equal(thread,null);
        assert.deepEqual(JSON.parse(context).turns.map(row=>row.reply),['Stored','I remember']);
        return {status:'completed',model,thread:'20000000-0000-4000-8000-000000000003',reply:'Gemini remembers'};
      }
      if (thread) assert.equal(thread,session);
      assert.equal(prompt,thread ? 'Recall it' : 'Remember the fixture');
      assert.equal(model,thread ? 'fixture-b' : 'fixture-a');
      return {status:'completed',thread:session,model,reply:thread ? 'I remember' : 'Stored'};
    },
    async display(workspace,layout) {
      if (layout) mobileLayouts.push({workspace,...layout});
      viewers.push(workspace);
      if (layout) {
        // Offline RFB 3.8 fixture. A real canvas and keyboard only become usable
        // after version negotiation, security selection and ServerInit.
        const initialized = Buffer.alloc(24);
        initialized.writeUInt16BE(layout.width,0);
        initialized.writeUInt16BE(layout.height+90,2); // framebuffer includes the cropped Chrome toolbar
        Buffer.from([32,24,0,1,0,255,0,255,0,255,16,8,0]).copy(initialized,4);
        const handshake = [Buffer.from([1,1]),Buffer.alloc(4),initialized];
        const peer = new Duplex({
          read() {},
          write(bytes,encoding,done) {
            if (handshake.length) this.push(handshake.shift());
            // Standard RFB KeyEvent from this offline viewer, after ServerInit.
            else if (bytes.length === 8 && bytes[0] === 4 && bytes[1] === 1) viewerKeyDowns.push(bytes.readUInt32BE(4));
            else if (bytes.length === 6 && bytes[0] === 5) {
              const x=bytes.readUInt16BE(2), y=bytes.readUInt16BE(4);
              if (bytes[1] === 1 || viewerClicks.at(-1)?.down)
                viewerClicks.push({down:bytes[1] === 1,x,y});
            }
            done();
          },
        });
        peer.push(Buffer.from('RFB 003.008\n'));
        return peer;
      }
      return new Duplex({
        read() {},
        write(_, __, done) {
          done();
        },
      });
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
    args:['--host-resolver-rules=MAP oauth.localhost 127.0.0.1'],
  });
  const phone = process.argv.includes('--iphone');
  const client = await browser.newContext({ viewport: { width:390, height:720 }, isMobile:true, hasTouch:true,
    ...(phone && {userAgent:'Mozilla/5.0 (iPhone) Mobile KolmogorPhoneUI/1'}) });
  const page = await client.newPage();
  const touch = phone && await client.newCDPSession(page);
  async function swipe(points, end = 'touchEnd') {
    for (const [index, [x, y]] of points.entries()) {
      await touch.send('Input.dispatchTouchEvent', { type: index ? 'touchMove' : 'touchStart', touchPoints: [{x,y}] });
    }
    await touch.send('Input.dispatchTouchEvent', { type: end, touchPoints: [] });
  }
  for (const [agent, expected] of [
    ['Mozilla/5.0 (iPhone) Mobile Safari/605.1', false],
    ['Mobile KolmogorProviderSheet/1', false],
    ['KolmogorPhoneUI/10', false],
    ['Mobile KolmogorProviderSheet/1 KolmogorPhoneUI/1', true],
  ]) {
    const response = await fetch(origin, {headers:{'User-Agent':agent}});
    assert.equal(response.headers.get('vary'), 'User-Agent');
    assert.equal((await response.text()).includes('href="/iphone.css"'), expected);
  }
  async function fits(target) {
    const bounds = await target.boundingBox();
    assert.ok(bounds && bounds.width >= 44 && bounds.height >= 44, '44px touch target');
    const view = await page.evaluate(() => ({ w:document.documentElement.clientWidth,
      h:window.visualViewport.height, scroll:document.documentElement.scrollWidth }));
    assert.ok(view.scroll <= view.w, 'No horizontal page scrolling');
    assert.ok(bounds.x >= 0 && bounds.x + bounds.width <= view.w + 1 &&
      bounds.y >= -1 && bounds.y + bounds.height <= view.h + 1, JSON.stringify({target:await target.getAttribute('id'),bounds,view}));
  }
  await page.route('**/*', async (route) => {
    if ([origin,chooserOrigin].includes(new URL(route.request().url()).origin)) await route.continue();
    else await route.abort();
  });
  await page.goto(origin);
  await page.getByRole('link', { name: 'Sign in with Google' }).click();
  const chats = page.getByRole('button',{name:'Chats',exact:true});
  const connections = page.getByRole('button',{name:'Connections',exact:true});
  const newChat = page.getByRole('button',{name:'New chat'});
  const input = page.getByLabel('Message',{exact:true});
  const back = page.getByRole('button',{name:'All chats'});
  const send = page.getByRole('button',{name:'Send',exact:true});
  await page.getByRole('heading',{name:'No chats yet'}).waitFor();
  for (const width of [320,390,1024]) {
    await page.setViewportSize({width,height:700});
    for (const target of [newChat, chats, connections]) await fits(target);
  }
  await page.setViewportSize({width:390,height:720});
  await newChat.click();
  if (phone) {
    const late = Promise.withResolvers(), started = Promise.withResolvers();
    const usage = page.getByRole('button',{name:'Fixture A usage. 62% left'});
    await usage.tap();
    await page.getByRole('region',{name:'Fixture A usage'}).getByText('62% left').waitFor();
    assert.ok((await usage.boundingBox()).width >= 44);
    await page.keyboard.press('Escape');
    const model = page.getByLabel('Model',{exact:true});
    await model.selectOption('fixture-b');
    await page.getByRole('button',{name:'Fixture B usage. 0% left'}).waitFor();
    await page.route('**/api/chats/usage?model=fixture-a&*',async route => {
      started.resolve();
      await late.promise;
      await route.fulfill({json:{windows:[{label:'Weekly',remaining:91}]}});
    });
    await model.selectOption('fixture-a');
    await started.promise;
    await model.selectOption('fixture-b');
    await page.getByRole('button',{name:'Fixture B usage. 0% left'}).waitFor();
    const delivered = page.waitForResponse(r=>r.url().includes('/usage?model=fixture-a'));
    late.resolve();
    await (await delivered).finished();
    assert.equal(await page.locator('#model-usage').getAttribute('aria-label'),'Fixture B usage. 0% left');
    await page.unroute('**/api/chats/usage?model=fixture-a&*');
    await model.selectOption('fixture-a');
  } else assert.equal(await page.locator('#model-usage').isVisible(),false);
  await input.fill('Unsent draft');
  if (phone) {
    await swipe([[150,300],[300,300]]);           // Starts inside the page.
    await swipe([[5,300],[12,250],[14,180]]);    // Vertical scroll from the edge.
    await swipe([[5,300],[50,300]]);             // Too short.
    await swipe([[5,300],[160,300],[25,300]]);   // Reversed before release.
    await swipe([[5,300],[130,300]], 'touchCancel');
    assert.equal(await input.inputValue(), 'Unsent draft');
    assert.ok(await back.isVisible());
    await swipe([[5,300],[65,301],[150,303]]);
    await connections.waitFor();
    await swipe([[5,300],[140,300]]);
    assert.equal(await chats.getAttribute('aria-current'),'page','Back at the chat list stays in the workspace');
  } else await back.click();
  await connections.click();
  await page.getByText('owner@example.invalid', { exact:true }).waitFor();
  assert.equal(await connections.getAttribute('aria-current'),'page');
  await chats.click();
  await newChat.click();
  assert.equal(await input.inputValue(),'Unsent draft');
  assert.equal(await input.evaluate(el=>el===document.activeElement),true);
  await back.click();
  await page.getByRole('button',{name:'New chat'}).click();
  await page.getByLabel('Message',{exact:true}).fill('Remember the fixture');
  await page.getByRole('button',{name:'Send',exact:true}).click();
  await page.getByText('Stored',{exact:true}).waitFor();
  const other = await browser.newPage();
  await other.goto(origin);
  await other.getByRole('link',{name:'Sign in with Google'}).click();
  await other.getByRole('button',{name:'Remember the fixture'}).click();
  await other.getByRole('combobox',{name:'Model'}).selectOption('fixture-b');
  await other.getByLabel('Message',{exact:true}).fill('Recall it');
  await other.getByRole('button',{name:'Send',exact:true}).click();
  await other.getByText('I remember',{exact:true}).waitFor();
  await page.reload();
  await page.getByText('I remember',{exact:true}).waitFor();
  await page.getByText('Stored',{exact:true}).waitFor();
  await page.waitForFunction(() => document.querySelector('#chat-model').value === 'fixture-b');
  assert.deepEqual(await page.locator('.agent-message strong').allTextContents(),['fixture-a','fixture-b']);
  const picker=page.getByRole('combobox',{name:'Model'});
  assert.deepEqual(await picker.locator('optgroup').evaluateAll(gs=>gs.map(g=>g.label)),['Codex · Pro','Gemini','Claude']);
  await picker.selectOption('gemini/gemini-fixture');
  await input.fill('What does Gemini recall?');
  await send.click();
  await page.getByText('Gemini remembers',{exact:true}).waitFor();
  await page.reload();
  await page.waitForFunction(()=>document.querySelector('#chat-model')?.value==='gemini/gemini-fixture');
  await page.getByRole('button',{name:'All chats'}).click();
  await page.getByRole('button',{name:'Remember the fixture'}).waitFor();
  assert.equal(await page.locator('#chat-list button').count(),1);
  await other.close();
  await newChat.click();
  await input.fill(streamPrompt);
  await send.click();
  await firstChunk.promise;
  const partial = page.locator('#live-reply');
  await partial.getByText(/two/).last().waitFor();
  assert.equal(await partial.getByRole('heading',{name:'Plan',level:2}).count(),1,
    'A Markdown heading in the first live delta is a heading');
  assert.equal(await partial.locator('li strong').textContent(),'First');
  assert.equal(await page.getByRole('status').filter({hasText:'Codex is replying'}).count(),1);
  await page.reload();
  await partial.getByRole('heading',{name:'Plan'}).waitFor();
  assert.match(await partial.locator('pre code').textContent(),/^  two\n?$/);
  const streaming = await chatGeometry();
  push(streamRest);
  await partial.getByRole('cell',{name:'Pear'}).waitFor();
  assert.equal((await chatGeometry()).headingTop, streaming.headingTop, 'Streaming keeps the header in place');
  lastChunk.resolve();
  const settled = page.locator('.agent-message:not(#live-reply)');
  async function checkFormattedReply() {
    await settled.getByRole('heading',{name:'Plan'}).waitFor();
    assert.equal(await settled.locator('ul li').count(),2);
    assert.ok(await settled.locator('ul').evaluate(list => parseFloat(getComputedStyle(list).marginTop) > 0));
    assert.equal(await settled.locator('ul').evaluate(list => getComputedStyle(list).listStyleType),'disc');
    assert.equal(await page.locator('.user-message div').last().textContent(),streamPrompt);
    assert.equal(await settled.locator('pre code').textContent(),'  two spaces\n');
    assert.equal(await settled.locator('blockquote code').textContent(),'code');
    assert.equal(await settled.getByRole('link',{name:'docs'}).getAttribute('href'),'https://example.com/');
    assert.equal(await settled.locator('tbody td').first().textContent(),'Pear');
    assert.equal(await settled.locator('i, img').count(),0);
    assert.ok((await settled.innerText()).includes('<i>literal</i>'));
  }
  await checkFormattedReply();
  await page.reload();
  await checkFormattedReply();
  assert.equal(sendCount,1);
  await back.click();
  console.log('Verified a real SSE preview before completion, reload and snapshot, a new delta and exactly one final reply.');
  await newChat.click();
  await input.fill('Offline queue first'); await send.click();
  await page.getByRole('status').filter({hasText:'is replying'}).waitFor();
  const observer = await page.context().newPage();
  await observer.goto(origin);
  await observer.getByRole('status').filter({hasText:'is replying'}).waitFor();
  for (const prompt of ['Offline queue second','Offline queue third']) {
    await input.fill(prompt);
    await page.getByRole('button',{name:'Queue message',exact:true}).click();
    await page.locator('#queued-prompts').getByText(prompt,{exact:true}).waitFor();
    await observer.locator('#queued-prompts').getByText(prompt,{exact:true}).waitFor();
  }
  await observer.close();
  assert.deepEqual(offlineCalls,['Offline queue first']);
  // Unload the UI, disconnect the client, and give the server no further requests.
  await page.goto('about:blank');
  await page.context().setOffline(true);
  offlineGate.resolve();
  await Promise.race([offlineDone.promise, new Promise((_,reject) => {
    const timer=setTimeout(()=>reject(Error('Queue did not drain offline')),5000);
    timer.unref();
  })]);
  assert.deepEqual(offlineCalls,['Offline queue first','Offline queue second','Offline queue third']);
  await page.context().setOffline(false);
  await page.goto(origin);
  for (const prompt of offlineCalls) await page.getByText('Finished: '+prompt,{exact:true}).waitFor();
  assert.equal(await page.locator('#chat-queue').isVisible(),false);
  await back.click();
  console.log('Verified the acknowledged queue drains in order with the client page unloaded and offline; all three replies survive reopening.');
  console.log('Verified fresh workspace, two independent signed-in clients, both turns on one chat and reload.');
  await newChat.click();
  await input.fill('An exhausted account fixture');
  await send.click();
  const quota = page.getByText(/reached its Codex usage limit/);
  await quota.waitFor();
  await page.reload();
  await quota.waitFor();
  await back.click();
  await newChat.click();
  await input.fill('A long layout fixture');
  await send.click();
  await page.locator('.agent-message').waitFor();
  // Put a second, visually hidden speaker label below a long reply.
  await input.fill('A long layout fixture');
  await send.click();
  await page.locator('.agent-message').nth(1).waitFor();
  async function chatGeometry() {
    return page.evaluate(() => {
      const root = document.scrollingElement, transcript = document.querySelector('#conversation');
      return { pageHeight:root.scrollHeight, viewport:root.clientHeight, pageTop:window.scrollY,
        headingTop:document.querySelector('#chat-heading').getBoundingClientRect().top,
        transcriptTop:transcript.scrollTop };
    });
  }
  const openChat = await chatGeometry();
  assert.ok(openChat.pageHeight <= openChat.viewport + 1, 'Only the transcript should overflow');
  if (phone) {
    await input.focus();
    await page.setViewportSize({width:390,height:420});
    const typing = await chatGeometry();
    assert.equal(typing.headingTop,openChat.headingTop,'Opening the keyboard keeps the chat title in place');
    await page.setViewportSize({width:390,height:720});
  }
  await page.locator('#conversation').evaluate(el => { el.scrollTop = 150; });
  const reading = await chatGeometry();
  assert.equal(reading.transcriptTop,150);
  assert.equal(reading.pageTop,0);
  assert.equal(reading.headingTop,openChat.headingTop);
  await page.emulateMedia({colorScheme:'dark'});
  if (phone) {
    await page.waitForFunction(() => document.documentElement.classList.contains('dark'));
    assert.equal(await page.locator('html').getAttribute('data-ui'), 'iphone');
    assert.equal(await page.locator('#chat-input').evaluate(el => getComputedStyle(el).resize), 'none');
  }
  for (const viewport of [{width:320,height:360},{width:740,height:290},{width:1024,height:720}]) {
    await page.setViewportSize(viewport);
    await fits(back);
    await fits(page.getByRole('combobox',{name:'Model',exact:true}));
    if (phone) await fits(page.locator('#model-usage'));
    await fits(send);
    const transcript = page.locator('#conversation');
    await transcript.evaluate(el=>{ el.scrollTop=0; });
    assert.ok(await transcript.evaluate(el=>el.scrollHeight>el.clientHeight));
    await fits(send);
    assert.equal(await connections.isVisible(),false);
  }
  await page.setViewportSize({width:390,height:720});
  await page.emulateMedia({colorScheme:'light'});
  await back.click();
  if (phone) {
    await page.setViewportSize({width:390,height:360});
    const index = page.locator('#chat-index');
    const heading = page.locator('#chat-heading');
    const nav = page.locator('#destinations');
    const headerBefore = await heading.boundingBox();
    const navBefore = await nav.boundingBox();
    assert.equal(await page.locator('html').evaluate(el => getComputedStyle(el).overscrollBehaviorY), 'none',
      'Leaving a thread keeps the workspace from rubber-banding on iOS');
    await index.hover();
    await page.mouse.wheel(0, 180);
    await page.waitForFunction(() => document.querySelector('#chat-index').scrollTop > 0);
    assert.equal(await page.evaluate(() => window.scrollY), 0);
    assert.deepEqual(await heading.boundingBox(), headerBefore);
    assert.deepEqual(await nav.boundingBox(), navBefore);
    await page.setViewportSize({width:390,height:720});
  }
  await page.getByRole('button',{name:'Settings',exact:true}).click();
  const access=page.getByLabel('Workspace access');
  await page.waitForFunction(()=>!document.querySelector('#workspace-access').disabled);
  assert.equal(await access.inputValue(),'restricted');
  const chatsNav=page.getByRole('button',{name:'Chats',exact:true});
  for (const mode of ['deny','allow','full']) {
    if (mode === 'full') {
      await page.getByRole('button',{name:'Settings',exact:true}).click();
      await access.selectOption('full');
      await page.getByText('Saved.',{exact:true}).waitFor();
      await page.reload();
      await page.getByRole('button',{name:'Settings',exact:true}).click();
      await page.waitForFunction(()=>!document.querySelector('#workspace-access').disabled);
      assert.equal(await access.inputValue(),'full');
    }
    await chatsNav.click(); await newChat.click();
    await page.getByLabel('Chat provider').selectOption('gemini');
    await page.getByLabel('Model',{exact:true}).selectOption('gemini/gemini-fixture');
    await input.fill('Run the approval fixture'); await send.click();
    if (mode !== 'full') {
      await page.getByRole('button',{name:'Deny',exact:true}).waitFor();
      await page.reload();
      await page.getByRole('button',{name:mode==='deny'?'Deny':'Allow once',exact:true}).click();
    }
    await page.getByText(mode==='deny'?'Action declined. It did not run.':'Received terminal-receipt-39',{exact:true}).waitFor();
    assert.equal(executed,mode==='deny'?0:mode==='allow'?1:2);
    await back.click();
  }
  await connections.click();
  console.log('Verified phone, landscape and desktop layouts, persistent composer, navigation and draft.');
  await page.getByRole('button', { name: 'Connect all accounts' }).click();
  await page.getByRole('heading', { name: 'Codex CLI' }).waitFor();
  assert.equal(
    await page.getByRole('link', { name: 'Open OpenAI' }).getAttribute('href'),
    'https://auth.openai.com/codex/device'
  );
  await page.context().grantPermissions(['clipboard-read','clipboard-write'], {origin});
  await page.getByRole('button',{name:'Copy code',exact:true}).click();
  await page.getByText('Copied',{exact:true}).waitFor();
  assert.equal(await page.evaluate(()=>navigator.clipboard.readText()),'AB12-CD34');
  assert.equal(page.url(), origin + '/');
  assert.equal(page.context().pages().length,1);
  await page.getByRole('button', { name: 'Skip this account' }).click();
  await page.getByLabel('Authorization code').fill('fixture-claude');
  assert.equal(await page.getByRole('button',{name:'Copy code',exact:true}).isVisible(),false);
  assert.equal(await page.locator('#device-code').textContent(),'');
  await page.getByRole('button', { name: 'Submit code' }).click();
  await page.getByRole('heading', { name: 'Antigravity CLI' }).waitFor();
  await page.getByRole('link', { name: 'Open sign-in page' }).waitFor();
  assert.equal(await page.getByRole('link', { name: 'Open sign-in page' }).getAttribute('href'), 'https://accounts.google.com/o/oauth2/auth?fixture');
  await page.getByLabel('Authorization code').fill('fixture-antigravity');
  await page.getByRole('button', { name: 'Submit code' }).click();
  await page.getByRole('heading', { name: 'Workspace Chrome' }).waitFor();
  await page.locator('#screen canvas').waitFor({ state: 'attached' });
  assert.deepEqual(starts, ['codex', 'claude', 'antigravity', 'chrome']);
  providers.codex = 'connected';
  await page.locator('#close-view').click();
  const settings = page.getByRole('button',{name:'Settings',exact:true});
  await settings.click();
  await page.getByLabel('Provider',{exact:true}).selectOption('gemini');
  showGoogleChooser = true;
  await page.getByRole('link',{name:'Connect another Google account'}).click();
  assert.equal(new URL(page.url()).origin,chooserOrigin);
  await page.getByRole('heading',{name:'Choose an account'}).waitFor();
  await page.getByRole('link',{name:'work@example.invalid'}).click();
  await page.getByText('Connected work@example.invalid',{exact:true}).waitFor();
  showGoogleChooser = false;
  await page.getByRole('button',{name:'Manage connections'}).click();
  await page.waitForFunction(()=>document.querySelector('#connection-profile').selectedOptions[0]?.textContent==='work@example.invalid');
  await page.getByRole('button',{name:'Open browser',exact:true}).click();
  await page.locator('#screen canvas').waitFor({state:'attached'});
  await page.waitForFunction(() => !!document.querySelector('#screen canvas'));
  for (let i=0; i<100 && viewers.length<2; i++) await new Promise(resolve=>setTimeout(resolve,10));
  assert.deepEqual(viewers,[primary,second]);
  await page.locator('#close-view').click();
  await page.locator('#providers li').filter({hasText:'Antigravity'}).getByRole('button').click();
  await page.getByRole('button',{name:'Sign in with workspace Chrome'}).click();
  await page.locator('#screen canvas').waitFor({state:'attached'});
  assert.deepEqual(authorizations,[[second,'antigravity']]);
  await settings.click();
  const preferred=page.getByLabel('Account for new chats');
  assert.equal(await preferred.inputValue(),'primary');
  await preferred.selectOption({label:'work@example.invalid'});
  await page.getByText('Account for new chats saved.').waitFor();
  await chats.click(); await newChat.click();
  await page.getByLabel('Chat provider').selectOption('gemini');
  await page.getByLabel('Model',{exact:true}).selectOption('gemini/secondary-model');
  const accountPicker = page.getByLabel('Provider account',{exact:true});
  await accountPicker.selectOption({label:'Primary'});
  await picker.selectOption('gemini/gemini-fixture');
  await accountPicker.selectOption({label:'work@example.invalid'});
  await picker.selectOption('gemini/secondary-model');
  await input.fill('Confirm second profile'); await send.click();
  await page.getByText('Account two replied',{exact:true}).waitFor();
  await page.reload();
  await page.getByText('Account · work@example.invalid',{exact:true}).waitFor();
  await back.click();
  await page.getByRole('button',{name:'Remember the fixture'}).click();
  await page.getByText('Account · Primary',{exact:true}).waitFor();
  await picker.selectOption('fixture-b');
  await back.click();
  for (const [provider,name,model] of [['codex','OpenAI','personal-model'],['claude','Claude','claude/claude-fixture']]) {
    await settings.click();
    await page.getByLabel('Provider',{exact:true}).selectOption(provider);
    await page.getByRole('button',{name:'Connect another '+name+' account'}).click();
    await page.getByLabel('Account email').fill('same@example.invalid');
    await page.getByRole('button',{name:'Continue to sign in'}).click();
    await page.getByRole('link',{name:'Open sign-in page'}).waitFor();
    const profiles = new ConnectionProfiles(accounts.db);
    const id = profiles.list(primary,provider).profiles.find(p=>p.label==='same@example.invalid').id;
    const namespace = profiles.namespace(primary,id);
    connectedSlots.set(namespace,'wrong@example.invalid');
    await chats.click(); await newChat.click();
    await page.getByLabel('Chat provider').selectOption(provider);
    await accountPicker.selectOption(id);
    await picker.getByRole('option',{name:/different account/}).waitFor({state:'attached'});
    assert.equal(await send.isEnabled(),false);
    connectedSlots.set(namespace,'same@example.invalid');
    await page.getByRole('button',{name:'Reload models'}).click();
    await picker.selectOption(model);
    if (phone && provider === 'codex') await page.getByRole('button',{name:'Account model usage. 13% left'}).waitFor();
    await input.fill('hi'); await send.click();
    await page.getByText('Reply from '+model,{exact:true}).waitFor();
    await page.reload();
    await page.getByText('Account · same@example.invalid',{exact:true}).waitFor();
    if (provider === 'codex') {
      await input.fill('Check the redirected tab');
      await send.click();
      const priorViewport = page.viewportSize();
      await page.setViewportSize({...priorViewport,width:900});
      const handoffName = 'Continue sign-in for github.com';
      const handoff = page.locator('.sign-in-action').getByRole('button',{name:handoffName,exact:true});
      await handoff.waitFor();
      assert.equal(await page.getByText('Finish the sign-in.',{exact:true}).count(),0);
      assert.equal(await page.getByRole('button',{name:handoffName,exact:true}).count(),1);
      const launch = page.waitForResponse(r => r.url().endsWith('/sign-in') && r.request().method() === 'POST');
      await handoff.click();
      const sheet = page.getByRole('dialog');
      await sheet.getByRole('heading',{name:'Sign in to github.com'}).waitFor();
      assert.deepEqual(handoffs,[]);
      assert.deepEqual(statusChecks,[namespace]);
      assert.equal(await sheet.locator('canvas,input').count(),0);
      assert.equal(await sheet.getByRole('link',{name:'Continue on this device'}).count(),0);
      const recheck = sheet.getByRole('button',{name:'Check again'});
      await sheet.getByText('GitHub is asking for a passkey in this tab.',{exact:true}).waitFor();
      await recheck.click();
      await sheet.getByText('GitHub is still asking for a passkey in this tab.',{exact:true}).waitFor();
      sheetStep = {host:'github.com',step:'github-sms'};
      await recheck.click();
      await sheet.getByRole('heading',{name:'GitHub verification code'}).waitFor();
      await sheet.getByRole('button',{name:'Enter code on GitHub'}).waitFor();
      assert.equal(await sheet.locator('canvas,input').count(),0);
      assert.equal(await sheet.getByText(/passkey|Face ID|password/).count(),0);
      assert.deepEqual(handoffs,[]);
      await recheck.click();
      await sheet.getByText('GitHub is still waiting for the code it texted you.').waitFor();
      sheetStep = {host:'auth.openai.com',step:'codex-device'};
      await recheck.click();
      const link=sheet.getByRole('link',{name:'Continue on this device'});
      await link.waitFor(); assert.equal(await link.getAttribute('href'),'https://auth.openai.com/codex/device');
      sheetStep = {host:'github.com',step:'signed-in',login:'fixture-login'};
      await recheck.click();
      await sheet.getByText('The original tab is signed in as fixture-login.').waitFor();
      assert.equal(await link.count(),0);
      assert.deepEqual(handoffs,[]);
      if (phone) {
        await swipe([[4,240],[70,241],[155,242]]);
        await sheet.waitFor({state:'hidden'});
        assert.ok(await back.isVisible(),'Swiping with the sign-in sheet open only returns to its chat');
      } else await sheet.getByRole('button',{name:'Back to chat'}).click();
      sheetStep = {host:'github.com',step:'github-sms'};
      await page.setViewportSize({...priorViewport,width:390});
      await handoff.click();
      const launchURL = (await launch).url();
      assert.equal((await fetch(launchURL,{method:'POST',headers:{Origin:origin}})).status,401);
      assert.equal((await page.request.post(launchURL,{headers:{Origin:'https://other.example'}})).status(),403);
      const foreign = launchURL.replace(/\/chats\/[a-f0-9-]+/, '/chats/' + crypto.randomUUID());
      assert.equal((await page.request.post(foreign,{headers:{Origin:origin}})).status(),404);
      assert.equal((await fetch(launchURL+'/status',{method:'POST',headers:{Origin:origin}})).status,401);
      assert.equal((await page.request.post(launchURL+'/status',{headers:{Origin:'https://other.example'}})).status(),403);
      assert.equal((await page.request.post(foreign+'/status',{headers:{Origin:origin}})).status(),404);
      await sheet.getByText('Tap the code field to type.').waitFor();
      await page.waitForFunction(() => document.querySelector('#chat-sign-in canvas'));
      assert.deepEqual(handoffs,[namespace]);
      await page.waitForFunction(() => !!document.querySelector('#chat-sign-in canvas'));
      assert.equal(await sheet.locator('input,textarea').count(),0);
      const surface = sheet.locator('.browser-display canvas');
      await page.getByRole('application',{name:'Workspace browser'}).waitFor();
      const viewport = sheet.locator('.browser-display');
      const keyboard = sheet.getByRole('button',{name:'Keyboard',exact:true});
      await viewport.tap({position:{x:100,y:70}});
      assert.equal(await keyboard.getAttribute('aria-pressed'),'false');
      assert.equal(await surface.evaluate(canvas=>canvas.isContentEditable),false);
      // A canceled field touch must neither open the local keyboard nor click remotely.
      const fieldTouch = await page.context().newCDPSession(page);
      try {
        const rect = await viewport.boundingBox();
        await fieldTouch.send('Input.dispatchTouchEvent',{type:'touchStart',touchPoints:[{x:rect.x+140,y:rect.y+28}]});
        await fieldTouch.send('Input.dispatchTouchEvent',{type:'touchCancel',touchPoints:[]});
      } finally { await fieldTouch.detach(); }
      assert.equal(await keyboard.getAttribute('aria-pressed'),'false');
      await viewport.tap({position:{x:140,y:28}});
      assert.ok(await surface.evaluate(canvas =>
        canvas === document.activeElement && canvas.isContentEditable && canvas.inputMode === 'numeric'));
      assert.ok(await surface.evaluate(canvas => {
        const edit = new InputEvent('beforeinput',{bubbles:true,cancelable:true,inputType:'insertReplacementText',data:'135790'});
        return !canvas.dispatchEvent(edit) && canvas.textContent === '';
      }),'Keyboard replacements must leave the viewer DOM empty');
      await page.keyboard.insertText('135790');
      assert.equal(await surface.textContent(),'');
      await page.keyboard.type('135790');
      await new Promise(resolve => setTimeout(resolve,2500));
      assert.equal(String.fromCodePoint(...viewerKeyDowns),'135790','Only the six typed digits reached the remote viewer, exactly once');
      assert.deepEqual(viewerClicks,[{down:true,x:100,y:160},{down:false,x:100,y:160},{down:true,x:140,y:118},{down:false,x:140,y:118}]);
      assert.equal(await sheet.isVisible(),true,'A pending challenge keeps the real form open');
      assert.equal(mobileLayouts.length,1);
      const [layout] = mobileLayouts;
      assert.equal(layout.tab,observedTab.tab);
      assert.equal(layout.workspace,namespace);
      assert.equal(layout.width,await sheet.locator('.browser-display').evaluate(el=>el.clientWidth));
      assert.ok(layout.height>=200);
      const displayBox = sheet.locator('.browser-display');
      await displayBox.evaluate(el => { el.style.height='245px'; });
      await page.waitForResponse(r => r.url().endsWith('/display/size') && r.status()===200);
      assert.equal(viewportChanges.at(-1).height,245);
      assert.equal(await surface.evaluate(el=>el===document.activeElement),true,'Keep the system keyboard focused through resize');
      await viewport.tap({position:{x:130,y:105}});
      await keyboard.tap();
      assert.equal(await keyboard.getAttribute('aria-pressed'),'false');
      await viewport.tap({position:{x:150,y:145}});
      assert.equal(await surface.evaluate(canvas=>canvas.isContentEditable),false);
      const touch = await page.context().newCDPSession(page);
      const box = await viewport.boundingBox();
      try {
        await touch.send('Input.dispatchTouchEvent',{type:'touchStart',touchPoints:[{x:box.x+100,y:box.y+70}]});
        await touch.send('Input.dispatchTouchEvent',{type:'touchCancel',touchPoints:[]});
      } finally { await touch.detach(); }
      const parameters = {width:350,height:245,view:layout.view};
      assert.equal((await page.request.post(launchURL+'/display/size',{headers:{Origin:origin},form:{...parameters,view:crypto.randomUUID()}})).status(),400);
      assert.equal((await page.request.post(launchURL+'/display/size',{headers:{Origin:'https://other.example'},form:parameters})).status(),403);
      sheetStep = {host:'github.com',step:'signed-in',login:'fixture-login'};
      await page.getByText('Signed in to GitHub as fixture-login.',{exact:true}).waitFor();
      assert.deepEqual(viewerClicks.slice(4),[
        {down:true,x:130,y:195},{down:false,x:130,y:195},
        {down:true,x:150,y:235},{down:false,x:150,y:235}
      ],'One remote click per page tap, including with the shorter keyboard viewport');
      assert.equal(await keyboard.count(),0);
      assert.equal(await sheet.isVisible(),false);
      await page.setViewportSize(priorViewport);
      finishRedirectedTurn.resolve();
      await page.getByText('Finish the sign-in.',{exact:true}).waitFor();
      await handoff.waitFor();
      // A different browser selection applies to the next turn, never old handoffs.
      await page.getByLabel('Browser for next message').selectOption('primary');
      await input.fill('Check Primary Chrome');
      await send.click();
      await page.getByText('Checked Primary Chrome.',{exact:true}).waitFor();
      await page.reload();
      await page.waitForFunction(() => document.querySelector('#chat-browser')?.value === 'primary');
      await page.setViewportSize({...priorViewport,width:900});
      sheetStep = {host:'login.microsoftonline.com',step:'provider'};
      await handoff.click();
      await sheet.getByRole('heading',{name:'Workspace browser'}).waitFor();
      await page.waitForFunction(() => !!document.querySelector('#chat-sign-in canvas'));
      assert.deepEqual(handoffs,[namespace,namespace],'One click opens the original turn’s browser profile');
      await sheet.getByRole('button',{name:'Back to chat'}).click();
      // The provider tab disappears between the status check and the focus request.
      signInTabAvailable = false;
      await handoff.click();
      await sheet.getByText(/That sign-in tab is no longer available/).waitFor();
      assert.equal(await sheet.locator('canvas').count(),0);
      assert.equal(await sheet.getByRole('button',{name:'Open workspace browser'}).count(),0);
      await sheet.getByRole('button',{name:'Back to chat'}).click();
      assert.equal(await handoff.count(),0);
      signInTabAvailable = true;
      sheetStep = {host:'github.com',step:'github-sms'};
      // Old versions saved redirected reads as "failed". They can use the same checked handoff.
      const oldAction = new URL(launchURL).pathname.split('/').at(-2);
      accounts.db.prepare("UPDATE workspace_actions SET state='failed' WHERE id=?").run(oldAction);
      await page.reload();
      const legacy = page.locator('.action-card[data-sign-in-route]').last();
      await legacy.scrollIntoViewIfNeeded();
      await legacy.getByRole('button',{name:'Check for sign-in tab'}).waitFor();
      sheetStep = {host:'login.microsoftonline.com',step:'provider'};
      await legacy.getByRole('button',{name:'Check for sign-in tab'}).click();
      await sheet.getByRole('button',{name:'Open workspace browser'}).waitFor();
      assert.equal(await sheet.locator('canvas').count(),0,'A status check does not open a viewer');
      sheetStep = null;
      assert.equal(await page.locator('.sign-in-action').count(),0);
      await sheet.getByRole('button',{name:'Check again'}).click();
      await page.getByRole('dialog').getByText(/That sign-in tab is no longer available/).waitFor();
      await page.getByRole('button',{name:'Back to chat'}).click();
      assert.deepEqual(handoffs,[namespace,namespace,namespace]);
      assert.equal(await page.getByRole('button',{name:'Check for sign-in tab'}).count(),0);
      const priorAction = JSON.parse(accounts.db.prepare('SELECT action FROM workspace_actions WHERE id=?').get(oldAction).action);
      accounts.db.prepare("UPDATE workspace_actions SET action=?,state='completed' WHERE id=?").run(
        JSON.stringify({tool:'browser_choose_account',tab:priorAction.tab,url:priorAction.url,ref:'fixture.doc'}),oldAction);
      await page.reload();
      await page.locator('.sign-in-action').getByRole('button',{name:'Check sign-in for github.com',exact:true}).click();
      await page.getByRole('dialog').getByText(/That sign-in tab is no longer available/).waitFor();
      await page.getByRole('button',{name:'Back to chat'}).click();
      assert.deepEqual(handoffs,[namespace,namespace,namespace]);
      await page.setViewportSize(priorViewport);
      // Repeated observations of one tab yield one handoff. Distinct tabs retain their own controls.
      const duplicate = crypto.randomUUID();
      accounts.db.prepare(`INSERT INTO workspace_actions(id,owner,request,action,state)
        SELECT ?,owner,request,action,state FROM workspace_actions WHERE id=?`).run(duplicate,oldAction);
      const chooserName = 'Check sign-in for github.com';
      await page.reload();
      await page.locator('.sign-in-action').getByRole('button',{name:chooserName}).waitFor();
      assert.equal(await page.getByRole('button',{name:chooserName}).count(),1);
      const otherTab = {...priorAction,tab:'second-observed-id',url:'https://other.example.org/login'};
      accounts.db.prepare("UPDATE workspace_actions SET action=?,state='sign_in_required' WHERE id=?")
        .run(JSON.stringify(otherTab),duplicate);
      await page.reload();
      await page.locator('.action-card').getByRole('button',{name:'Continue sign-in for other.example.org'}).waitFor();
      await page.locator('.action-card').getByRole('button',{name:chooserName}).waitFor();
      assert.equal(await page.locator('.sign-in-action').count(),0);
    }
    await back.click();
  }
  assert.equal(connectedSlots.size,2);
  if (phone) {
    for (const provider of ['codex','gemini','claude']) {
      await newChat.click();
      await page.getByLabel('Chat provider').selectOption(provider);
      await accountPicker.selectOption('primary');
      await input.fill('Pause the fixture');
      await send.click();
      await page.locator('#live-reply').getByText('Saved partial text').waitFor();
      await input.fill('After pausing');
      await page.getByRole('button',{name:'Queue message',exact:true}).tap();
      await page.locator('#queued-prompts').getByText('After pausing').waitFor();
      const pause=page.getByRole('button',{name:'Pause reply'});
      assert.equal(await pause.locator('use').getAttribute('href'),'#i-pause');
      await pause.tap();
      await page.getByText('Reply paused.',{exact:true}).waitFor();
      await page.reload();
      await page.getByText('Saved partial text',{exact:true}).waitFor();
      await page.getByRole('button',{name:'Resume queue'}).tap();
      await page.getByText('Continued',{exact:true}).waitFor();
      await back.click();
    }
  }
  await connections.click();
  console.log('Verified two scoped browser displays, provider authorization, account-specific catalogs, default selection, reply routing and reopened chat bindings.');
  await page.getByRole('button', { name: 'Sign out' }).click();
  await page.getByRole('link', { name: 'Sign in with Google' }).waitFor();
  assert.equal(await page.getByRole('button', { name: 'Connect all accounts' }).isVisible(), false);
  console.log(
    'Verified Google entry, all four guided connection steps, manual code, browser viewer, and sign-out with a disposable account.'
  );

  providers.codex = 'disconnected';
  const ios = await browser.newPage({userAgent:'Mobile KolmogorProviderSheet/1 KolmogorPhoneUI/1'});
  await ios.goto(origin);
  await ios.getByRole('link',{name:'Sign in with Google'}).click();
  await ios.getByRole('button',{name:'Connections',exact:true}).click();
  await ios.locator('#providers li').filter({hasText:'Codex CLI'}).getByRole('button').click();
  const nativeLink = ios.getByRole('link',{name:'Copy code and open OpenAI'});
  await nativeLink.waitFor();
  assert.equal(await nativeLink.getAttribute('href'),'https://auth.openai.com/codex/device#kolmogor-copy-code');
  assert.equal(await nativeLink.getAttribute('data-device-code'),'AB12-CD34');
  const copy = ios.getByRole('button',{name:'Copy code',exact:true});
  await ios.context().grantPermissions(['clipboard-read','clipboard-write'],{origin});
  await ios.evaluate(() => {
    Object.defineProperty(navigator.clipboard, 'writeText', {configurable:true, value:async () => {throw new Error('Denied');}});
  });
  await copy.click();
  await ios.getByText('Select the code and choose Copy.').waitFor();
  assert.equal(await ios.locator('#device-code').textContent(),'AB12-CD34');
  await ios.evaluate(() => { delete navigator.clipboard.writeText; });
  await copy.click();
  await ios.getByText('Copied',{exact:true}).waitFor();
  assert.equal(await ios.evaluate(()=>navigator.clipboard.readText()),'AB12-CD34');
  assert.equal(await ios.getByRole('link',{name:'Open OpenAI'}).getAttribute('href'),'https://auth.openai.com/codex/device');
  assert.equal(ios.context().pages().length,1);
  await ios.getByRole('button',{name:'Settings',exact:true}).click();
  assert.equal(await ios.locator('#authorize').getAttribute('data-device-code'),null);
  assert.equal(await ios.locator('#device-code').textContent(),'');
  assert.equal(await ios.locator('#copy-status').textContent(),'');
  await ios.close();
  const remoteChrome = await browser.newContext({viewport:null});
  await remoteChrome.route('https://fixture.example.org/**',route=>route.fulfill({contentType:'text/html',
    body:'<title>Test document title</title><label>Name<input id="name"></label><button onclick="document.querySelector(\'p\').textContent=document.querySelector(\'input\').value">Apply</button><p>Ready</p>'}));
  const {browserAction}=actions;
  {
    const url='https://fixture.example.org/visual';
    await remoteChrome.route(url,r=>r.fulfill({contentType:'text/html',body:
      '<canvas tabindex="0" style="position:fixed;left:10px;top:10px" width="180" height="80"></canvas><script>'+
      'const c=document.querySelector("canvas"); const g=c.getContext("2d");g.fillStyle="blue";g.fillRect(85,25,30,30);'+
      'window.hits=[];c.onclick=e=>window.hits.push([e.offsetX,e.offsetY,e.isTrusted]);c.onkeydown=e=>window.hits.push(e.key);</script>'}));
    const opened=JSON.parse((await browserAction(remoteChrome,{tool:'browser_open',url})).output);
    const page=remoteChrome.pages().find(p=>p.url()===url);
    const capture=()=>browserAction(remoteChrome,{tool:'browser_screenshot',...opened});
    const act=(name,ref,args={})=>browserAction(remoteChrome,{tool:name,...opened,ref,x:104,y:54,...args});
    const screen=await capture();
    assert.equal(screen.ok,true,screen.output);
    assert.ok(screen.image.startsWith('/9j/') && screen.image.length<=56000);
    assert.equal(JSON.parse(screen.output).ref,screen.ref);
    assert.ok(!screen.output.includes(screen.image));
    assert.equal((await act('browser_click_at',screen.ref)).ok,true);
    const next=await capture();
    assert.equal((await act('browser_press_at',next.ref,{key:'ArrowRight'})).ok,true);
    assert.deepEqual(await page.evaluate(()=>window.hits),[[94,44,true],'ArrowRight']);
    const prior=await capture();
    await page.evaluate(()=>{document.querySelector('canvas').getContext('2d').fillRect(0,0,50,50);});
    assert.equal((await act('browser_click_at',prior.ref)).ok,false);
    assert.equal((await act('browser_click_at',(await capture()).ref,{x:4095})).ok,false);
    await page.reload();
    assert.equal((await act('browser_click_at',screen.ref)).ok,false);
    await page.evaluate(()=>{const outer=document.createElement('div');document.body.append(outer);
      outer.attachShadow({mode:'closed'}).innerHTML='<input type=password>';});
    assert.equal((await capture()).image,undefined);
    await page.reload();
    await page.evaluate(()=>document.body.append(document.createElement('iframe')));
    assert.equal((await capture()).image,undefined);
    await page.close();
    console.log('Verified pixel input and trusted key delivery on a canvas, stale frames, bounds, private fields, and embedded documents.');
  }

  const opened=JSON.parse((await browserAction(remoteChrome,{tool:'browser_open',url:'https://fixture.example.org/'})).output);
  const readPage=async()=>JSON.parse((await browserAction(remoteChrome,{tool:'browser_read',...opened})).output);
  const snapshot=await readPage();
  assert.equal(snapshot.title,'Test document title');
  assert.deepEqual(snapshot.headings,[]);
  await remoteChrome.pages()[0].evaluate(()=>{ const h=document.createElement('h1');h.textContent='Actual heading';document.body.prepend(h); });
  assert.deepEqual((await readPage()).headings,['Actual heading']);
  const field=snapshot.controls.find(c=>c.role==='textbox'), apply=snapshot.controls.find(c=>c.label==='Apply');
  assert.ok(field && apply);
  assert.ok((await browserAction(remoteChrome,{tool:'browser_fill',...opened,...field,text:'gentian'})).ok);
  const fixturePage=remoteChrome.pages()[0];
  await fixturePage.evaluate(() => {
    window.delivered=[];
    for (const type of ['mousedown','click','keydown','keyup']) {
      window.addEventListener(type,e=>window.delivered.push([type,e.isTrusted,e.target.tagName]));
    }
  });
  const foreground=await remoteChrome.newPage();
  await foreground.goto(opened.url);
  await foreground.bringToFront();
  assert.ok((await browserAction(remoteChrome,{tool:'browser_click',...opened,...apply})).ok);
  assert.deepEqual(await fixturePage.evaluate(()=>window.delivered),[['mousedown',true,'BUTTON'],['click',true,'BUTTON']]);
  assert.ok((await readPage()).text.includes('gentian'));
  await fixturePage.evaluate(() => {
    document.body.insertAdjacentHTML('beforeend','<div id="cover" style="position:fixed;inset:0;background:white"></div>');
  });
  assert.equal((await browserAction(remoteChrome,{tool:'browser_click',...opened,...apply})).ok,false);
  assert.equal(await fixturePage.evaluate(()=>window.delivered.length),2);
  await fixturePage.locator('#cover').evaluate(el=>el.remove());
  await fixturePage.evaluate(() => {
    document.querySelector('input').focus();
    const button = document.querySelector('button');
    button.addEventListener('focus', () => document.querySelector('input').focus(), {once:true});
    window.addEventListener('keydown', () => { document.querySelector('p').textContent='unexpected key'; });
  });
  assert.equal((await browserAction(remoteChrome,{tool:'browser_press',...opened,...apply,key:'Enter'})).ok,false);
  assert.ok((await readPage()).text.includes('gentian'));
  await fixturePage.evaluate(() => { document.querySelector('input').value='bound key'; });
  assert.ok((await browserAction(remoteChrome,{tool:'browser_press',...opened,...apply,key:'Enter'})).ok);
  assert.ok((await readPage()).text.includes('bound key'));
  assert.deepEqual(await fixturePage.evaluate(()=>window.delivered.filter(e=>e[0].startsWith('key'))),
    [['keydown',true,'BUTTON'],['keyup',true,'BUTTON']]);
  assert.equal(await foreground.locator('p').textContent(),'Ready');
  await foreground.close();
  await fixturePage.locator('input').evaluate(el=>el.autocomplete='one-time-code');
  assert.equal((await browserAction(remoteChrome,{tool:'browser_press',...opened,...field,key:'Space'})).ok,false);
  assert.equal((await browserAction(remoteChrome,{tool:'browser_fill',...opened,...field,text:'fixture'})).ok,false);
  assert.equal((await browserAction(remoteChrome,{tool:'browser_press',...opened,...apply,key:'Control+L'})).ok,false);
  const replacementURL='https://login.microsoftonline.com/input-race';
  await remoteChrome.route(replacementURL,r=>r.fulfill({contentType:'text/html',body:
    '<button style="position:fixed;inset:0;width:100%;height:100%" onclick="window.activated=true">Different control</button>'}));
  const deliverClick=fixturePage.mouse.click.bind(fixturePage.mouse);
  try {
    fixturePage.mouse.click=async (x,y) => { await fixturePage.goto(replacementURL); await deliverClick(x,y); };
    await assert.rejects(browserAction(remoteChrome,{tool:'browser_click',...opened,...apply}),/unconfirmed/);
    assert.equal(await fixturePage.evaluate(()=>Boolean(window.activated)),false);
  } finally {
    fixturePage.mouse.click=deliverClick;
    await fixturePage.goto(opened.url);
  }
  await fixturePage.reload();
  assert.equal((await browserAction(remoteChrome,{tool:'browser_click',...opened,...apply})).ok,false);
  await assert.rejects(browserAction(remoteChrome,{tool:'browser_open',url:'https://accounts.kolmogor.com'}));
  console.log('Verified trusted mouse and keyboard input, stale and covered controls, redirected focus, and replacement sign-in documents.');
  {
    const start='https://outlook.office.com/mail/';
    const login='https://login.microsoftonline.com/fixture/identifier';
    const email='sample@example.invalid';
    const form='<form method="POST" target="_top"><input type=email name=loginfmt><input id=idSIButton9 type=submit value=Next></form>';
    await remoteChrome.route(start,r=>r.fulfill({contentType:'text/html',body:'<a href="'+login+'">Sign in</a>'}));
    await remoteChrome.route(login,r=>r.fulfill({contentType:'text/html',body:form}));
    const target=JSON.parse((await browserAction(remoteChrome,{tool:'browser_open',url:start})).output);
    const page=remoteChrome.pages().find(p=>p.url()===start);
    await page.getByRole('link').click();
    const read=hint=>browserAction(remoteChrome,{tool:'browser_read',...target,requestedOutlookEmail:hint});
    assert.equal((await read()).signInRequired,true);
    const action=(await read(email)).signInChoice;
    assert.equal(action.tool,'browser_enter_identifier');
    assert.ok(!JSON.stringify(action).includes(email));
    assert.equal((await browserAction(remoteChrome,{...action,ref:'expired',requestedOutlookEmail:email})).ok,false);
    await page.setContent(form+'<input type=password>');
    assert.equal((await read(email)).signInRequired,true);
    await page.setContent(form);
    await page.locator('form').evaluate(form=>form.onsubmit=e=>{
      e.preventDefault();window.chosen=form.elements.loginfmt.value;document.body.innerHTML='<input type=password>';
    });
    assert.equal((await browserAction(remoteChrome,{...action,requestedOutlookEmail:email})).ok,true);
    assert.equal(await page.evaluate(()=>window.chosen),email);
    assert.match((await read(email)).output,/Microsoft is asking for a password/);
    assert.equal((await browserAction(remoteChrome,{...action,requestedOutlookEmail:email})).ok,false);
    await page.close();
  }
  const privateURL = 'https://accounts.google.com/v3/signin/identifier?code=fixture-private';
  const returnedURL = 'https://fixture.example.org/signed-in';
  await remoteChrome.route(returnedURL, r => r.fulfill({contentType:'text/html',body:'<h1>Signed in as Fixture User</h1>'}));
  await remoteChrome.route('https://accounts.google.com/**', r => r.fulfill({contentType:'text/html',
    body:'<title>Private account</title><a href="' + returnedURL + '">Approve fixture sign-in</a>'}));
  const focus = () => browserAction(remoteChrome,{tool:'focus_sign_in',...opened});
  const readSignIn = () => browserAction(remoteChrome,{tool:'browser_read',...opened});
  const otherSignIn = await remoteChrome.newPage();
  await otherSignIn.goto(privateURL);
  assert.equal((await focus()).ok,false);
  await fixturePage.goto(privateURL);
  assert.deepEqual(JSON.parse((await browserAction(remoteChrome,{tool:'browser_tabs'})).output),[]);
  const msURL = 'https://login.microsoftonline.com/test/fixture?code=private-query';
  await remoteChrome.route(msURL, r=>r.fulfill({contentType:'text/html',
    body:'<input type=password value="fixture-private-field"><input value="another-private-field">'}));
  await fixturePage.goto(msURL);
  const microsoft = await readSignIn();
  assert.equal(microsoft.signInRequired,true);
  assert.match(microsoft.output,/Microsoft is asking for a password/);
  assert.doesNotMatch(microsoft.output,/private-query|private-field|microsoftonline/);
  await fixturePage.locator('[type=password]').evaluate(el=>el.hidden=true);
  assert.doesNotMatch((await readSignIn()).output,/asking for a password/);
  assert.equal((await browserAction(remoteChrome,{tool:'browser_press',...opened,...field,key:'Enter'})).ok,false);
  const chooserURL = 'https://accounts.google.com/v3/signin/accountchooser?redirect_uri=' +
    encodeURIComponent(new URL('/finish',opened.url).href) + '&scope=openid+email+profile';
  const googleEmail = 'fixture@example.invalid';
  const rows = '<div role="link" data-identifier="other@example.invalid">Other</div>' +
    `<div role="link" data-identifier="fixture@example.invalid" onclick="document.title='selected'">Fixture</div>`;
  const readChoice = () => browserAction(remoteChrome,{tool:'browser_read',...opened,verifiedGoogleEmail:googleEmail});
  const selectAccount = a => browserAction(remoteChrome,{...a,verifiedGoogleEmail:googleEmail});
  await fixturePage.goto(chooserURL);
  await fixturePage.setContent(rows);
  assert.equal((await readSignIn()).signInRequired,true);
  let choice = (await readChoice()).output;
  assert.doesNotMatch(choice,/fixture@example|other@example|accounts.google.com/);
  const next = JSON.parse(choice).nextAction;
  assert.equal(next.tool,'browser_choose_account');
  assert.equal((await selectAccount(next)).ok,true);
  assert.equal(await fixturePage.title(),'selected');
  const secondFactorURL = new URL('/sessions/two-factor/webauthn', opened.url).href;
  await remoteChrome.route(secondFactorURL, r => r.fulfill({contentType:'text/html',body:'<h1>Private verification</h1>'}));
  await fixturePage.goto(secondFactorURL);
  assert.equal((await readChoice()).signInRequired,true);
  assert.equal((await focus()).ok,true);
  assert.equal(JSON.parse((await browserAction(remoteChrome,{tool:'browser_tabs'})).output).length,0);
  assert.equal((await selectAccount(next)).ok,false);
  await fixturePage.goBack();
  await fixturePage.setContent(rows);
  await fixturePage.reload();
  await fixturePage.setContent(rows);
  assert.equal((await selectAccount(next)).ok,false,'A stale document cannot select an account');
  for (const html of [rows + '<input type=password>',rows + rows,rows.replace(googleEmail,'absent@example.invalid')]) {
    await fixturePage.setContent(html);
    assert.equal((await readChoice()).signInRequired,true);
  }
  for (const url of [chooserURL.replace('openid+email+profile','openid+cloud-platform'),chooserURL.replace('fixture.example.org','other.example.org'),privateURL]) {
    await fixturePage.goto(url);
    await fixturePage.setContent(rows);
    assert.equal((await readChoice()).signInRequired,true);
  }
  await fixturePage.goto(privateURL);
  const sameTab = await readSignIn();
  assert.equal(sameTab.signInRequired,true);
  assert.doesNotMatch(JSON.stringify(sameTab),/fixture-private|Private account|accounts\.google|identifier/);
  assert.equal((await focus()).ok,true);
  // Simulate the person's approval on the private page, then use only the agent tools to verify the return.
  await fixturePage.getByRole('link',{name:'Approve fixture sign-in'}).click();
  const visibleTabs = JSON.parse((await browserAction(remoteChrome,{tool:'browser_tabs'})).output);
  const returned = visibleTabs.find(t => t.tab === opened.tab && t.url === returnedURL);
  assert.ok(returned);
  const receipt = await browserAction(remoteChrome,{tool:'browser_read',tab:returned.tab,url:returned.url});
  assert.ok(receipt.ok && JSON.parse(receipt.output).headings.includes('Signed in as Fixture User'));
  await fixturePage.goto(opened.url);
  assert.equal((await focus()).ok,false);
  assert.equal((await readSignIn()).ok,true);
  const popupReady = remoteChrome.waitForEvent('page');
  await fixturePage.evaluate(url => window.open(url,'_blank','popup'),privateURL);
  const popup = await popupReady;
  await popup.waitForURL(privateURL);
  assert.equal((await readSignIn()).signInRequired,true);
  assert.equal((await focus()).ok,true);
  const differentSite = 'https://different.example.org/login';
  await remoteChrome.route(differentSite, route => route.fulfill({contentType:'text/html',body:'Another website'}));
  await popup.goto(differentSite);
  await popup.goto(privateURL);
  assert.equal((await focus()).ok,false,'An old action cannot reopen a popup reused by another site');
  await popup.close();
  assert.equal((await focus()).ok,false);
  assert.equal((await readSignIn()).ok,true);
  await fixturePage.goto(differentSite);
  await fixturePage.goto(privateURL);
  assert.equal((await focus()).ok,false,'An old action cannot reopen a different sign-in in a reused tab');
  const nextHandoff = await browserAction(remoteChrome,{tool:'browser_read',tab:opened.tab,url:differentSite});
  assert.equal(nextHandoff.signInRequired,true);
  await otherSignIn.close();
  await fixturePage.close();
  await remoteChrome.route('**/*', (route) => route.fulfill({ contentType: 'text/html', body: '<main>Fixture</main>' }));
  // Use two independent relying parties and different verification routes. Neither
  // flow has a previous SMS page in history.
  for (const [origin,path] of [['https://signin-fixture.example','/account/mfa'],['https://different.example','/auth/challenge']]) {
    const entry=origin+'/login', challenge=origin+path+'/methods', choose=origin+path+'/sms/confirm', code=origin+path+'/sms';
    const opened=JSON.parse((await browserAction(remoteChrome,{tool:'browser_open',url:entry})).output);
    const tab=remoteChrome.pages().find(p=>p.url()===entry);
    const read=()=>browserAction(remoteChrome,{tool:'browser_read',...opened});
    const opts='<button type="button" aria-expanded="false" onclick="this.setAttribute(\'aria-expanded\',\'true\');document.querySelector(\'nav\').hidden=false">More options</button>';
    const link='<a href="'+choose+'">SMS Code</a>';
    await remoteChrome.route(choose,r=>r.fulfill({contentType:'text/html',body:'<form method="post" action="'+code+'"><button>Send code</button></form>'}));
    let sends=0;
    await remoteChrome.route(code,r=>{if (r.request().method()==='POST') sends++; return r.fulfill({contentType:'text/html',body:'<input autocomplete="one-time-code" value="not-for-the-model">'});});
    await tab.goto(challenge);
    await tab.setContent(opts+'<nav hidden>'+link+'</nav>');
    const menu=(await read()).signInChoice;
    assert.match(menu.ref,/^menu\./);
    assert.equal(await tab.locator('nav').isVisible(),false);
    assert.equal((await browserAction(remoteChrome,{...menu,ref:menu.ref+'stale'})).ok,false);
    assert.equal((await browserAction(remoteChrome,menu)).ok,true);
    assert.equal(await tab.locator('nav').isVisible(),true);
    assert.equal((await browserAction(remoteChrome,menu)).ok,false);
    const stale=(await read()).signInChoice;
    assert.match(stale.ref,/^sms\./);
    await tab.locator('a').evaluate(e=>e.replaceWith(e.cloneNode(true)));
    assert.equal((await browserAction(remoteChrome,stale)).ok,false);
    await tab.locator('a').evaluate(link=>link.setAttribute('href','https://other.example/mfa/sms'));
    assert.equal((await read()).signInChoice,undefined);
    await tab.setContent(link+link);
    assert.equal((await read()).signInChoice,undefined);
    await tab.setContent(link);
    assert.equal((await browserAction(remoteChrome,(await read()).signInChoice)).ok,true);
    await tab.waitForURL(choose);
    const confirm=(await read()).signInChoice;
    assert.match(confirm.ref,/^send\./);
    assert.equal(sends,0);
    await browserAction(remoteChrome,confirm);
    await tab.waitForURL(code);
    const field=await read();
    assert.equal(field.signInRequired,true);
    assert.equal(field.signInChoice,undefined);
    assert.ok(!JSON.stringify(field).includes('not-for-the-model'));
    assert.equal((await browserAction(remoteChrome,confirm)).ok,false);
    assert.equal(sends,1);
    await tab.close();
  }
  const github = await browserAction(remoteChrome,{tool:'browser_open',url:'https://github.com/login'});
  const gh = JSON.parse(github.output);
  const gp = remoteChrome.pages().find(page=>page.url()===gh.url);
  const status = () => browserAction(remoteChrome,{tool:'inspect_sign_in',...gh});
  const gitHome='https://github.com/home', factor='https://github.com/sessions/two-factor/webauthn';
  await remoteChrome.route(gitHome,r=>r.fulfill({contentType:'text/html',body:'<meta name="user-login" content="fixture-login">'}));
  await gp.goto(gitHome);
  assert.equal((await status()).ok,false,'Unrelated navigation cannot prove sign-in');
  await gp.goto(gh.url);
  await gp.goto(factor);
  assert.deepEqual(await status(),{ok:true,status:{host:'github.com',step:'github-passkey'}});
  const smsURL = 'https://github.com/sessions/two-factor/sms';
  const smsField = '<meta name="viewport" content="width=device-width,initial-scale=1"><input name="sms_otp" autocomplete="one-time-code">';
  await remoteChrome.route(smsURL,r=>r.fulfill({contentType:'text/html',body:'<main>'+smsField+'</main>'}));
  await gp.goto(smsURL);
  const fieldStatus = await status();
  const keyboardField = await gp.locator('input[name=sms_otp]').evaluate(e=>{
    const {left,top,right,bottom}=e.getBoundingClientRect();
    return {left,top,right,bottom,width:innerWidth,height:innerHeight};
  });
  assert.deepEqual(fieldStatus,{ok:true,status:{host:'github.com',step:'github-sms',keyboardField}});
  await gp.evaluate(()=>{ const cover = document.createElement('div'); cover.id='cover'; cover.style.cssText='position:fixed;inset:0;background:white'; document.body.append(cover); });
  assert.equal((await status()).status.keyboardField,undefined,'A covered field cannot summon the keyboard');
  await gp.locator('#cover').evaluate(e=>e.remove());
  assert.equal(await gp.locator('input:focus').count(),0,'Inspecting a tab never interacts with it');
  assert.equal((await browserAction(remoteChrome,{tool:'focus_sign_in',...gh})).ok,true);
  assert.equal(await gp.locator('input[name=sms_otp]:focus').count(),1);
  const viewportBefore = await gp.evaluate(()=>document.documentElement.clientWidth);
  const fit = (changes={})=>actions.mobileSignInViewport(remoteChrome,{...gh,width:360,height:540,...changes});
  await assert.rejects(fit({tab:'different-tab'}));
  await assert.rejects(fit({width:8192}));
  const phoneDisplay = await fit();
  try {
    assert.equal(await gp.evaluate(()=>document.documentElement.clientWidth),360);
    assert.equal(await gp.locator('input:focus').count(),1);
    await gp.locator('input[name=sms_otp]').evaluate(input=>{
      const form=document.createElement('form'), submit=document.createElement('button');
      input.parentElement.appendChild(form); form.append(input,submit);
      form.style.cssText='margin-top:185px;min-height:600px';
      submit.type='submit';submit.textContent='Verify';submit.style.cssText='display:block;margin-top:24px;height:40px';
      input.focus();
    });
    assert.equal(await phoneDisplay.resize(360,245),true);
    await gp.waitForFunction(()=>window.innerWidth===360 && window.innerHeight===245);
    assert.equal(await gp.locator('input:focus').count(),1);
    assert.ok(await gp.evaluate(()=> document.activeElement.getBoundingClientRect().top>=0 &&
      document.querySelector('button[type=submit]').getBoundingClientRect().bottom<=innerHeight));
    assert.equal(await phoneDisplay.resize(360,9999),false);
  } finally { await phoneDisplay.restore(); }
  await gp.waitForFunction(expected=>document.documentElement.clientWidth===expected,viewportBefore,{timeout:5000});
  const originalRead = {tool:'browser_read',...gh};
  assert.equal((await browserAction(remoteChrome,originalRead)).signInRequired,true);
  const resendRead = {...originalRead,offerSmsResend:true};
  const menu = '<button type="button" aria-controls="options" aria-expanded="false" onclick="this.setAttribute(\'aria-expanded\',\'true\');document.getElementById(\'options\').hidden=false">More options</button>';
  const resendForm = '<section id="options" hidden><form method="post" action="/sessions/two-factor/resend"><button type="submit">Resend SMS</button></form></section>';
  let posts = 0;
  await remoteChrome.route('https://github.com/sessions/two-factor/resend',r=>{
    assert.equal(r.request().method(),'POST'); posts++;
    return r.fulfill({status:303,headers:{location:smsURL}});
  });
  await gp.setContent('<main>'+smsField+menu+resendForm+'</main>');
  assert.equal((await browserAction(remoteChrome,originalRead)).signInChoice,undefined);
  const offer = (await browserAction(remoteChrome,resendRead)).signInChoice;
  assert.equal(offer.tool,'browser_resend_sms');
  assert.equal(await gp.locator('#options').isVisible(),false);
  await gp.locator('#options button').evaluate(el=>el.replaceWith(el.cloneNode(true)));
  assert.equal((await browserAction(remoteChrome,offer)).ok,false,'Replaced buttons invalidate a prior read');
  const fresh = (await browserAction(remoteChrome,resendRead)).signInChoice;
  assert.equal(posts,0);
  const resendNavigation=gp.waitForEvent('framenavigated',f=>f===gp.mainFrame() && f.url()===smsURL);
  assert.equal((await browserAction(remoteChrome,fresh)).ok,true);
  await resendNavigation;
  await gp.waitForLoadState('domcontentloaded');
  assert.equal(posts,1);
  assert.equal((await browserAction(remoteChrome,fresh)).ok,false);
  await gp.setContent('<main>'+smsField+menu+resendForm.replace('/sessions/two-factor/resend','https://other.example/resend')+'</main>');
  assert.equal((await browserAction(remoteChrome,resendRead)).signInChoice,undefined);
  await gp.goto(factor);
  const resume = (await browserAction(remoteChrome,originalRead)).signInChoice;
  assert.equal(resume.tool,'browser_resume_sms');
  assert.equal((await browserAction(remoteChrome,{...resume,ref:resume.ref+'changed'})).ok,false);
  assert.equal(gp.url(),factor);
  assert.equal((await browserAction(remoteChrome,resume)).ok,true);
  assert.equal(gp.url(),smsURL);
  assert.equal((await browserAction(remoteChrome,resume)).ok,false,'A consumed SMS choice cannot run twice');
  await gp.locator('input').evaluate(el=>el.hidden=true);
  assert.deepEqual(await status(),{ok:true,status:{host:'github.com',step:'provider'}});
  await gp.setContent('<main>'+smsField+smsField+'</main>');
  assert.deepEqual(await status(),{ok:true,status:{host:'github.com',step:'provider'}});
  await gp.goto(gitHome);
  assert.deepEqual(await status(),{ok:true,status:{host:'github.com',step:'signed-in',login:'fixture-login'}});
  await gp.goto(gh.url);
  await gp.goto('https://accounts.google.com/sessions/two-factor/sms');
  await gp.setContent('<main>'+smsField+'</main>');
  assert.deepEqual(await status(),{ok:true,status:{host:'accounts.google.com',step:'provider'}});
  await gp.goto('https://auth.openai.com/codex/device?code=private-fixture');
  assert.deepEqual(await status(),{ok:true,status:{host:'auth.openai.com',step:'provider'}});
  await gp.goto('https://auth.openai.com/codex/device');
  assert.deepEqual(await status(),{ok:true,status:{host:'auth.openai.com',step:'codex-device'}});
  await gp.close();
  const unrelated = await remoteChrome.newPage();
  await unrelated.goto('https://example.invalid/user-work');
  const landing = await remoteChrome.newPage();
  await landing.goto('https://www.google.com/account/about/');
  assert.equal(await workspaceAccount(remoteChrome, 'status'), false);
  assert.equal(await workspaceAccount(remoteChrome, 'start'), false);
  const login = new URL(landing.url());
  assert.equal(login.origin, 'https://accounts.google.com');
  assert.equal(login.searchParams.get('continue'), 'https://myaccount.google.com/');
  const challenge = new URL('/challenge/fixture', login.origin);
  challenge.search = login.search;
  await landing.goto(challenge.href);
  assert.equal(await workspaceAccount(remoteChrome, 'start'), false);
  assert.equal(landing.url(), challenge.href);
  assert.equal(remoteChrome.pages().length, 2);
  assert.equal(unrelated.url(), 'https://example.invalid/user-work');
  await landing.goto('https://myaccount.google.com/');
  assert.equal(await workspaceAccount(remoteChrome, 'status'), false);
  await landing.setContent('<button aria-label="Google Account: fixture">Account</button>');
  assert.equal(await workspaceAccount(remoteChrome, 'status'), true);
  await remoteChrome.close();
  console.log('Verified that Chrome reuses the Google tab, preserves an active challenge, and checks the signed-in account menu.');
} finally {
  await browser?.close();
  chooser.closeAllConnections();
  await new Promise(resolve=>chooser.close(resolve));
  server.closeAllConnections();
  await new Promise((resolve) => server.close(resolve));
  accounts.db.close();
}
