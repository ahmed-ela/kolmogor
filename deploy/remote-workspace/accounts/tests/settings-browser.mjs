// Run after npm run build. Exercise both shipped shells without live accounts.
import assert from 'node:assert/strict';
import { chromium } from 'playwright-core';
import { fileURLToPath } from 'node:url';

const browser = await chromium.launch({headless:true, executablePath:process.env.CHROME_BIN ||
  (process.platform === 'darwin' ? '/Applications/Google Chrome.app/Contents/MacOS/Google Chrome' : '/usr/bin/google-chrome')});
const file = path => fileURLToPath(new URL('../' + path,import.meta.url));
try {
  for (const client of ['toolbar','share','desktop']) {
    const phone = client !== 'desktop';
    const page = await browser.newPage({viewport:{width:phone ? 320 : 980,height:740},
      ...(phone && {userAgent:'KolmogorProviderSheet/1 KolmogorDeviceCodeShare/1 ' + (client === 'toolbar' ? 'KolmogorDeviceCodeToolbar/1' : '')})});
    page.setDefaultTimeout(5000);
    const errors = [], writes = [];
    let selected = 'primary', workState = 'identity_mismatch', attempts = 0;
    page.on('pageerror',err => errors.push(err.message));
    await page.route('**/*',async route => {
      const req = route.request(), url = new URL(req.url()), path = url.pathname;
      if (url.hostname !== 'settings.invalid') return route.abort();
      if (path === '/') return route.fulfill({path:file(phone ? 'public/iphone.html' : 'web/index.html'),contentType:'text/html'});
      if (path === '/account.js') return route.fulfill({path:file('web/account.js'),contentType:'text/javascript'});
      if (path === '/chat.js') return route.fulfill({body:'export function openChats() {}',contentType:'text/javascript'});
      if (path.endsWith('.css')) return route.fulfill({path:file(path === '/iphone.css' ? 'public/iphone.css' : 'web/account.css'),contentType:'text/css'});
      let json = {};
      if (path === '/api/me') json = {email:'owner@example.test'};
      if (path === '/api/profiles') {
        const codex = url.searchParams.get('provider') === 'codex';
        json = {profiles:[{id:'primary',label:'Primary',email:codex ? 'personal@example.test' : null},
          ...(codex ? [{id:'work',label:'work@example.test'}] : [])],selected:codex ? selected : 'primary',connectMarker:'fixture'};
      }
      if (path === '/api/profiles/select') {
        const body = Object.fromEntries(new URLSearchParams(req.postData()));
        writes.push(body);
        selected = body.profile;
      }
      if (path === '/api/settings/access') json = {mode:'restricted'};
      if (path === '/api/workspace') json = {ready:true};
      if (path === '/api/connections/codex/start' && url.searchParams.get('profile') === 'work') {
        if (++attempts === 1) return route.fulfill({status:503,json:{error:'Workspace could not start.'}});
        workState = 'pending';
        json = {url:'https://auth.openai.com/codex/device',userCode:'DEMO-TEST',message:'Enter the device code.'};
      }
      if (path === '/api/connections') json = {ready:true,providers:url.searchParams.get('profile') === 'work'
        ? {codex:workState} : {codex:'connected',antigravity:'disconnected',chrome:'ready'}};
      return route.fulfill({json});
    });
    await page.goto('https://settings.invalid/?settings=accounts');
    const settings = page.locator('#settings'), work = settings.locator('.profile-row').filter({hasText:'work@example.test'});
    await settings.getByText('owner@example.test',{exact:true}).waitFor();
    await work.getByText('Different account signed in').waitFor();
    await settings.getByText('Status unavailable').waitFor();
    await settings.locator('#browser-list').getByText('Ready').waitFor();
    assert.equal(await settings.locator('#account-list section').count(),3);
    assert.equal(await settings.locator('#providers-footnote').isVisible(),true);
    assert.equal(await settings.evaluate(el=>el.scrollWidth<=el.clientWidth),true);
    // Guard against Basecoat --secondary/--accent surface colors leaking onto text.
    const colors = await page.evaluate(() => {
      const signIns = document.querySelector('a[href="/sign-ins"]');
      const status = document.querySelector('#browser-list .status-text');
      const bg = getComputedStyle(document.querySelector('.settings-card')).backgroundColor;
      return {
        bg,
        signIns: getComputedStyle(signIns).color,
        status: getComputedStyle(status).color,
      };
    });
    assert.notEqual(colors.signIns, colors.bg);
    assert.notEqual(colors.status, colors.bg);
    assert.deepEqual(writes,[]);
    await work.getByRole('button',{name:/Make default/}).click();
    await work.locator('.profile-default').getByText('Default',{exact:true}).waitFor();
    assert.deepEqual(writes,[{profile:'work',provider:'codex'}]);
    await work.getByRole('button',{name:/Manage/}).click();
    await page.locator('#detail-account').getByText('work@example.test').waitFor();
    await page.getByRole('button',{name:'Reconnect'}).waitFor();
    assert.equal(await page.locator('#providers li').count(),1);
    workState = 'disconnected';
    await page.getByRole('button',{name:'Back to Settings'}).click();
    await work.getByRole('button',{name:/Manage/}).click();
    const connect = page.getByRole('button',{name:'Connect',exact:true});
    await connect.click();
    await page.locator('#status').getByText('Workspace could not start.').waitFor();
    assert.equal(await page.locator('#instructions').isVisible(),false);
    await connect.click();
    await page.locator('#authorize').getByText(client === 'share' ? 'Copy code and open OpenAI' : 'Open OpenAI').waitFor();
    assert.equal(await page.locator('#connections').getAttribute('data-profile'),'work');
    if (client === 'share') await page.locator('#instructions p').getByText(/Share, then Copy device code/).waitFor();
    if (client === 'toolbar') {
      await page.locator('#instructions p').getByText(/copy icon in the sign-in toolbar/).waitFor();
      assert.equal(await page.locator('#authorize').getAttribute('href'),'https://auth.openai.com/codex/device');
    }
    assert.equal(await page.locator('#status').textContent(),'');
    if (phone) assert.equal(await page.locator('#device-code').textContent(),'DEMO-TEST');
    assert.equal(attempts,2);
    await page.getByRole('button',{name:'Back to Settings'}).click();
    await work.locator('.profile-default').getByText('Default',{exact:true}).waitFor();
    await page.locator('#add-account summary').click();
    await page.getByLabel('Provider to add').selectOption('gemini');
    await settings.getByRole('link',{name:'Continue with Google'}).waitFor();
    assert.equal(await settings.getByLabel('Provider account email').isVisible(),false);
    assert.deepEqual(errors,[]);
    await page.close();
  }
  console.log('Account lists, scoped status, explicit defaults, navigation and add-account controls passed on phone and hosted desktop shells.');
} finally { await browser.close(); }
