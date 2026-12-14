import { createServer } from 'node:http';
import { isIP } from 'node:net';
import { globSync, readFileSync } from 'node:fs';
import { pipeline } from 'node:stream';
import { WebSocketServer, createWebSocketStream } from 'ws';
import { digest, linkMarker, verifiedIdentity, workspaceFor } from './identity.mjs';
import { ProfileError, primaryProfile, chatProviders, modelProvider } from './profiles.mjs';
import { WorkspaceChats, ChatError, chatRoute } from './chats.mjs';
import { WorkspaceAgents, agentRoute } from './agents.mjs';
import { dictationProxy } from './dictation.mjs';
import { SavedLoginApprovals } from './saved-login.mjs';
import { workspaceUsage } from './usage.mjs';
import { WorkspaceError } from './broker-client.mjs';

const staticFiles = new Map([
  ['/', ['web/index.html', 'text/html']],
  ['/iphone.css', ['public/iphone.css', 'text/css']],
  ['/iphone-notices.txt', ['public/iphone-notices.txt', 'text/plain']],
  ['/katex.css', ['public/katex.css', 'text/css']],
  ['/reply-math.css', ['public/reply-math.css', 'text/css']],
  ['/chat.js', ['public/chat.js', 'text/javascript']],
  ['/dictation-worklet.js', ['web/dictation-worklet.js', 'text/javascript']],
  ['/chat-licenses.txt', ['public/chat-licenses.txt', 'text/plain']],
  ['/usage.js', ['web/usage.js', 'text/javascript']],
  ['/account.js', ['web/account.js', 'text/javascript']],
  ['/account.css', ['web/account.css', 'text/css']],
  ['/display.js', ['public/display.js', 'text/javascript']],
  ['/viewer-licenses.txt', ['public/viewer-licenses.txt', 'text/plain']],
]);
for (const file of globSync('math/KaTeX_*.woff2', { cwd: new URL('./public/', import.meta.url) })) {
  staticFiles.set('/' + file, ['public/' + file, 'font/woff2']);
}
const providers = new Set(['codex', 'claude', 'antigravity', 'chrome']);
const minute = 60_000;
const escapeHTML = value => String(value).replace(/[&<>"']/g,c => ({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;',"'":'&#39;'}[c]));
function cookies(raw = '') {
  const result = new Map();
  for (const part of raw.split(';')) {
    const at = part.indexOf('=');
    if (at > 0) result.set(part.slice(0, at).trim(), part.slice(at + 1));
  }
  return result;
}
async function body(req) {
  let data = '';
  for await (const chunk of req) {
    data += chunk;
    if (Buffer.byteLength(data) > 8192) throw Error('Request too large');
  }
  return Object.fromEntries(new URLSearchParams(data));
}

export function accountServer({ origin, accounts, google, broker, admit = () => true, dictation = dictationProxy() }) {
  const chats = new WorkspaceChats(accounts.db, (...args) => broker.chat(...args),
    (owner, action, signal) => broker.tool(owner, action, signal));
  const agents = new WorkspaceAgents(accounts.db, chats);
  chats.setHooks(agents.chatHooks());
  const readUsage = workspaceUsage(broker);
  const savedLogins = new SavedLoginApprovals(accounts.db);
  const base = new URL(origin),
    local = base.protocol === 'http:' && base.hostname === '127.0.0.1';
  if (base.origin !== origin || (!local && base.protocol !== 'https:'))
    throw Error('Invalid account origin');
  const prefix = local ? 'kg_local_' : '__Host-kg_';
  const cookie = (name, value, maxAge) =>
    prefix +
    name +
    '=' +
    value +
    '; Path=/; HttpOnly; SameSite=Lax; Max-Age=' +
    maxAge +
    (local ? '' : '; Secure');
  const sessionCookie = (s) => cookie('session', s, 7 * 24 * 60 * 60);
  function currentUser(token) {
    const actor = accounts.user(token);
    if (!actor) return;
    const primary = accounts.primaryFor(actor.subject);
    if (![actor,...(primary ? [primary] : [])].every(u => admit({ sub:u.subject, email:u.email, email_verified:true }))) {
      accounts.logout(token);
      return undefined;
    }
    return primary ? {...primary, alternate:actor.subject} : actor;
  }
  function signInTarget(owner,chat,request,id) {
    const item = chats.actions.list(owner,chat,request).find(row => row.id === id);
    const redirected = ['browser_read','browser_open','browser_navigate'].includes(item?.action.tool) && ['failed','sign_in_required'].includes(item.state);
    const chosen = ['browser_choose_account','browser_resume_sms','browser_resend_sms'].includes(item?.action.tool) && item.state === 'completed';
    if (!redirected && !chosen) return;
    const profile = chats.browserForTurn(owner,chat,request);
    const {tab,url} = item.action;
    if (!tab || !url) return;
    return {profile,workspace:chats.profiles.namespace(owner,profile),tab,url};
  }
  // Only the node loopback accepts connections. Cloudflare overwrites CF-Connecting-IP
  // at the public edge and the account service never records these addresses in its logs or DB.
  const loginWindows = new Map();
  function allowSignIn(req) {
    const now = Date.now();
    const supplied = req.headers['cf-connecting-ip'];
    const source =
      !local && typeof supplied === 'string' && isIP(supplied) ? supplied : req.socket.remoteAddress;
    for (const [key, window] of loginWindows) {
      if (window.until <= now) loginWindows.delete(key);
    }
    let window = loginWindows.get(source);
    if (!window) {
      if (loginWindows.size >= 2048) return false;
      window = { count: 0, until: now + 5 * minute };
      loginWindows.set(source, window);
    }
    return ++window.count <= 12;
  }
  const server = createServer(async (req, res) => {
    res.setHeader('Cache-Control', 'no-store');
    res.setHeader('Referrer-Policy', 'no-referrer');
    res.setHeader('X-Content-Type-Options', 'nosniff');
    res.setHeader('X-Frame-Options', 'DENY');
    res.setHeader('Permissions-Policy', 'camera=(), microphone=(self), geolocation=()');
    res.setHeader(
      'Content-Security-Policy',
      "default-src 'none'; frame-ancestors 'none'; base-uri 'none'; form-action 'self'; script-src 'self'; worker-src 'self'; font-src 'self'; style-src 'self' 'unsafe-inline'; img-src 'self' data:; connect-src 'self' " +
        origin.replace(/^http/, 'ws')
    );
    if (!local) res.setHeader('Strict-Transport-Security', 'max-age=31536000');
    const json = (status, value) => {
      res.writeHead(status, { 'Content-Type': 'application/json' });
      res.end(JSON.stringify(value));
    };
    const redirect = (to) => {
      res.writeHead(303, { Location: to });
      res.end();
    };
    const fail = (status, msg) => json(status, { error: msg });
    try {
      if (req.headers.host !== base.host) return fail(421, 'Unexpected host.');
      const url = new URL(req.url, origin),
        path = url.pathname,
        post = req.method === 'POST';
      const jar = cookies(req.headers.cookie),
        token = jar.get(prefix + 'session');
      if (path.startsWith('/api/devices/imessage/')) return await chats.messages.route(path,req,res,json);
      if (path.startsWith('/api/devices/macos-runner/')) return await chats.macosRunner.route(path,req,res,json);
      if (req.method === 'GET' && staticFiles.has(path)) {
        const [file, type] = staticFiles.get(path);
        // PhoneUI is a presentation capability. All clients use the same authenticated routes.
        const phone = path === '/' && /(?:^|\s)KolmogorPhoneUI\/1(?:\s|$)/.test(req.headers['user-agent'] || '');
        if (path === '/') res.setHeader('Vary', 'User-Agent');
        const bytes = readFileSync(new URL(phone ? 'public/iphone.html' : file, import.meta.url));
        res.writeHead(200, { 'Content-Type': type.startsWith('text/') ? type + '; charset=utf-8' : type });
        return res.end(bytes);
      }
      const marker = jar.get(prefix + 'connect');
      const linkRequested = Boolean(token && marker && marker === linkMarker(token));
      const page = (title, markup) => {
        // Same-origin HTML forms must retain their Origin in WebKit. Never
        // send the callback URL as a referrer to Google or another origin.
        res.setHeader('Referrer-Policy','same-origin');
        res.writeHead(200, {'Content-Type':'text/html; charset=utf-8'});
        res.end('<!doctype html><html lang="en"><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1"><title>'+title+'</title><main><h1>'+title+'</h1>'+markup+'<p><a href="/">Back to workspace</a></p></main></html>');
      };
      const verifySignIn = (step, title, message) => {
        const tx = accounts.begin('',step+':'+digest(token));
        res.setHeader('Set-Cookie',cookie('login',tx.browser,600));
        return page(title,'<p>'+message+'</p><a href="'+escapeHTML(google.url(tx))+'">Verify with Google</a>');
      };
      const linked = (owner, identity) => {
        const profile = chats.profiles.connectGoogle(workspaceFor(owner.subject),identity);
        res.setHeader('Set-Cookie',[cookie('connect','',0),cookie('login','',0)]);
        return redirect('/?connected=' + profile);
      };
      if (req.method === 'GET' && path === '/auth/google') {
        const challenge = url.searchParams.get('challenge') || '';
        if (challenge && !/^[A-Za-z0-9_-]{43}$/.test(challenge))
          return fail(400, 'Invalid sign-in request.');
        if (!allowSignIn(req)) {
          res.setHeader('Retry-After', '300');
          return fail(429, 'Too many sign-in attempts. Try again in a few minutes.');
        }
        const linking = url.searchParams.get('connect') === '1';
        if (linking && (challenge || !currentUser(token) || !linkRequested))
          return fail(403,'Open Settings → Add a provider account, choose Gemini, and continue with Google again.');
        const tx = accounts.begin(challenge,linking ? digest(token) : null);
        res.setHeader('Set-Cookie', cookie('login', tx.browser, 600));
        return redirect(google.url(tx));
      }
      if (req.method === 'GET' && path === '/oauth/callback') {
        const tx = accounts.claim(url.searchParams.get('state'), jar.get(prefix + 'login'));
        if (tx?.linkSession && !url.searchParams.get('code') && currentUser(token) && linkRequested && tx.linkSession === digest(token)) {
          res.setHeader('Set-Cookie',[cookie('connect','',0),cookie('login','',0)]);
          return redirect('/?settings=accounts');
        }
        if (!tx || !url.searchParams.get('code'))
          return fail(401, 'Sign-in expired or was canceled. Start again in Kolmogor.');
        const claims = await google.verify(url.searchParams.get('code'), tx);
        if (/^(primary|alternate):/.test(tx.linkSession ?? '')) {
          const owner = currentUser(token), [step,session] = tx.linkSession.split(':');
          if (!owner || owner.alternate || session !== digest(token)) return fail(403,'Use the original primary account session.');
          const identity = verifiedIdentity(claims,tx);
          if (!admit(claims)) return fail(403,'This Google account is outside the workspace pilot.');
          if (step === 'primary') {
            if (identity.subject !== owner.subject) return fail(409,'Verify your current primary Google account first.');
            return verifySignIn('alternate','Verify the other Google account','Choose the alternate sign-in. No accounts are linked until you confirm.');
          }
          if (identity.subject === owner.subject || accounts.primaryFor(identity.subject) || accounts.alternates(identity.subject).length)
            return fail(409,'Choose a different Google account that is not already linked.');
          const proof = accounts.reviewSignIn(token,identity);
          res.setHeader('Set-Cookie',cookie('login','',0));
          return page('Review workspace access','<p>Primary workspace: <strong>'+escapeHTML(owner.email)+'</strong></p><p>Alternate sign-in: <strong>'+escapeHTML(identity.email)+'</strong></p><p>Either Google sign-in will open the primary workspace, including its chats and connections. Existing alternate sessions will be signed out. Its original workspace stays separate; unlink to access it again. No chats or connections will be moved.</p><form method="post" action="/sign-ins/confirm"><input type="hidden" name="proof" value="'+proof+'"><button>Link these sign-ins</button></form>');
        }
        if (tx.linkSession) {
          const owner = currentUser(token);
          if (!owner || !linkRequested || tx.linkSession !== digest(token)) return fail(403,'Your original workspace session is required.');
          return linked(owner,verifiedIdentity(claims,tx));
        }
        // The native app proves its verifier in its private web view. Only there can
        // we distinguish adding a provider identity from signing into a workspace.
        if (!tx.appChallenge && !admit(claims)) return fail(403, 'This Google account is outside the workspace pilot.');
        const signed = accounts.identify(claims, tx);
        if (signed.ticket) {
          res.setHeader('Set-Cookie', cookie('login', '', 0));
          return redirect('kolmogor-account://complete?ticket=' + signed.ticket);
        }
        res.setHeader('Set-Cookie', [cookie('login', '', 0), sessionCookie(signed.session)]);
        return redirect('/');
      }
      if (post && path === '/auth/redeem') {
        // Native POST navigation has no web Origin. A website must also possess the app's verifier.
        if (req.headers.origin && req.headers.origin !== origin) return fail(403, 'Unexpected origin.');
        const form = await body(req);
        const identity = accounts.takeProof(form.ticket,form.verifier);
        if (!identity) return fail(401, 'This sign-in has expired. Please start again.');
        const owner = currentUser(token);
        if (marker) {
          res.setHeader('Set-Cookie',cookie('connect','',0));
          if (!owner || !linkRequested || req.headers.origin !== origin)
            return fail(403, 'Your original workspace session is required.');
          return linked(owner,identity);
        }
        if (owner && owner.subject !== (accounts.primaryFor(identity.subject)?.subject ?? identity.subject))
          return fail(409,'To add a Gemini account, open Settings → Add a provider account and choose Gemini.');
        if (!admit({sub:identity.subject,email:identity.email,email_verified:true}))
          return fail(403,'This Google account is outside the workspace pilot.');
        res.setHeader('Set-Cookie', sessionCookie(accounts.startSession(identity)));
        return redirect('/');
      }
      const mutating = req.method !== 'GET' && req.method !== 'HEAD';
      if (mutating && req.headers.origin !== origin) return fail(403, 'Unexpected origin.');
      const user = currentUser(token);
      if (req.method === 'GET' && path === '/api/me') return json(200, { email: user?.email ?? null });
      if (!user) return fail(401, 'Sign in to Kolmogor first.');
      if (req.method === 'GET' && path === '/sign-ins') {
        const rows = accounts.alternates(user.subject).filter(row => !user.alternate || user.alternate===row.subject);
        return page('Workspace sign-ins','<p>Primary: '+escapeHTML(user.email)+'</p>'+rows.map(row =>
          '<form method="post" action="/sign-ins/remove"><input type="hidden" name="alternate" value="'+escapeHTML(row.subject)+'"><button>Unlink '+escapeHTML(row.email)+'</button></form>').join('')+
          (user.alternate ? '<p>Sign in with your primary account to manage other sign-ins.</p>' : '<form method="post" action="/sign-ins/start"><button>Link another sign-in</button></form>'));
      }
      if (post && path === '/sign-ins/start') {
        if (user.alternate || !allowSignIn(req)) return fail(403,'Use your primary sign-in and try again later.');
        return verifySignIn('primary','Verify your primary account','Choose '+escapeHTML(user.email)+' before adding an alternate sign-in.');
      }
      if (post && path === '/sign-ins/confirm') {
        if (user.alternate || !accounts.confirmSignIn(token,(await body(req)).proof)) return fail(409,'Link expired or already in use. Start again.');
        return redirect('/sign-ins');
      }
      if (post && path === '/sign-ins/remove') {
        const alternate = (await body(req)).alternate;
        const active = currentUser(token);
        if (!active || active.subject !== user.subject || !alternate || (active.alternate && active.alternate !== alternate) || !accounts.unlinkSignIn(active.subject,alternate)) return fail(409,'No matching linked sign-in.');
        return redirect(user.alternate ? '/' : '/sign-ins');
      }
      const workspace = workspaceFor(user.subject);
      const profiles = chats.profiles;
      const connectionWorkspace = () => profiles.namespace(workspace,url.searchParams.get('profile') ?? primaryProfile);
      if (path === '/api/profiles') {
        if (req.method === 'GET') return json(200,{...profiles.list(workspace,url.searchParams.get('provider') ?? undefined),connectMarker:linkMarker(token)});
        if (post) {
          const form = await body(req);
          return json(201, form.provider === undefined ? profiles.add(workspace,form.label) : profiles.addProvider(workspace,form.provider,form.email));
        }
      }
      if (post && path === '/api/profiles/select') {
        const form = await body(req);
        return json(200,profiles.select(workspace,form.profile,form.provider));
      }
      if (path === '/api/settings/access') {
        if (post && !chats.actions.setMode(workspace,(await body(req)).mode)) return fail(400,'Choose an access mode.');
        if (!post && req.method !== 'GET') return fail(405,'Unsupported method.');
        return json(200,{mode:chats.actions.mode(workspace)});
      }
      if (post && path.endsWith('/sign-in/display/size')) {
        const view = views.get(user.subject)?.phone;
        if (!view || view.path+'/size' !== path || view.token !== token) return fail(409,'Viewer closed.');
        const form = await body(req), width = Number(form.width), height = Number(form.height);
        if (view.id!==form.view || !Number.isInteger(width) || width<240 || width>800 ||
            !Number.isInteger(height) || height<140 || height>900) return fail(400,'Invalid viewport.');
        if (view.busy || Date.now()-view.last<200) return fail(429,'Resize pending.');
        view.busy = true;
        view.last = Date.now();
        try {
          const outcome = await broker.call(view.workspace,'browser-view-size',undefined,undefined,{view:view.id,width,height});
          return json(outcome.ready ? 200 : 409,{ready:outcome.ready});
        } finally { view.busy=false; }
      }
      const saved = /^\/api\/chats\/([a-f0-9-]{36})\/turns\/([a-f0-9-]{36})\/actions\/([a-f0-9-]{36})\/sign-in\/saved-login\/(prepare|confirm)$/.exec(path);
      if (post && saved) {
        const [,chat,request,id,operation]=saved, binding=signInTarget(workspace,chat,request,id);
        if (!binding || !savedLogins.enrolled(workspace)) return fail(404,'No paired sign-in phone for this action.');
        const {tab,url}=binding, route=path.slice(0,path.lastIndexOf('/'));
        const common={owner:workspace,session:digest(token),route,binding};
        if (operation==='prepare') {
          const challenge=await savedLogins.issue({...common,inspect:async ticket=>{
            const r=await broker.call(binding.workspace,'saved-login-prepare',undefined,undefined,{tab,url,ticket});
            return r.ready ? r.status : undefined;
          }});
          return challenge ? json(200,challenge) : fail(409,'Choose your saved login in the original Chrome tab first.');
        }
        const form=await body(req);
        const approved=savedLogins.take({...common,ticket:form.ticket,signature:form.signature});
        if (!approved) return fail(409,'Approval expired or did not match this tab. Check the original tab.');
        const r=await broker.call(binding.workspace,'saved-login-submit',undefined,undefined,{tab,url,...approved});
        return r.ready ? json(200,{submitted:true}) : fail(409,'The form changed. Check the original tab before trying again.');
      }
      const signIn = /^\/api\/chats\/([a-f0-9-]{36})\/turns\/([a-f0-9-]{36})\/actions\/([a-f0-9-]{36})\/sign-in(\/status)?$/.exec(path);
      if (post && signIn) {
        const [,chat,request,id,statusOnly] = signIn;
        const binding = signInTarget(workspace,chat,request,id);
        if (!binding) return fail(404,'Sign-in action not found.');
        const {profile,workspace:target,tab,url} = binding;
        const result = await broker.call(target,statusOnly ? 'browser-sign-in-status' : 'browser-sign-in',undefined,undefined,{tab,url});
        if (!result.ready) return fail(409,'That sign-in tab is no longer available. Ask the agent to check the website.');
        if (statusOnly && result.status?.host==='login.microsoftonline.com' && savedLogins.enrolled(workspace) &&
            /(?:^|\s)KolmogorSavedLogin\/1(?:\s|$)/.test(req.headers['user-agent']||'')) {
          const saved=await broker.call(target,'saved-login-status',undefined,undefined,{tab,url});
          if (saved.ready) return json(200,{...result.status,step:saved.status.ready?'outlook-saved-login':'outlook-choose-login'});
        }
        return json(200,statusOnly ? result.status : {profile,password:result.password,inset:result.inset});
      }
      const decision = /^\/api\/chats\/([a-f0-9-]{36})\/turns\/([a-f0-9-]{36})\/actions\/([a-f0-9-]{36})$/.exec(path);
      if (post && decision) {
        const choice = (await body(req)).decision;
        if (!['allow','deny'].includes(choice)) return fail(400,'Choose Allow or Deny.');
        return chats.actions.decide(workspace,...decision.slice(1),choice === 'allow')
          ? json(200,{received:true}) : fail(409,'This action is no longer awaiting your approval.');
      }
      if (req.method === 'GET' && path === '/api/chats/usage') {
        const model = url.searchParams.get('model');
        if (!model || !/^[a-zA-Z0-9][a-zA-Z0-9._:/-]{0,119}$/.test(model)) return fail(400,'Choose a model.');
        const provider = modelProvider(model), chat = url.searchParams.get('chat');
        const requestedProfile = url.searchParams.get('profile');
        let profile;
        if (chat !== null) {
          profile = chats.profileForChat(workspace, chat, provider);
        } else if (requestedProfile !== null) {
          if (!profiles.list(workspace, provider).profiles.some(p => p.id === requestedProfile))
            return fail(404,'Account unavailable for this provider.');
          profile = requestedProfile;
        } else {
          profile = profiles.list(workspace, provider).selected;
        }
        const target = profiles.forProvider(workspace,profile,provider);
        const expected = profiles.binding(workspace,profile)?.email;
        return json(200,{windows:await readUsage(target,provider,model,expected)});
      }
      if (req.method === 'GET' && path === '/api/chats/models') {
        const provider = url.searchParams.get('provider') ?? undefined;
        const chatId = url.searchParams.has('chat') ? url.searchParams.get('chat') : undefined;
        const explicitProfile = url.searchParams.get('profile') ?? undefined;
        const initialList = profiles.list(workspace,provider);
        const profile = chatId !== undefined ? chats.profileForChat(workspace,chatId)
          : explicitProfile ?? initialList.selected;
        profiles.namespace(workspace,profile);
        const binding = profiles.binding(workspace,profile);
        if (provider && explicitProfile !== undefined && chatId === undefined)
          profiles.forProvider(workspace,profile,provider);
        const sources = provider ? [provider] : chatProviders;
        async function readCatalog(source, sourceProfile) {
          const target = profiles.namespace(workspace, sourceProfile);
          const catalog = await broker.call(target, 'chat-models', source).catch(() => ({}));
          const account = typeof catalog?.account === 'string' ? catalog.account.trim() : undefined;
          const expected = profiles.binding(workspace, sourceProfile)?.email;
          if (expected && catalog?.models?.length && account?.toLowerCase() !== expected)
            return { status: 'identity_mismatch', profile: sourceProfile, models: [] };
          const models = (catalog?.models || []).map(row => ({ ...row, provider: source }));
          if (account && sourceProfile === primaryProfile) profiles.observePrimary(workspace, source, account);
          return { profile: sourceProfile, account, plan: catalog?.plan,
            status: catalog?.status || (models.length ? 'connected' : 'unavailable'), models };
        }
        const byProvider = await Promise.all(sources.map(source => {
          const selected = chatId !== undefined ? chats.profileForChat(workspace, chatId, source)
            : explicitProfile !== undefined ? profiles.profileForProvider(workspace, profile, source)
            : profiles.list(workspace, source).selected;
          return readCatalog(source, selected);
        }));
        const models = [], providers = {};
        for (const [i, source] of sources.entries()) {
          const { models: rows, ...summary } = byProvider[i];
          models.push(...rows);
          providers[source] = summary;
        }
        let codexAccounts;
        const codexChoices = profiles.list(workspace, 'codex').profiles;
        if (chatId !== undefined && sources.includes('codex') && url.searchParams.get('accounts') === '1' && codexChoices.length > 1) {
          const current = byProvider[sources.indexOf('codex')];
          codexAccounts = await Promise.all(codexChoices.map(async choice => {
            const entry = current.profile === choice.id ? current : await readCatalog('codex', choice.id);
            const target = profiles.namespace(workspace, choice.id);
            const models = await Promise.all(entry.models.map(async row => {
              const windows = await readUsage(target, 'codex', row.id, entry.account);
              return { ...row, remaining: windows.length ? Math.min(...windows.map(w => w.remaining)) : null };
            }));
            return { profile: choice.id, account: entry.account || choice.email || choice.label, plan: entry.plan, models };
          }));
        }
        const choices = profiles.list(workspace,provider).profiles;
        const profilesByProvider = Object.fromEntries(sources.map(source => [source, profiles.list(workspace, source)]));
        return json(200,{
          models,
          providers,
          profile,
          profileLabel:binding?.email ?? choices.find(p=>p.id===profile)?.label,
          profiles:choices,
          profilesByProvider,
          ...(codexAccounts && { codexAccounts }),
        });
      }
      if (path === '/api/agents' || path.startsWith('/api/agents/'))
        return await agentRoute({ agents, workspace, req, res, url, json, primaryGoogleEmail:user.email, authorized: () => Boolean(currentUser(token)), token });
      if (path === '/api/chats' || path.startsWith('/api/chats/'))
        return await chatRoute({ chats, workspace, req, res, url, json, primaryGoogleEmail:user.email, authorized: () => Boolean(currentUser(token)) });
      if (path === '/api/dictation/status' || path === '/api/dictation/transcribe')
        return await dictation.route({ workspace, path, req, res, json });
      if (post && path === '/auth/logout') {
        accounts.logout(token);
        agents.hub.disconnectSession(token);
        res.setHeader('Set-Cookie',[cookie('session','',0),cookie('connect','',0)]);
        return json(200, { signedOut: true });
      }
      if (post && path === '/api/workspace') return json(200, await broker.call(connectionWorkspace(), 'ensure'));
      if (req.method === 'GET' && path === '/api/connections') {
        const ns = connectionWorkspace();
        const state = await broker.call(ns,'status');
        const binding = profiles.binding(workspace,url.searchParams.get('profile') ?? primaryProfile);
        if (binding && state.providers) {
          let status = state.providers[binding.provider];
          if (status === 'connected') {
            const identity = await broker.call(ns,'identity',binding.provider);
            if (identity.account?.trim().toLowerCase() !== binding.email) status = 'identity_mismatch';
          }
          return json(200,{ready:state.ready,providers:{[binding.provider]:status}});
        }
        return json(200,state);
      }
      const route = /^\/api\/connections\/(codex|claude|antigravity|chrome)\/(start|code|switch|authorize)$/.exec(path);
      if (post && route && providers.has(route[1])) {
        if (route[2] === 'switch' && !['codex','claude'].includes(route[1])) return fail(404,'Unknown action.');
        const form = await body(req);
        const profile = url.searchParams.get('profile') ?? primaryProfile;
        profiles.forProvider(workspace,profile,route[1] === 'antigravity' ? 'gemini' : route[1]);
        if (profile === primaryProfile && (route[2] === 'switch' || route[2] === 'start') && ['codex','claude'].includes(route[1]))
          profiles.clearPrimary(workspace, route[1]);
        return json(
          200,
          await broker.call(connectionWorkspace(), route[2], route[1], route[2] === 'code' ? form.code : undefined)
        );
      }
      return fail(404, 'Unknown action.');
    } catch (err) {
      // Provider responses and request URLs can contain credentials.
      if ((err instanceof WorkspaceError || err instanceof ChatError || err instanceof ProfileError) && !res.headersSent) return fail(err.status, err.message);
      console.error('Account request failed', err.name);
      if (!res.headersSent)
        fail(503, 'This request could not be completed. Check the current connection status.');
      else res.destroy();
    }
  });
  server.requestTimeout = 30_000;
  server.headersTimeout = 10_000;
  const wss = new WebSocketServer({ noServer: true, maxPayload: 1024 * 1024, perMessageDeflate: false });
  const views = new Map();
  server.on('upgrade', (req, socket, head) => {
    const token = cookies(req.headers.cookie).get(prefix + 'session'),
      user = currentUser(token);
    let upgradeUrl;
    try { upgradeUrl = new URL(req.url, origin); } catch { socket.end('HTTP/1.1 400 Bad Request\r\nConnection: close\r\n\r\n'); return; }
    if (upgradeUrl.pathname === '/api/agents/sync') {
      if (req.headers.host !== base.host || req.headers.origin !== origin || !user) {
        socket.end('HTTP/1.1 403 Forbidden\r\nConnection: close\r\n\r\n');
        return;
      }
      agents.hub.handleUpgrade({
        wss,
        owner: workspaceFor(user.subject),
        req,
        socket,
        head,
        url: upgradeUrl,
        isAuthorized: () => Boolean(currentUser(token)),
        token,
      });
      return;
    }
    if (req.url === '/api/dictation/stream') {
      if (req.headers.host !== base.host || req.headers.origin !== origin || !user) {
        socket.end('HTTP/1.1 403 Forbidden\r\nConnection: close\r\n\r\n');
        return;
      }
      dictation.handleUpgrade({
        wss,
        workspace: workspaceFor(user.subject),
        req,
        socket,
        head,
        isAuthorized: () => Boolean(currentUser(token)),
      });
      return;
    }
    const route = /^\/api\/display(?:\?profile=(primary|[a-f0-9-]{36}))?$/.exec(req.url);
    const mobile = /^\/api\/chats\/([a-f0-9-]{36})\/turns\/([a-f0-9-]{36})\/actions\/([a-f0-9-]{36})\/sign-in\/display\?(?:width=([0-9]{3})&height=([0-9]{3}))(?:&view=([a-f0-9-]{36}))?$/.exec(req.url);
    if (
      req.headers.host !== base.host ||
      req.headers.origin !== origin ||
      (!route && !mobile) ||
      !user ||
      views.has(user.subject)
    ) {
      socket.end('HTTP/1.1 403 Forbidden\r\nConnection: close\r\n\r\n');
      return;
    }
    let target, layout;
    try {
      const owner = workspaceFor(user.subject);
      if (mobile) {
        const [,chat,request,id,w,h,view] = mobile;
        const binding = signInTarget(owner,chat,request,id);
        const width = Number(w), height = Number(h);
        if (binding?.url !== 'https://github.com/login' || width < 240 || width > 800 || height < 140 || height > 900)
          throw Error('Unavailable display');
        target = binding.workspace;
        layout = {tab:binding.tab,url:binding.url,width,height,...(view && {view})};
      } else target = chats.profiles.namespace(owner,route[1] ?? primaryProfile);
    }
    catch { socket.end('HTTP/1.1 403 Forbidden\r\nConnection: close\r\n\r\n'); return; }
    wss.handleUpgrade(req, socket, head, async (ws) => {
      if (layout?.view) ws.phone = {id:layout.view,path:req.url.split('?')[0],token,workspace:target,last:0};
      views.set(user.subject, ws);
      let upstream;
      const check = setInterval(() => {
        if (!currentUser(token)) ws.terminate();
      }, 1000);
      const timeout = setTimeout(() => ws.terminate(), 15 * minute);
      ws.on('error', () => ws.terminate());
      ws.on('close', () => {
        clearInterval(check);
        clearTimeout(timeout);
        views.delete(user.subject);
        upstream?.destroy();
      });
      try {
        upstream = await broker.display(target,layout);
        if (ws.readyState !== 1) {
          upstream.destroy();
          return;
        }
        const stream = createWebSocketStream(ws);
        pipeline(stream, upstream, () => ws.terminate());
        upstream.pipe(stream);
      } catch {
        ws.terminate();
      }
    });
  });
  return server;
}
