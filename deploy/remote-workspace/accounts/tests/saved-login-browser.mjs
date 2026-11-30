// Real Chrome Password Manager, a fresh profile, and intercepted HTTPS fixtures.
// No production browser data, external identity provider or personal login is used.
import assert from 'node:assert/strict';
import {mkdtempSync,rmSync} from 'node:fs';
import {tmpdir} from 'node:os';
import {join} from 'node:path';
import {randomBytes} from 'node:crypto';
import {chromium} from 'playwright-core';
import actions from '../browser-action.cjs';
const {browserAction}=actions;
const profile=mkdtempSync(join(tmpdir(),'kolmogor-chrome-saved-login-'));
const account='demo@example.invalid';
const site='https://login.microsoftonline.com', start='https://outlook.office.com/mail/', login=site+'/common/oauth2/v2.0/authorize?client_id=9199bf20-a13f-4107-85dc-02114787ef48&redirect_uri=https%3A%2F%2Foutlook.office.com%2Fmail%2F';
const dummy=randomBytes(24).toString('hex');
const form='<div id="displayName">'+account+'</div><form method="post" target="_top" action="/fixture/complete">'+
    '<input type="email" name="loginfmt" autocomplete="username" value="'+account+'" style="display:none">'+
    '<input type="password" name="passwd" autocomplete="current-password"><input type="submit" id="idSIButton9" value="Sign in"></form>';
let ctx,submissions=0;
try {
  ctx=await chromium.launchPersistentContext(profile,{
    executablePath:process.env.CHROME_BIN || (process.platform==='darwin'?'/Applications/Google Chrome.app/Contents/MacOS/Google Chrome':'/usr/bin/google-chrome'),
    headless:true,args:['--disable-sync','--disable-background-networking','--disable-extensions']
  });
  const manager=ctx.pages()[0];
  await ctx.route(/^https?:/,r=>{
    const url=r.request().url();
    if(url===start) return r.fulfill({contentType:'text/html',body:'<a href="'+login+'">Continue to Microsoft fixture</a>'});
    if(url===login) return r.fulfill({contentType:'text/html',body:form});
    if(url===site+'/fixture/complete' && r.request().method()==='POST'){
      const data=new URLSearchParams(r.request().postData());
      assert.ok(data.get('passwd')===dummy && data.get('loginfmt')===account);
      submissions++;
      return r.fulfill({contentType:'text/html',body:'Fixture signed in'});
    }
    return r.abort();
  });
  const target=JSON.parse((await browserAction(ctx,{tool:'browser_open',url:start})).output);
  const page=ctx.pages().find(p=>p.url()===start);
  await page.getByRole('link').click();
  const observe=()=>browserAction(ctx,{tool:'inspect_saved_login',...target});
  const prepare=ticket=>browserAction(ctx,{tool:'prepare_saved_login',...target,ticket});
  const execute=(ticket,document,override={})=>browserAction(ctx,{tool:'submit_saved_login',...target,ticket,account,document,...override});
  assert.equal((await observe()).status.ready,false);
  await manager.goto('chrome://password-manager/passwords');
  await manager.getByRole('button',{name:'Add',exact:true}).click();
  for(const [name,value] of [['Site',site],['Username',account],['Password',dummy]]) await manager.getByRole('textbox',{name,exact:true}).fill(value);
  await manager.getByRole('button',{name:'Save',exact:true}).click();
  await manager.getByRole('dialog').waitFor({state:'hidden'});
  await page.bringToFront();await page.reload();
  await page.locator('input[name=passwd]:-webkit-autofill').waitFor({timeout:8000});
  let observation=await observe(); assert.equal(observation.status.ready,true);
  const issue=async()=>{
    const ticket=randomBytes(32).toString('hex');
    const r=await prepare(ticket);assert.ok(r.ok && r.status.ready);
    return [ticket,r.status.document];
  };
  await page.locator('form').evaluate(f=>{f.target='_blank';});
  assert.equal((await observe()).ok,false);
  await page.locator('form').evaluate(f=>{f.target='_top';});
  let args=await issue();
  assert.equal((await execute(...args,{account:'other@example.invalid'})).ok,false);
  args=await issue();
  await page.locator('input[name=loginfmt]').evaluate(el=>{el.value='other@example.invalid';});
  assert.equal((await execute(...args)).ok,false);
  await page.locator('input[name=loginfmt]').evaluate((el,value)=>{el.value=value;},account);
  args=await issue();
  await page.locator('form').evaluate(form=>{
    const second=document.createElement('input');
    second.name='login';second.type='hidden';second.value='other@example.invalid';form.append(second);
  });
  assert.equal((await execute(...args)).ok,false);
  await page.locator('input[name=login]').evaluate(el=>el.remove());
  await page.locator('input[name=loginfmt]').evaluate(el=>{el.disabled=true;});
  assert.equal((await observe()).ok,false);
  await page.locator('input[name=loginfmt]').evaluate(el=>{el.disabled=false;});
  args=await issue(); await page.reload();
  assert.equal((await execute(...args)).ok,false);
  await page.locator('input[name=passwd]:-webkit-autofill').waitFor();
  args=await issue();
  assert.equal((await execute(...args,{tab:'F'.repeat(32)})).ok,false);
  await page.locator('#idSIButton9').evaluate(b=>b.replaceWith(b.cloneNode(true)));
  assert.equal((await execute(...args)).ok,false);
  args=await issue(); assert.equal(submissions,0);
  if (process.env.KOLMOGOR_FIXTURE_DEVICE) {
    const {phoneApproval} = await import('./phone-fixture.mjs');
    args = await phoneApproval({target,account,prepare});
  }
  assert.equal((await execute(...args)).ok,true);
  await page.waitForURL(site+'/fixture/complete',{timeout:8000});
  assert.equal(submissions,1);assert.equal((await execute(...args)).ok,false);
  console.log('Chrome saved and autofilled the dummy login. A matching original tab submitted it once; wrong account, reload, second tab, replaced form control and replay rejected.');
} finally {if(ctx)await ctx.close();rmSync(profile,{recursive:true,force:true});}
