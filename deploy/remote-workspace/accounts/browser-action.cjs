const { isIP } = require('node:net');

class AuthorizationPage extends Error {}

const verificationPath = /(?:^|\/)(?:two[-_]factor|2fa|mfa|verified[-_]device|device[-_]verification)(?:\/|$)|\/(?:signin|login|auth)\/(?:v\d+\/)?challenge(?:\/|$)/i;

function webURL(raw) {
  const url = new URL(raw);
  const host = url.hostname.replace(/\.$/, '').toLowerCase();
  if (!['https:', 'http:'].includes(url.protocol) || url.username || url.password ||
      url.port || !host.includes('.') || isIP(host) || host.startsWith('[') ||
      /(^|\.)(localhost|local|internal|kolmogor\.com)$/.test(host)) throw Error('Choose an ordinary website in workspace Chrome.');
  if (['myaccount.google.com','accounts.google.com','auth.openai.com','login.microsoftonline.com','appleid.apple.com'].includes(host) ||
      verificationPath.test(url.pathname) ||
      (host === 'chatgpt.com' && url.pathname === '/codex/device') ||
      /(?:^|[/_.-])(?:oauth2?|authorize|callback|deviceauth)(?:$|[/_.-])/i.test(url.pathname) ||
      /(?:[?&#])(?:access_token|id_token|refresh_token|ticket|code)=/i.test(url.search + url.hash))
    throw new AuthorizationPage('Account sign-in needs your attention in workspace Chrome.');
  return url.href;
}

const roles = new Set(['link','button','textbox','searchbox','checkbox','radio','combobox','menuitem','tab','option','switch']);
function label(node) { return String(node.name?.value || '').slice(0,160); }

// Chrome keeps target IDs when a tab or popup is reused. Only hand off an
// uninterrupted chain of private pages reached from the recorded public URL.
async function continuesSignIn(item, observedURL, fromOpener) {
  const {entries,currentIndex} = await item.cdp.send('Page.getNavigationHistory');
  if (!entries[currentIndex]) return false;
  for (let i = currentIndex; i >= 0; i--) {
    const url = entries[i].url;
    try { webURL(url); }
    catch (error) {
      if (error instanceof AuthorizationPage) continue;
      return fromOpener && i === 0 && i < currentIndex && url === 'about:blank';
    }
    return i < currentIndex && url === observedURL;
  }
  // A new popup may have no public history of its own.
  return fromOpener;
}

// Only the broker supplies the verified Google identity for this Chrome profile.
// The model receives an action bound to a document, never the private URL or account list.
async function googleAccountChoice(item, action, email) {
  if (!email) return;
  const reading = action.tool === 'browser_read';
  const source = new URL(webURL(action.url));
  const chooser = new URL(item.page.url());
  if (source.protocol !== 'https:' || chooser.origin !== 'https://accounts.google.com' ||
      chooser.pathname !== '/v3/signin/accountchooser') return;
  const params = chooser.searchParams;
  const callbacks = params.getAll('redirect_uri'), scopes = params.getAll('scope');
  if (callbacks.length !== 1 || !URL.canParse(callbacks[0]) || scopes.length !== 1 ||
      new URL(callbacks[0]).origin !== source.origin || params.getAll('access_type').includes('offline') ||
      params.getAll('continue').some(next => !URL.canParse(next) || new URL(next).origin !== chooser.origin) ||
      !scopes[0].trim() || !scopes[0].trim().split(/\s+/).every(s => ['openid','email','profile'].includes(s))) return;
  const getFrame = async () => (await item.cdp.send('Page.getFrameTree')).frameTree.frame;
  const frame = await getFrame();
  const ref = item.id + '.' + frame.loaderId;
  if (frame.url !== chooser.href || (!reading && action.ref !== ref)) return;
  const {executionContextId} = await item.cdp.send('Page.createIsolatedWorld',{
    frameId:frame.id,worldName:'Kolmogor Google account selection'
  });
  if ((await getFrame()).loaderId !== frame.loaderId) return;
  // All checks and the one allowed click run together in the observed document.
  function choose(url, email, click) {
    if (location.href !== url || window.top !== window.self || window.kolmogorAccountChosen) return false;
    const visible = el => el.checkVisibility({checkOpacity:true,checkVisibilityCSS:true});
    if ([...document.querySelectorAll('input:not([type=hidden])')].some(visible)) return false;
    const rows = [...document.querySelectorAll('[data-identifier][role=link]')].filter(el =>
      el.dataset.identifier.toLowerCase() === email.toLowerCase() && visible(el) &&
      !el.closest('[inert],[aria-disabled=true]') && !el.matches(':disabled'));
    if (rows.length !== 1) return false;
    if (click) { window.kolmogorAccountChosen = true; rows[0].click(); }
    return true;
  }
  const checked = await item.cdp.send('Runtime.callFunctionOn',{executionContextId,
    functionDeclaration:choose.toString(), arguments:[{value:chooser.href},{value:email},{value:!reading}],returnByValue:true});
  if (checked.exceptionDetails && !reading) throw Error('Account selection outcome unconfirmed');
  if (checked.result.value !== true) return;
  if (!reading) return {ok:true,output:'Selected the verified Google account. The signed-in website identity is unverified.'};
  const accountChoice = {tool:'browser_choose_account',tab:action.tab,url:action.url,ref};
  return {ok:true,accountChoice,output:JSON.stringify({nextAction:accountChoice,
    message:'A verified account choice is available.'})};
}

// Focus is the only interaction with the provider's field. Its value stays on GitHub.
function gitHubSmsField(mode) {
  if (window !== window.top || location.origin !== 'https://github.com' ||
      !/^\/sessions\/two-factor\/sms\/?$/.test(location.pathname)) return false;
  const fields = [...document.querySelectorAll('input[name="sms_otp"]')].filter(field =>
    !field.readOnly && !field.matches(':disabled') && !field.closest('[inert]') &&
    field.checkVisibility({checkOpacity:true,checkVisibilityCSS:true}));
  if (fields.length !== 1) return false;
  // The phone draws this page as pixels. Share only the visible keyboard target.
  if (mode === 'bounds') {
    const field = fields[0], r = field.getBoundingClientRect();
    const left = Math.max(0,r.left), top = Math.max(0,r.top);
    const right = Math.min(innerWidth,r.right), bottom = Math.min(innerHeight,r.bottom);
    if (document.hidden || visualViewport?.scale !== 1 || right <= left || bottom <= top ||
        document.elementFromPoint((left+right)/2,(top+bottom)/2) !== field) return true;
    return {left,top,right,bottom,width:innerWidth,height:innerHeight};
  }
  if (mode) fields[0].focus();
  if (mode === 'phone') fields[0].scrollIntoView({block:'center',inline:'nearest',behavior:'instant'});
  return true;
}

function githubSmsURL(url) {
  return url.origin === 'https://github.com' && /^\/sessions\/two-factor\/sms\/?$/.test(url.pathname);
}

// This receipt is available only to the authenticated chat UI. Never include
// private form contents, query strings, callback URLs or viewer credentials.
async function privateSignInStep(page,url,originalTab) {
  if (url.protocol !== 'https:') return;
  const host = url.hostname;
  if (githubSmsURL(url)) {
    const field = await page.evaluate(gitHubSmsField,originalTab ? 'bounds' : false);
    if (field) return {host,step:'github-sms',...(typeof field === 'object' && {keyboardField:field})};
  }
  if (url.origin === 'https://github.com' && /^\/sessions\/two-factor\/(?:passkey|webauthn)(?:\/|$)/.test(url.pathname))
    return {host,step:'github-passkey'};
  if ((url.origin === 'https://auth.openai.com' || url.origin === 'https://chatgpt.com') &&
      url.pathname === '/codex/device' && !url.search && !url.hash)
    return {host,step:'codex-device'};
  return {host,step:'provider'};
}

// Operate only GitHub's own resend button. Its separate form does not contain the OTP.
async function githubResend(item,action) {
  if (item.id!==action.tab || action.url!=='https://github.com/login' ||
      item.page.url()!=='https://github.com/sessions/two-factor/sms' ||
      !await item.page.evaluate(gitHubSmsField,false).catch(()=>false)) return;
  const reading=action.tool==='browser_read';
  if (reading ? action.offerSmsResend!==true : action.tool!=='browser_resend_sms') return;
  const {frameTree:{frame}}=await item.cdp.send('Page.getFrameTree');
  if (frame.url!==item.page.url()) return;
  const {executionContextId}=await item.cdp.send('Page.createIsolatedWorld',{
    frameId:frame.id,worldName:'Kolmogor verified GitHub SMS resend'
  });
  async function control(expected) {
    function find() {
      if (window!==window.top || location.href!=='https://github.com/sessions/two-factor/sms') return;
      const pick=label=>Array.from(document.querySelectorAll('button')).filter(b=>b.textContent.trim()===label);
      const menus=pick('More options'), choices=pick('Resend SMS');
      if (menus.length!==1 || choices.length!==1) return;
      const menu=menus[0], button=choices[0], form=button.form;
      if (menu.type!=='button' || !document.getElementById(menu.getAttribute('aria-controls'))?.contains(button) ||
          button.type!=='submit' || button.matches(':disabled,[aria-disabled=true]') || !form ||
          form.method!=='post' || form.action!=='https://github.com/sessions/two-factor/resend' ||
          (form.target && form.target!=='_self') || ['formaction','formmethod','formtarget'].some(k=>button.hasAttribute(k)) ||
          form.querySelector('input[name=sms_otp]')) return;
      return {menu,button};
    }
    const pair=find();
    if (!pair) return false;
    if (!expected) return pair.button;
    if (expected!==pair.button) return false;
    if (!pair.button.checkVisibility()) {
      if (!pair.menu.checkVisibility() || pair.menu.getAttribute('aria-expanded')!=='false') return false;
      pair.menu.click();
      for (let i=0;i<10 && !pair.button.checkVisibility();i++) await new Promise(resolve=>setTimeout(resolve,30));
    }
    if (find()?.button!==pair.button || !pair.button.checkVisibility({checkOpacity:true,checkVisibilityCSS:true})) return false;
    pair.button.click();
    return true;
  }
  const call=(expected)=>item.cdp.send('Runtime.callFunctionOn',{executionContextId,functionDeclaration:control.toString(),
    arguments:expected ? [{objectId:expected}] : [],awaitPromise:true,returnByValue:Boolean(expected)});
  const observed=await call();
  const objectId=observed.result?.objectId;
  if (!objectId || observed.exceptionDetails) return;
  const {node}=await item.cdp.send('DOM.describeNode',{objectId});
  const ref=[item.id,frame.loaderId,node.backendNodeId].join('.');
  const endpoint='https://github.com/sessions/two-factor/resend';
  if (reading) {
    const choice={tool:'browser_resend_sms',tab:action.tab,url:action.url,ref};
    return {ok:true,signInRequired:true,signInChoice:choice,output:JSON.stringify({nextAction:choice,
      message:'GitHub offers Resend SMS for this sign-in.'})};
  }
  if (action.ref!==ref) return;
  const response=item.page.waitForResponse(r=>r.url()===endpoint && r.request().method()==='POST' &&
    r.request().frame()===item.page.mainFrame(),{timeout:7000}).catch(()=>null);
  const sent=await call(objectId).catch(()=>null);
  if (sent && !sent.exceptionDetails && sent.result.value!==true)
    return {ok:false,output:'The observed resend control changed. No resend was dispatched.'};
  const receipt=await response;
  if (!receipt) return {ok:false,output:'The resend outcome is unconfirmed. Automatic retry is unavailable.'};
  const status=receipt.status();
  return status>=200 && status<400 ? {ok:true,output:'GitHub received the resend request (HTTP '+status+'). Delivery to the phone is unverified. The code field is on GitHub.'} :
    {ok:false,output:'GitHub rejected the resend request (HTTP '+status+'). Automatic retry is unavailable.'};
}

// Return only to a previously visited SMS form in this same GitHub login. This
// operation cannot start a challenge, resend a code, or navigate to an arbitrary URL.
async function githubSmsChoice(item,action) {
  if (item.id !== action.tab || action.url !== 'https://github.com/login') return;
  const currentURL = item.page.url(), current = new URL(currentURL);
  const sms = 'https://github.com/sessions/two-factor/sms';
  if (current.origin !== 'https://github.com') return;
  if (action.tool === 'browser_read' && githubSmsURL(current) && await item.page.evaluate(gitHubSmsField,false))
    return {ok:false,signInRequired:true,output:'GitHub’s SMS code field is ready in the original tab. Continue sign-in opens that field in chat.'};
  if (!['https://github.com/sessions/two-factor/webauthn','https://github.com/sessions/two-factor/passkey'].includes(currentURL)) return;
  const {entries,currentIndex} = await item.cdp.send('Page.getNavigationHistory');
  const from = entries[currentIndex], to = entries[currentIndex-1];
  if (from?.url !== currentURL || to?.url !== sms) return;
  const {frameTree:{frame}} = await item.cdp.send('Page.getFrameTree');
  if (frame.url !== currentURL || item.page.url() !== currentURL) return;
  const choice = {tool:'browser_resume_sms',tab:action.tab,url:action.url,ref:[item.id,frame.loaderId,from.id,to.id].join('.')};
  if (action.tool === 'browser_read')
    return {ok:true,signInChoice:choice,output:JSON.stringify({nextAction:choice,
      message:'GitHub previously displayed its SMS form in this exact tab. The prior SMS form is available.'})};
  if (action.ref !== choice.ref) return;
  await item.cdp.send('Page.navigateToHistoryEntry',{entryId:to.id});
  try {
    await item.page.waitForURL(sms,{waitUntil:'commit',timeout:5000});
    await item.page.waitForFunction(gitHubSmsField,false,{timeout:5000});
  } catch { return {ok:false,output:'GitHub did not confirm the SMS field. The outcome is unconfirmed.'}; }
  if (item.page.url() !== sms || !await continuesSignIn(item,action.url,false))
    return {ok:false,output:'The original sign-in changed. The outcome is unconfirmed.'};
  return {ok:true,output:'GitHub’s editable SMS field is ready in the original tab. No new code was requested. Continue sign-in opens that field in chat.'};
}

// An observed method can advance a same-origin verification flow. Each read exposes
// only a one-use handle. Private labels, destinations, and field values stay in Chrome.
async function verificationMethod(item, action) {
  if (item.id !== action.tab) return;
  const source = new URL(webURL(action.url)), url = new URL(item.page.url());
  if (source.protocol !== 'https:' || source.origin !== url.origin || !verificationPath.test(url.pathname)) return;
  const frame = (await item.cdp.send('Page.getFrameTree')).frameTree.frame;
  if (frame.url !== url.href) return;
  const {executionContextId} = await item.cdp.send('Page.createIsolatedWorld', {
    frameId:frame.id, worldName:'Kolmogor verification method'
  });
  function inspect(address, expected, pathPattern) {
    if (location.href !== address || self !== top) return;
    const visible = el => el.checkVisibility({checkOpacity:true,checkVisibilityCSS:true}) &&
      !el.closest('[inert],[hidden],[aria-hidden=true],[aria-disabled=true]') && !el.matches(':disabled');
    const inputs = [...document.querySelectorAll('input:not([type=hidden]),textarea,[contenteditable=true]')].filter(visible);
    if (inputs.some(e => e.matches('[autocomplete~="one-time-code"],[name="sms_otp"]'))) return {field:true};
    if (inputs.some(e => !e.matches('[type=radio],[type=checkbox],[type=button],[type=submit]'))) return;
    const methods = [], menus = [], sends = [];
    const patterns = {
      menu:/^(?:more options|try another way|use (?:a different|another) (?:verification |sign-in )?method|other (?:ways to sign in|verification methods))$/i,
      sms:/^(?:sms(?: code| verification)?|text message(?: \(sms\))?|(?:send (?:me )?)?a code (?:by|via) (?:sms|text message)|(?:use|send) (?:an? )?(?:sms|text message)(?: code)?)$/i,
      send:/^(?:send (?:me )?(?:a |the )?code|send (?:verification )?code|send (?:sms|text message))$/i
    };
    for (const el of document.querySelectorAll('button,summary,a[href],input[type=submit],[role=button],[role=menuitem]')) {
      if (!visible(el)) continue;
      const r = el.getBoundingClientRect();
      const x=(Math.max(r.left,0)+Math.min(r.right,innerWidth))/2, y=(Math.max(r.top,0)+Math.min(r.bottom,innerHeight))/2;
      if (!r.width || !r.height || !el.contains(document.elementFromPoint(x,y))) continue;
      const name = (el.getAttribute('aria-label') || (el.matches('input[type=submit]') ? el.value : el.textContent) || '').trim().replace(/\s+/g,' ');
      const smsConfirmation = /(?:^|\/)(?:sms|text-message)(?:\/|$)/i.test(location.pathname);
      const kind = patterns.menu.test(name) ? 'menu' :
        smsConfirmation && patterns.send.test(name) ? 'send' : patterns.sms.test(name) ? 'sms' : '';
      if (!kind || (kind === 'menu' && (el.getAttribute('aria-expanded') === 'true' || el.parentElement?.matches('details[open]')))) continue;
      const anchor=el.closest('a[href]'), form=el.form;
      const submits = form && el.type === 'submit';
      const destination = anchor?.href || (submits ? (el.getAttribute('formaction') === null ? form.action : el.formAction) : '');
      if (anchor && (!['','_self'].includes(anchor.target) || anchor.hasAttribute('download'))) continue;
      if (form && el.type === 'submit' && (!['','_self'].includes(form.target) || el.hasAttribute('formtarget') ||
          form.querySelector('input[type=password],input[autocomplete~="one-time-code"]'))) continue;
      if (destination) {
        const target=new URL(destination,location.href);
        if (target.origin!==location.origin || target.username || target.password ||
            !(new RegExp(pathPattern,'i')).test(target.pathname)) continue;
      }
      (kind === 'menu' ? menus : kind === 'sms' ? methods : sends).push({el,kind,destination});
    }
    const group = methods.length ? methods : sends.length ? sends : menus;
    if (group.length !== 1) return;
    const {el,kind,destination}=group[0];
    const state = window.kolmogorMethodState ??= { used:new Set() };
    if (state.used.has(kind)) return;
    if (!expected) {
      const ref=kind+'.'+crypto.randomUUID();
      state.offer={ref,el,kind,destination};
      return {ref,kind};
    }
    const offer=state.offer;
    if (!offer || offer.ref !== expected || offer.el !== el || offer.kind !== kind || offer.destination !== destination) return;
    state.offer=null;
    state.used.add(kind);
    el.click();
    return {clicked:true,kind};
  }
  const read=action.tool==='browser_read';
  const reply=await item.cdp.send('Runtime.callFunctionOn',{executionContextId,functionDeclaration:inspect.toString(),
    arguments:[{value:url.href},{value:read ? '' : action.ref},{value:verificationPath.source}],returnByValue:true});
  if (reply.exceptionDetails) {
    if (!read) throw Error('Verification method outcome unconfirmed');
    return;
  }
  const result=reply.result.value;
  if (read && result?.field) return {ok:false,signInRequired:true,output:'The verification-code field is visible in the original tab. Continue sign-in opens that field in chat.'};
  if (!read) return result?.clicked ? {ok:true,output:'Activated the observed '+({menu:'verification options',sms:'SMS method',send:'send-code control'}[result.kind])+'. The next step is unverified.'} : undefined;
  if (!result?.ref) return;
  const choice={tool:'browser_choose_method',tab:action.tab,url:action.url,ref:result.ref};
  return {ok:true,signInChoice:choice,output:JSON.stringify({nextAction:choice,
    method:result.kind})};
}

// Use only a non-secret identifier that the user explicitly named for Outlook
// in this turn. The CLI gets a one-use reference, never access to the form.
async function microsoftIdentifier(item, action, email) {
  if (!email || email.length>254 || !/^[\w.+-]+@[\w.-]+\.[a-z]{2,63}$/i.test(email) ||
      item.id!==action.tab || !['browser_read','browser_enter_identifier'].includes(action.tool) ||
      !['https://outlook.office.com','https://outlook.cloud.microsoft','https://outlook.live.com'].includes(new URL(action.url).origin)) return;
  const current=item.page.url();
  if (new URL(current).origin!=='https://login.microsoftonline.com') return;
  const {frameTree:{frame}}=await item.cdp.send('Page.getFrameTree');
  if (frame.url!==current) return;
  const ref='identifier.'+frame.loaderId;
  const reading=action.tool==='browser_read';
  if (!reading && action.ref!==ref) return;
  const {executionContextId}=await item.cdp.send('Page.createIsolatedWorld',{frameId:frame.id,worldName:'Kolmogor Microsoft identifier'});
  function formStep(expected,email,submit) {
    if (window!==top || location.href!==expected) return false;
    const visible=el=>el.checkVisibility({checkOpacity:true,checkVisibilityCSS:true}) && el.getBoundingClientRect().height>0;
    const visibleFields=()=>[...document.querySelectorAll('input:not([type=hidden]),textarea,iframe')].filter(visible)
      .filter(e=>!e.matches('input[type=submit],input[type=button],input[type=checkbox]'));
    const fields=visibleFields();
    if (fields.length!==1) return false;
    const field=fields[0],form=field.form;
    if (!field.matches('input[type=email][name=loginfmt]') || field.readOnly || field.disabled ||
        (field.value && field.value.toLowerCase()!==email.toLowerCase()) || !form ||
        form.method!=='post' || new URL(form.action).origin!==location.origin ||
        !['','_self','_top','_parent'].includes(form.target.toLowerCase())) return false;
    const button=document.getElementById('idSIButton9');
    const available=()=>location.href===expected && visibleFields().length===1 && new URL(form.action).origin===location.origin &&
      ['','_self','_top','_parent'].includes(form.target.toLowerCase()) && button?.isConnected && button.form===form && field.form===form &&
      visible(button) && visible(field) && !button.matches(':disabled,[aria-disabled=true],[formtarget],[formaction]') &&
      button.type==='submit' && (button.innerText||button.value||'').trim()==='Next';
    if (!available()) return false;
    if (submit) {
      Object.getOwnPropertyDescriptor(HTMLInputElement.prototype,'value').set.call(field,email);
      field.dispatchEvent(new Event('input',{bubbles:true}));
      field.dispatchEvent(new Event('change',{bubbles:true}));
      if (!available() || field.value!==email) return false;
      button.click();
    }
    return true;
  }
  const out=await item.cdp.send('Runtime.callFunctionOn',{executionContextId,functionDeclaration:formStep.toString(),
    arguments:[current,email,!reading].map(value=>({value})),returnByValue:true});
  if (out.exceptionDetails && !reading) throw Error('Identifier submission outcome unconfirmed');
  if (out.result.value!==true) return;
  if (!reading) {
    // The identity service can replace its form in place after an asynchronous check.
    await item.page.waitForFunction(() => !document.querySelector('input[name=loginfmt]')?.checkVisibility({checkOpacity:true,checkVisibilityCSS:true}),
      undefined,{timeout:3500}).catch(()=>{});
    return {ok:true,output:'Submitted the requested Outlook email. Read the original tab to verify the next step.'};
  }
  const signInChoice={tool:'browser_enter_identifier',tab:action.tab,url:action.url,ref};
  return {ok:true,signInChoice,output:JSON.stringify({nextAction:signInChoice,step:'Microsoft is asking for the Outlook email named in this request.'})};
}

// Only disclose the kind of visible control, never field values or private URLs.
// Used exclusively by the authenticated human sign-in routes. Chrome owns the saved
// credential. The worker observes the browser's autofill state, never the field value.
async function outlookSavedLogin(item,action) {
  const unavailable = () => ({ok:false});
  if (item.id !== action.tab || !['https://outlook.office.com','https://outlook.cloud.microsoft','https://outlook.live.com'].includes(new URL(webURL(action.url)).origin)) return unavailable();
  const address=item.page.url(), request=new URL(address);
  if (request.origin!=='https://login.microsoftonline.com' || request.username || request.password || request.hash ||
      !/^\/(?:common|organizations|consumers|[a-f\d-]{36})\/oauth2\/(?:v2\.0\/)?authorize\/?$/i.test(request.pathname)) return unavailable();
  const callbacks=request.searchParams.getAll('redirect_uri'),clients=request.searchParams.getAll('client_id');
  if (callbacks.length!==1 || !URL.canParse(callbacks[0]) || clients.length!==1 ||
      !['9199bf20-a13f-4107-85dc-02114787ef48','00000002-0000-0ff1-ce00-000000000000'].includes(clients[0].toLowerCase())) return unavailable();
  const callback=new URL(callbacks[0]);
  if (!['https://outlook.office.com','https://outlook.cloud.microsoft','https://outlook.live.com'].includes(callback.origin) ||
      !['/','/owa/','/mail/'].includes(callback.pathname) || callback.username || callback.password || callback.search || callback.hash) return unavailable();
  const frame=(await item.cdp.send('Page.getFrameTree')).frameTree.frame;
  if (frame.url !== address || (action.document && frame.loaderId !== action.document)) return unavailable();
  const {executionContextId}=await item.cdp.send('Page.createIsolatedWorld',{frameId:frame.id,worldName:'Kolmogor approved Chrome AutoFill'});
  function check(url,operation,expected,ticket) {
    if (self!==top || location.href!==url || location.origin!=='https://login.microsoftonline.com') return;
    const visible=e=>e?.isConnected && e.checkVisibility({checkOpacity:true,checkVisibilityCSS:true}) &&
      e.getBoundingClientRect().height>0 && !e.closest('[inert],[aria-hidden=true]');
    const formFields=[...document.querySelectorAll('input[type=password],iframe,textarea,[contenteditable=true],input[autocomplete=one-time-code]')].filter(visible);
    if (formFields.length!==1) return;
    const field=formFields[0], form=field.form, button=document.getElementById('idSIButton9'), label=document.getElementById('displayName');
    if (!field.matches('input[type=password][name=passwd]') || field.disabled || field.readOnly || !form || !visible(label) ||
        form.method!=='post' || new URL(form.action).origin!==location.origin || !['','_self','_top'].includes(form.target.toLowerCase()) ||
        button?.form!==form || !visible(button) || !button.matches('input[type=submit],button[type=submit]') ||
        button.matches(':disabled,[aria-disabled=true],[formaction],[formtarget],[formmethod]') ||
        (button.innerText||button.value||'').trim().toLowerCase()!=='sign in') return;
    const account=label.textContent.trim().toLowerCase();
    if (!/^[a-z0-9.!#$%&'*+/=?^_{}|~-]+@[a-z0-9.-]+\.[a-z]{2,63}$/.test(account) || account.length>254) return;
    // Microsoft may carry the sign-in identity in both login and loginfmt.
    // Check the fields actually associated with this form each time, including
    // immediately before submitting. Never inspect a password field's value.
    const identifiers=[...form.elements].filter(el=>
      ['login','loginfmt'].includes(el.name) && !el.matches(':disabled'));
    if (!identifiers.length || !identifiers.every(el=>el instanceof HTMLInputElement &&
        ['hidden','text','email'].includes(el.type) && el.value.trim().toLowerCase()===account)) return;
    const ready=field.matches(':-webkit-autofill');
    if (operation==='submit_saved_login') {
      const pending=globalThis.kolmogorSavedLogin;
      delete globalThis.kolmogorSavedLogin;
      if (!ready || account!==expected || !pending || pending.ticket!==ticket || pending.account!==account ||
          performance.now()>=pending.deadline || pending.field!==field || pending.form!==form || pending.button!==button || pending.label!==label ||
          pending.action!==form.action || pending.href!==location.href) return;
      button.click();
      return {submitted:true};
    }
    if (operation==='prepare_saved_login' && ready)
      globalThis.kolmogorSavedLogin={ticket,account,field,form,button,label,action:form.action,href:location.href,deadline:performance.now()+90000};
    return {account,ready};
  }
  const r=await item.cdp.send('Runtime.callFunctionOn',{executionContextId,functionDeclaration:check.toString(),
    arguments:[address,action.tool,action.account||'',action.ticket||''].map(value=>({value})),returnByValue:true});
  const data=r.result?.value;
  if (r.exceptionDetails || !data) return unavailable();
  if (action.tool==='submit_saved_login') return {ok:data.submitted===true};
  if (item.page.url()!==address || (await item.cdp.send('Page.getFrameTree')).frameTree.frame.loaderId!==frame.loaderId) return unavailable();
  return {ok:true,status:{ready:data.ready===true,account:data.account,document:frame.loaderId}};
}

async function signInHandoff(item, action) {
  const location = item.page.url();
  let message = 'This tab opened a private sign-in page.';
  if (action.tool === 'browser_read' && item.id === action.tab &&
      new URL(location).origin === 'https://login.microsoftonline.com') {
    const password = await item.page.evaluate(() => Array.from(document.querySelectorAll('input[type=password]'))
      .some(field => !field.disabled && field.checkVisibility({checkOpacity:true,checkVisibilityCSS:true}))).catch(() => false);
    if (password && item.page.url() === location && await continuesSignIn(item,action.url,false))
      message = 'Microsoft is asking for a password in the original sign-in tab.';
  }
  return {ok:false,signInRequired:true,output:message+' Continue sign-in opens the original tab. Sign-in is unverified.'};
}

async function githubReturn(item, observedURL) {
  if (new URL(observedURL).origin !== 'https://github.com') return;
  const history = await item.cdp.send('Page.getNavigationHistory');
  if (history.currentIndex < 2) return;
  const entry = history.entries[history.currentIndex];
  if (entry.url !== item.page.url() || new URL(entry.url).origin !== 'https://github.com') return;
  let i = history.currentIndex - 1;
  for (; i >= 0; --i) {
    try { webURL(history.entries[i].url); break; }
    catch (error) { if (!(error instanceof AuthorizationPage)) return; }
  }
  if (i === history.currentIndex - 1 || history.entries[i]?.url !== observedURL) return;
  const login = await item.page.evaluate(expected => location.href === expected && location.origin === 'https://github.com'
    ? document.querySelector('meta[name="user-login"]')?.content : null, entry.url);
  if (/^[a-z0-9](?:[a-z0-9-]{0,37}[a-z0-9])?$/i.test(login || '') && item.page.url() === entry.url)
    return {host:'github.com',step:'signed-in',login};
}

// Runs in the isolated world on the exact AX node resolved by Chrome. Input
// coordinates and keystrokes never come from the foreground desktop.
function prepareInput(tool, expectedURL, receipt, key, point) {
  const target = this;
  const sensitive = 'input[type=password],input[type=file],[autocomplete~="one-time-code"],[autocomplete~="current-password"],[autocomplete~="new-password"]';
  function available() {
    const anchor = target.closest('a[href]');
    if (point && (target.getRootNode()!==document || target.matches('html,body') ||
        target.closest('iframe,frame,object,embed,input,select,textarea,label,[contenteditable]:not([contenteditable="false"])') ||
        document.querySelector(sensitive) || document.elementFromPoint(point.x,point.y)!==target)) return false;
    return window === top && target.ownerDocument === document && location.href === expectedURL && target.isConnected &&
      target.checkVisibility({checkOpacity:true,checkVisibilityCSS:true}) &&
      !target.closest('[inert],:disabled,[aria-disabled=true]') && !target.matches(sensitive) &&
      !target.closest('label')?.control?.matches(sensitive) &&
      !target.form?.querySelector(sensitive) &&
      (!anchor || ['http:', 'https:'].includes(new URL(anchor.href).protocol));
  }
  if (!available()) return;
  const mouse = tool === 'browser_click' || tool === 'browser_click_at';
  if (!mouse) target.focus({preventScroll:true});
  else if (!point) target.scrollIntoView({block:'nearest',inline:'nearest',behavior:'instant'});
  if (!available() || (!mouse && target.getRootNode().activeElement !== target)) return;
  const rect = target.getBoundingClientRect();
  const x = point?.x ?? (Math.max(0,rect.left) + Math.min(innerWidth,rect.right)) / 2;
  const y = point?.y ?? (Math.max(0,rect.top) + Math.min(innerHeight,rect.bottom)) / 2;
  if (mouse && !target.contains(target.getRootNode().elementFromPoint(x,y))) return;
  const events = mouse ? ['pointerdown','mousedown','pointerup','mouseup','click'] : ['keydown','keyup'];
  const controller = new AbortController();
  const timer = setTimeout(() => controller.abort(), 2000);
  const finish = () => {clearTimeout(timer); controller.abort();};
  window[receipt + 'Stop'] = finish;
  for (const type of events) window.addEventListener(type, event => {
    if (!event.isTrusted || (mouse ? event.button !== 0 : event.key !== (key === 'Space' ? ' ' : key))) return;
    if (!available() || !event.composedPath().includes(target) ||
        (!mouse && target.getRootNode().activeElement !== target)) {
      event.preventDefault();
      event.stopImmediatePropagation();
      return;
    }
    if (type === (mouse ? 'click' : 'keydown')) window[receipt]('observed');
  }, {capture:true,signal:controller.signal});
  return {x,y};
}

// If the renderer navigates between the final check and input dispatch, the
// replacement document must not receive that gesture. Install before its scripts.
function guardReplacementDocument(name) {
  const controller = new AbortController();
  for (const type of ['pointerdown','mousedown','pointerup','mouseup','click','keydown','keypress','keyup','beforeinput'])
    window.addEventListener(type,event => {
      if (event.isTrusted) { event.preventDefault(); event.stopImmediatePropagation(); }
    },{capture:true,signal:controller.signal});
  window[name] = () => controller.abort();
  setTimeout(()=>controller.abort(),5000);
}

async function nativeInput(page, cdp, frame, objectId, executionContextId, action, point = null) {
  const mouse = action.tool === 'browser_click' || action.tool === 'browser_click_at';
  if (!mouse && !['Enter','Escape','Space','ArrowUp','ArrowDown','ArrowLeft','ArrowRight'].includes(action.key)) return {ok:false,output:'Unsupported key.'};
  const name = 'kolmogorInput' + require('node:crypto').randomBytes(12).toString('hex');
  let received = false, navigationGuard;
  const expires = Date.now() + 1500;
  const observed = event => {
    if (event.name === name && event.executionContextId === executionContextId && event.payload === 'observed') received = true;
  };
  cdp.on('Runtime.bindingCalled',observed);
  try {
    await cdp.send('Page.enable');
    await cdp.send('Runtime.enable');
    navigationGuard = await cdp.send('Page.addScriptToEvaluateOnNewDocument',{
      source:'('+guardReplacementDocument.toString()+')('+JSON.stringify(name+'Release')+')',worldName:'Kolmogor workspace actions'
    });
    await cdp.send('Runtime.addBinding',{name,executionContextId});
    const ready = await cdp.send('Runtime.callFunctionOn',{objectId,functionDeclaration:prepareInput.toString(),
      arguments:[action.tool,action.url,name,action.key || '',point].map(value=>({value})),returnByValue:true});
    const position = ready.result.value;
    if (ready.exceptionDetails || !position) return {ok:false,output:'The observed control is unavailable, covered, or lost focus.'};
    const current = (await cdp.send('Page.getFrameTree')).frameTree.frame;
    if (Date.now() > expires - 500 || current.loaderId !== frame.loaderId || current.url !== action.url) return {ok:false,output:'The page changed. Read it again.'};
    if (mouse) await page.mouse.click(position.x,position.y);
    else await page.keyboard.press(action.key);
    // Flush earlier binding notifications even when the action navigated.
    await cdp.send('Page.getFrameTree');
    if (!received) throw Error('Input outcome unconfirmed');
    return {ok:true,output:'Chrome delivered the input to the observed control. The result is unverified.'};
  } finally {
    if (navigationGuard) {
      await cdp.send('Page.removeScriptToEvaluateOnNewDocument',navigationGuard).catch(()=>{});
      const world = await cdp.send('Page.createIsolatedWorld',{frameId:frame.id,worldName:'Kolmogor workspace actions'}).catch(()=>null);
      if (world) await cdp.send('Runtime.callFunctionOn',{executionContextId:world.executionContextId,
        functionDeclaration:'function(name){window[name]?.(); delete window[name];}',arguments:[{value:name+'Release'}]}).catch(()=>{});
    }
    cdp.off('Runtime.bindingCalled',observed);
    await cdp.send('Runtime.callFunctionOn',{objectId,functionDeclaration:
      'function(name){ window[name+"Stop"]?.(); delete window[name+"Stop"]; delete window[name]; }',
      arguments:[{value:name}]}).catch(()=>{});
    await cdp.send('Runtime.removeBinding',{name}).catch(()=>{});
  }
}

// Keep capture in the selected renderer. Its timestamp, pixels and viewport are
// checked before a gesture. No screenshot or coordinate addresses the OS desktop.
async function visualAction(page, cdp, frame, action) {
  const failure = output => ({ok:false,output});
  const expired = () => failure('The visual observation changed. Get a fresh screenshot.');
  const blocked = () => failure('Visual control is unavailable on this page. Use browser_read for controls or a sign-in handoff.');
  if (frame.url !== action.url || /(?:^|[/_.-])(?:log[-_]?in|sign[-_]?in|auth|passkey|password|verify|verification|challenge|recovery)(?:$|[/_.-])/i.test(new URL(frame.url).pathname))
    return blocked();
  const {executionContextId} = await cdp.send('Page.createIsolatedWorld',{frameId:frame.id,worldName:'Kolmogor workspace actions'});
  // Search the browser's DOM, including shadow trees. Never return field values.
  const privateControls = 'input[type="password"],input[autocomplete~="one-time-code"],input[autocomplete~="current-password"],input[autocomplete~="new-password"],iframe,frame,object,embed';
  let navigated = false;
  const invalidate = () => {navigated = true;};
  page.on('framenavigated',invalidate);
  async function state() {
    if (navigated || page.frames().length !== 1 || page.url()!==frame.url) return;
    const now = (await cdp.send('Page.getFrameTree')).frameTree.frame;
    if (now.id!==frame.id || now.loaderId!==frame.loaderId || now.url!==frame.url) return;
    await cdp.send('DOM.getDocument',{depth:0});
    const {searchId,resultCount} = await cdp.send('DOM.performSearch',{query:privateControls,includeUserAgentShadowDOM:true});
    await cdp.send('DOM.discardSearchResults',{searchId});
    if (resultCount) return;
    const viewport = await cdp.send('Runtime.callFunctionOn',{executionContextId,returnByValue:true,
      functionDeclaration:'function(){return visualViewport?.scale===1 ? [innerWidth,innerHeight,scrollX,scrollY] : null;}'});
    const v=viewport.result.value;
    if (v && v[0]>0 && v[0]<=4096 && v[1]>0 && v[1]<=4096) return v;
  }
  try {
    const before = await state();
    if (!before) return blocked();
    const [width,height] = before;
    const {x,y}=action;
    let target;
    if (action.tool!=='browser_screenshot') {
      if (![x,y].every(Number.isInteger) || x<0 || x>=width || y<0 || y>=height) return failure('Point outside the observed viewport.');
      const hit=await cdp.send('DOM.getNodeForLocation',{x,y});
      if (hit.frameId!==frame.id || !hit.backendNodeId) return expired();
      // A glyph can hit a DOM Text node. Hold its owning element through the
      // second capture; replacing even a pixel-identical element invalidates input.
      const {result}=await cdp.send('Runtime.callFunctionOn',{executionContextId,
        functionDeclaration:'function(x,y){return document.elementFromPoint(x,y);}',arguments:[{value:x},{value:y}]});
      target=result.objectId;
      if (!target) return expired();
    }
    let pixels;
    for (const quality of [60,28,10]) {
      // Redact editable controls. Chrome's own address bar, prompts, and other
      // tabs are outside the viewport. The screenshot has one pixel per CSS pixel.
      pixels = await page.screenshot({type:'jpeg',quality,scale:'css',timeout:3500,
        mask:[page.locator('input,textarea,select,[contenteditable]:not([contenteditable="false"])')],maskColor:'#404040'});
      if (pixels.length<=42000) break;
    }
    if (pixels.length>42000) return failure('This viewport is too detailed for image delivery. Use the page reader.');
    const after = await state();
    if (navigated || !after || before.some((n,i)=>n!==after[i])) return expired();
    const ref = require('node:crypto').createHash('sha256')
      .update(JSON.stringify([action.tab,frame.url,frame.loaderId,...after])).update(pixels).digest('hex');
    if (action.tool === 'browser_screenshot') return {ok:true,ref,image:pixels.toString('base64'),
      output:JSON.stringify({tab:action.tab,url:action.url,ref,width,height,origin:'top-left'})};
    if (ref!==action.ref) return expired();
    return await nativeInput(page,cdp,frame,target,executionContextId,action,{x,y});
  } finally {page.off('framenavigated',invalidate);}
}

async function browserAction(context, action) {
  const result = (ok, output) => ({ok, output: typeof output === 'string' ? output : JSON.stringify(output)});
  const target = async page => {
    const cdp = await context.newCDPSession(page);
    const {targetInfo} = await cdp.send('Target.getTargetInfo');
    return {page,cdp,id:targetInfo.targetId,opener:targetInfo.openerId};
  };
  if (action.tool === 'browser_open') {
    const url = webURL(action.url);
    const page = await context.newPage();
    // A timeout or redirect after navigation may still have opened the tab. Never replay it.
    await page.goto(url,{waitUntil:'commit',timeout:12000});
    return result(true,{tab:(await target(page)).id,url:webURL(page.url())});
  }
  const tabs = [];
  let selected;
  const signIns = [];
  const savedLogin = ['inspect_saved_login','prepare_saved_login','submit_saved_login'].includes(action.tool);
  const checkSignIn = savedLogin || ['browser_read','focus_sign_in','inspect_sign_in','browser_choose_method','browser_choose_account','browser_enter_identifier','browser_resume_sms','browser_resend_sms'].includes(action.tool);
  for (const page of context.pages()) {
    try { webURL(page.url()); }
    catch (error) {
      if (checkSignIn && error instanceof AuthorizationPage) {
        const item = await target(page);
        if (item.id === action.tab || item.opener === action.tab) signIns.push(item);
      }
      continue;
    }
    const item = await target(page);
    if (action.tool === 'browser_tabs') {
      tabs.push({tab:item.id,url:page.url(),title:(await page.title()).slice(0,100)});
      if (tabs.length >= 40) break;
    }
    else if (item.id === action.tab) selected = item;
  }
  if (action.tool === 'browser_tabs') return result(true,tabs);
  // A popup can outlive its opener. Only link it while the observed opener still has the same URL.
  const matching = [];
  for (const item of signIns) {
    const fromOpener = item.id !== action.tab;
    if (fromOpener && selected?.page.url() !== action.url) continue;
    if (await continuesSignIn(item,action.url,fromOpener)) matching.push(item);
  }
  if (savedLogin) return matching.length===1 ? outlookSavedLogin(matching[0],action) : {ok:false};
  if (action.tool === 'inspect_sign_in') {
    if (matching.length === 1) {
      const page = matching[0].page, url = new URL(page.url());
      // Recheck history after capturing the URL in case the target navigated.
      const fromOpener = matching[0].id !== action.tab;
      if ((!fromOpener || selected?.page.url() === action.url) &&
          await continuesSignIn(matching[0],action.url,fromOpener) && page.url() === url.href) {
        const status = await privateSignInStep(page,url,!fromOpener);
        if (status && page.url() === url.href) return {ok:true,status};
      }
    } else if (!matching.length && selected) {
      const status = await githubReturn(selected,action.url);
      if (status) return {ok:true,status};
    }
    return result(false,'Sign-in tab unavailable.');
  }
  if (matching.length === 1) {
    if (action.tool === 'focus_sign_in') {
      const {page} = matching[0], url = page.url();
      await page.bringToFront();
      if (page.url() !== url || !await continuesSignIn(matching[0], action.url, matching[0].id !== action.tab) ||
          (matching[0].id !== action.tab && selected?.page.url() !== action.url))
        return result(false,'The sign-in tab changed.');
      if (githubSmsURL(new URL(url)))
        await page.evaluate(gitHubSmsField,true);
      if (page.url() !== url) return result(false,'The sign-in tab changed.');
      const inset = githubSmsURL(new URL(url)) && matching[0].id === action.tab
        ? await page.evaluate(()=>Math.max(0,window.outerHeight-window.innerHeight)) : undefined;
      return {...result(true,'Sign-in tab selected.'),inset};
    }
    if (action.offerSmsResend===true || action.tool==='browser_resend_sms') {
      const resend=await githubResend(matching[0],action);
      if (resend) return resend;
      if (action.tool==='browser_resend_sms') return result(false,'The original resend control is unavailable.');
    }
    if (action.tool === 'browser_read' || action.tool === 'browser_choose_method') {
      const choice = await verificationMethod(matching[0],action);
      if (choice) return choice;
      if (action.tool === 'browser_choose_method') return result(false,'The verification control changed. The previous reference has expired.');
    }
    if (action.tool === 'browser_read' || action.tool === 'browser_resume_sms') {
      const sms = await githubSmsChoice(matching[0],action);
      if (sms) return sms;
    }
    if (action.tool === 'browser_resume_sms') return result(false,'The SMS choice has changed. The previous reference has expired.');
    const identifier = await microsoftIdentifier(matching[0],action,action.requestedOutlookEmail);
    if (identifier) return identifier;
    if (action.tool === 'browser_enter_identifier') return result(false,'The original identifier form is unavailable.');
    const choice = await googleAccountChoice(matching[0],action,action.verifiedGoogleEmail);
    if (choice) return choice;
    return signInHandoff(matching[0],action);
  }
  if (action.tool === 'focus_sign_in') return result(false,'The sign-in tab is no longer available.');
  if (['browser_choose_method','browser_resume_sms','browser_resend_sms'].includes(action.tool)) return result(false,'The original SMS choice is unavailable.');
  if (action.tool === 'browser_enter_identifier') return result(false,'The original identifier form is unavailable.');
  if (action.tool === 'browser_choose_account') return result(false,'The account chooser changed. The previous reference has expired.');
  if (!selected) return result(false,'Tab unavailable.');
  const {page,cdp} = selected;
  const url = webURL(page.url());
  const {frameTree:{frame}} = await cdp.send('Page.getFrameTree');
  if (new URL(frame.url).origin !== new URL(url).origin || action.url !== url) return result(false,'The page changed.');
  if (['browser_screenshot','browser_click_at','browser_press_at'].includes(action.tool))
    return visualAction(page,cdp,frame,action);
  if (action.tool === 'browser_read') {
    const {nodes} = await cdp.send('Accessibility.getFullAXTree',{frameId:frame.id});
    const document = nodes.find(node => !node.ignored && node.role?.value === 'RootWebArea');
    const title = document ? label(document) : '';
    const controls = [], headings = [], text = [];
    let size = 0;
    for (const node of nodes) {
      if (node.ignored) continue;
      const role = node.role?.value, name = label(node);
      if (role === 'heading' && name && headings.length < 16) headings.push(name);
      if (roles.has(role) && node.backendDOMNodeId && controls.length < 32)
        controls.push({role,label:name,ref:frame.loaderId + '.' + node.backendDOMNodeId});
      else if (role === 'StaticText' && name && size < 1800) { text.push(name); size += name.length; }
    }
    return result(true,{tab:action.tab,url,title,headings,text:text.join(' ').slice(0,1800),controls});
  }
  const [document,number] = String(action.ref).split('.');
  if (document !== frame.loaderId || !/^[1-9]\d{0,9}$/.test(number)) return result(false,'The page changed. Read it again.');
  const backendNodeId = Number(number);
  const {nodes} = await cdp.send('Accessibility.getPartialAXTree',{backendNodeId,fetchRelatives:false});
  const node = nodes.find(n=>n.backendDOMNodeId===backendNodeId);
  if (!node || node.ignored || !roles.has(node.role?.value) || label(node)!==action.label)
    return result(false,'The control changed.');
  const {executionContextId} = await cdp.send('Page.createIsolatedWorld',{frameId:frame.id,worldName:'Kolmogor workspace actions'});
  const {object} = await cdp.send('DOM.resolveNode',{backendNodeId,executionContextId});
  if (action.tool === 'browser_click' || action.tool === 'browser_press')
    return nativeInput(page,cdp,frame,object.objectId,executionContextId,action);
  if (action.tool !== 'browser_fill') return result(false,'Unknown action.');
  function fill(value, expectedURL) {
    if (this.ownerDocument!==document || location.href!==expectedURL || !this.isConnected || !this.getClientRects().length ||
        this.matches(':disabled,[aria-disabled=true],[autocomplete~="one-time-code"],[autocomplete~="current-password"],[autocomplete~="new-password"]') ||
        this.closest('[inert]')) return 'Control unavailable';
    const proto = this instanceof HTMLTextAreaElement ? HTMLTextAreaElement.prototype :
      this instanceof HTMLInputElement && ['text','email','url','tel','number','search'].includes(this.type) ? HTMLInputElement.prototype : null;
    if (this.readOnly || (!proto && !this.isContentEditable)) return 'Field unavailable';
    this.focus();
    if (proto) Object.getOwnPropertyDescriptor(proto,'value').set.call(this,value);
    else this.textContent = value;
    this.dispatchEvent(new Event('input',{bubbles:true}));
    this.dispatchEvent(new Event('change',{bubbles:true}));
    return 'dispatched';
  }
  const observed = await cdp.send('Runtime.callFunctionOn',{objectId:object.objectId,functionDeclaration:fill.toString(),
    arguments:[{value:action.text},{value:url}],returnByValue:true});
  if (observed.exceptionDetails) throw Error('Action outcome unconfirmed');
  if (observed.result.value !== 'dispatched') return result(false,observed.result.value);
  return result(true,'Action dispatched to the observed control. The result is unverified.');
}

// The emulation belongs to this CDP session. Closing the human viewer
// detaches it and restores the original tab without reloading the challenge.
async function mobileSignInViewport(context,{tab,url,width,height}) {
  if (url !== 'https://github.com/login' || !Number.isInteger(width) || width < 240 || width > 800 ||
      !Number.isInteger(height) || height < 140 || height > 900) throw Error('Invalid phone viewport');
  for (const page of context.pages()) {
    if (!githubSmsURL(new URL(page.url()))) continue;
    const cdp = await context.newCDPSession(page);
    let changed = false;
    async function restore() {
      if (changed) await cdp.send('Emulation.clearDeviceMetricsOverride').catch(()=>{});
      await cdp.detach().catch(()=>{});
    }
    try {
      const {targetInfo} = await cdp.send('Target.getTargetInfo');
      if (targetInfo.targetId !== tab || !await continuesSignIn({cdp,page},url,false)) {
        await cdp.detach();
        continue;
      }
      await page.bringToFront();
      async function resize(w,h) {
        if (!Number.isInteger(w) || w<240 || w>800 || !Number.isInteger(h) || h<140 || h>900 ||
            !githubSmsURL(new URL(page.url())) || !await page.evaluate(gitHubSmsField,false)) return false;
        await cdp.send('Emulation.setDeviceMetricsOverride',{
          mobile:true,width:w,height:h,deviceScaleFactor:1,screenWidth:w,screenHeight:h
        });
        changed = true;
        await page.evaluate(()=>{
          const field = document.activeElement;
          if (!field?.matches('input[name=sms_otp]')) return;
          const scroll = {block:'nearest',inline:'nearest',behavior:'instant'};
          field.scrollIntoView(scroll);
          const submit = field.form?.querySelector('button[type=submit],input[type=submit],button:not([type])');
          if (!submit?.checkVisibility()) return;
          const start = field.getBoundingClientRect(), end = submit.getBoundingClientRect();
          if (end.top >= start.top && end.bottom-start.top <= window.innerHeight) submit.scrollIntoView(scroll);
        });
        return true;
      }
      if (!await resize(width,height) || !await page.evaluate(gitHubSmsField,'phone')) throw Error('The sign-in changed');
      return {page,restore,resize};
    } catch (error) {
      await restore();
      throw error;
    }
  }
  throw Error('The original sign-in is unavailable');
}

async function mobileDisplay(layout) {
  const pw = require(require.resolve('playwright',{paths:['/opt/workspace-tools']}));
  const browser = await pw.chromium.connectOverCDP('http://127.0.0.1:9222');
  try {
    const {page,restore,resize} = await mobileSignInViewport(browser.contexts()[0],layout);
    let socket, deadline, visibility, control;
    try {
      if (layout.view) {
        if (!/^[a-f0-9-]{36}$/.test(layout.view)) throw Error('Invalid viewer');
        control = require('node:net').createServer({allowHalfOpen:true},peer => {
          peer.setTimeout(2000,()=>peer.destroy());
          let data = '';
          peer.setEncoding('ascii');
          peer.on('error',()=>{});
          peer.on('data',part=>{ data+=part; if(data.length>8) peer.destroy(); });
          peer.on('end',async()=>{
            const dims = /^(\d{3})x(\d{3})$/.exec(data);
            try { peer.end(dims && await resize(Number(dims[1]),Number(dims[2])) ? '1':'0'); }
            catch { peer.destroy(); }
          });
        });
        // A private, per-viewer Unix socket accepts dimensions only, inside this browser pod.
        await new Promise((resolve,reject)=>control.once('error',reject).listen('/tmp/kolmogor-size-'+layout.view+'.sock',resolve));
      }
      socket = require('node:net').connect(5900,'127.0.0.1');
      const stop = () => socket.destroy();
      const closed = new Promise(resolve => socket.once('close',resolve));
      const navigated = frame => {
        if (frame === page.mainFrame() && !githubSmsURL(new URL(frame.url()))) stop();
      };
      page.on('framenavigated',navigated);
      page.once('close',stop);
      process.stdin.once('end',stop);
      process.stdin.once('error',stop);
      socket.on('error',stop);
      deadline = setTimeout(stop,14*60*1000);
      visibility = setInterval(async () => {
        try { if (!await page.evaluate(()=>document.visibilityState==='visible')) stop(); }
        catch { stop(); }
      },1000);
      process.stdin.pipe(socket).pipe(process.stdout);
      await closed;
    } finally {
      control?.close();
      clearTimeout(deadline);
      clearInterval(visibility);
      socket?.destroy();
      await restore();
    }
  } finally { await browser.close(); }
}

module.exports = {browserAction,webURL,mobileSignInViewport};
if (process.argv[1] === 'mobile-display' && process.execArgv.includes('-e')) {
  mobileDisplay(JSON.parse(process.argv[2])).then(()=>process.exit(0),()=>process.exit(1));
}
if (!process.argv[1] && process.execArgv.includes('-e')) {
  const pw = require(require.resolve('playwright',{paths:['/opt/workspace-tools']}));
  (async () => {
    const action = JSON.parse(require('node:fs').readFileSync(0,'utf8'));
    const browser = await pw.chromium.connectOverCDP('http://127.0.0.1:9222');
    try { console.log(JSON.stringify(await browserAction(browser.contexts()[0],action))); }
    finally { await browser.close(); }
  })().catch(() => {process.exitCode=1;});
}

