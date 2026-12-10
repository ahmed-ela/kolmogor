import { openChats } from './chat.js';

const $ = (selector) => document.querySelector(selector);
if (document.documentElement.dataset.ui === 'iphone') {
  const appearance = matchMedia('(prefers-color-scheme: dark)');
  const updateAppearance = () => document.documentElement.classList.toggle('dark', appearance.matches);
  updateAppearance();
  appearance.addEventListener('change', updateAppearance);
}
const names = { codex: 'Codex CLI', claude: 'Claude Code', antigravity: 'Antigravity CLI', chrome: 'Chrome' };
let renderedProviders;
let profile = 'primary', epoch = 0, connectionProvider;
const loginProvider = p => p === 'gemini' ? 'antigravity' : p;
const scoped = (path) => path + '?profile=' + encodeURIComponent(profile);
function resetConnections(id) {
  epoch++;
  profile = id;
  loading = false;
  renderedProviders = undefined;
  queue = null;
  clearStep();
  $('#providers').replaceChildren();
  $('#status').textContent = '';
  $('#provider-health').textContent = 'Checking connections…';
}
let active,
  display,
  timer,
  queue,
  pending,
  loading = false;
async function api(path, method = 'GET', form) {
  const r = await fetch(path, { method, body: form ? new URLSearchParams(form) : undefined });
  const data = await r.json();
  if (!r.ok) throw Error(data.error || 'Request failed.');
  return data;
}
function report(err) {
  $('#status').textContent = err.message;
}
async function busy(button, action) {
  button.disabled = true;
  try {
    await action();
  } catch (err) {
    report(err);
  } finally {
    button.disabled = false;
  }
}
function closeDisplay() {
  const current = display;
  display = null;
  current?.();
  $('#viewer').hidden = true;
}
const pairing = $('#pairing-code');
const deviceCode = $('#device-code');
const copyStatus = $('#copy-status');
function setPairingCode(code) {
  if (!pairing) return;
  deviceCode.textContent = code;
  copyStatus.textContent = '';
  pairing.hidden = !code;
  $('#device-help').hidden = true;
  $('#device-help').open = false;
}
$('#copy-code')?.addEventListener('click', async () => {
  const code = deviceCode.textContent;
  if (pairing.hidden || !code) return;
  try {
    await navigator.clipboard.writeText(code);
    if (deviceCode.textContent !== code) return;
    copyStatus.textContent = 'Copied';
    // After a standalone copy, opening OpenAI should leave the clipboard alone.
    const link = $('#authorize');
    if (link.hash === '#kolmogor-copy-code') {
      link.hash = '';
      delete link.dataset.deviceCode;
      link.textContent = 'Open OpenAI';
    }
  } catch {
    if (deviceCode.textContent === code) copyStatus.textContent = 'Select the code and choose Copy.';
  }
});
function clearStep() {
  setPairingCode('');
  closeDisplay();
  active = null;
  pending = false;
  $('#instructions').hidden = true;
  $('#instructions input').value = '';
  const link = $('#authorize');
  link.removeAttribute('href');
  delete link.dataset.deviceCode;
  link.textContent = 'Open sign-in page';
  $('#profile-authorize').hidden = true;
}
async function showDisplay(password, current, provider) {
  const { view } = await import('/display.js');
  if (epoch !== current || active !== provider || $('#connections').hidden) return;
  closeDisplay();
  $('#viewer').hidden = false;
  const disconnect = view($('#screen'), password, () => {
    if (display === disconnect) closeDisplay();
  }, profile);
  display = disconnect;
}
async function start(provider, action = 'start') {
  const current = epoch;
  if (active !== provider) clearStep();
  active = provider;
  setPairingCode('');
  $('#instructions').hidden = false;
  $('#instructions h2').textContent = names[provider];
  $('#instructions p').textContent = 'Opening this connection…';
  $('#skip').hidden = !queue;
  $('#instructions form').hidden = true;
  $('#authorize').hidden = true;
  $('#profile-authorize').hidden = true;
  const data = await api(scoped('/api/connections/' + provider + '/' + action), 'POST');
  if (current !== epoch || active !== provider) return;
  if (data.connected) {
    clearStep();
    return;
  }
  if (provider === 'chrome') {
    $('#instructions p').textContent =
      'Sign in to Google in your workspace browser. Your session stays on this workspace.';
    await showDisplay(data.password, current, provider);
    return;
  }
  const hasCode = provider === 'codex' && data.url && /^[A-Z0-9]{4,6}-[A-Z0-9]{4,6}$/.test(data.userCode);
  if (hasCode) setPairingCode(data.userCode);
  $('#instructions p').textContent = hasCode && pairing ? 'Paste this code on the Codex device page.' : data.message;
  if (pairing) $('#device-help').hidden = !(provider === 'codex' && data.url);
  const link = $('#authorize');
  link.hidden = !data.url;
  delete link.dataset.deviceCode;
  link.textContent = 'Open sign-in page';
  if (data.url) {
    if (hasCode) link.textContent = 'Open OpenAI';
    const target = new URL(data.url);
    if (hasCode && navigator.userAgent.includes('KolmogorProviderSheet/1') && !target.hash && !target.search) {
      link.dataset.deviceCode = data.userCode;
      target.hash = 'kolmogor-copy-code';
      link.textContent = 'Copy code and open OpenAI';
    }
    link.href = target.href;
  }
  $('#profile-authorize').hidden = !data.url;
  $('#instructions form').hidden = !(data.acceptsCode && data.url);
  pending = !data.url;
}
async function next(states) {
  clearStep();
  let provider;
  while (queue?.length && !provider) {
    const candidate = queue.shift();
    if (states[candidate] !== 'connected') provider = candidate;
  }
  if (provider) {
    await start(provider, states[provider] === 'identity_mismatch' ? 'switch' : 'start');
    return;
  }
  queue = null;
  $('#status').textContent = Object.keys(names).every((p) => states[p] === 'connected')
    ? 'All accounts are connected.'
    : 'Connection setup finished. You can connect the remaining accounts individually.';
}
function renderProviders(providers) {
  const signature = JSON.stringify(Object.keys(names).map((key) => providers[key]));
  if (signature === renderedProviders) return;
  const rows = [];
  for (const [provider, name] of Object.entries(names)) {
    if (connectionProvider && provider !== loginProvider(connectionProvider)) continue;
    const row = document.createElement('li'),
      label = document.createElement('span'),
      sub = document.createElement('small'),
      button = document.createElement('button');
    button.className = 'btn';
    button.dataset.variant = 'outline';
    const status = providers[provider];
    label.textContent = name;
    sub.textContent = health[status] ?? 'Status unavailable';
    button.textContent =
      provider === 'chrome'
        ? 'Open browser'
        : status === 'connected'
          ? 'Check connection'
          : status === 'pending'
            ? 'Continue'
            : status === 'identity_mismatch' ? 'Reconnect' : 'Connect';
    button.onclick = () =>
      busy(button, async () => {
        queue = null;
        if (provider !== 'chrome' && status === 'connected') await refresh();
        else await start(provider,status === 'identity_mismatch' ? 'switch' : 'start');
      });
    label.append(sub);
    row.append(label, button);
    rows.push(row);
  }
  $('#providers').replaceChildren(...rows);
  renderedProviders = signature;
}
async function refresh() {
  if (loading) return;
  loading = true;
  const current = epoch;
  try {
    const allocation = await api(scoped('/api/workspace'), 'POST');
    if (epoch !== current) return;
    const state = allocation.ready ? await api(scoped('/api/connections')) : allocation;
    if (epoch !== current) return;
    if (!state.ready) {
      $('#provider-health').textContent = 'Preparing your private workspace…';
      return;
    }
    $('#provider-health').textContent = '';
    renderProviders(state.providers);
    if (active === 'codex' && !pending && state.providers.codex === 'disconnected' && !$('#authorize').hidden) {
      queue = null;
      clearStep();
      $('#status').textContent = 'OpenAI sign-in ended. Select Connect for a new device code.';
    } else if (active && state.providers[active] === 'identity_mismatch') {
      queue = null;
      clearStep();
      $('#status').textContent = 'The provider reported a different email. Reconnect and choose the account you entered.';
    } else if (queue && (!active || state.providers[active] === 'connected')) await next(state.providers);
    else if (active && state.providers[active] === 'connected' && active !== 'chrome') clearStep();
    else if (active && pending) await start(active);
  } catch (err) {
    if (epoch === current) throw err;
  } finally {
    if (epoch === current) loading = false;
  }
}
function checkConnections() {
  if (!document.hidden && !$('#connections').hidden)
    refresh().catch((err) => { $('#provider-health').textContent = err.message; });
}
const access = $('#workspace-access');
async function loadAccess() {
  access.disabled = true;
  try {
    access.value = (await api('/api/settings/access')).mode;
    access.disabled = false;
  } catch (err) { $('#access-status').textContent = err.message; }
}
access.onchange = async () => {
  access.disabled = true;
  try {
    const saved = await api('/api/settings/access','POST',{mode:access.value});
    access.value = saved.mode;
    $('#access-status').textContent = 'Saved.';
  } catch (err) { $('#access-status').textContent = err.message; }
  await loadAccess();
};
const settingsProvider = $('#settings-provider');
const providerNames = {codex:'OpenAI', gemini:'Gemini', claude:'Claude'};
const health = {connected:'Connected', disconnected:'Not connected', identity_mismatch:'Different account signed in',
  pending:'Sign-in in progress', ready:'Private browser ready'};
let profilesRequest = 0, connectMarker;
function manage(provider,id,label) {
  connectionProvider = provider;
  resetConnections(id);
  $('#connections-title').textContent = providerNames[provider] ?? (provider === 'chrome' ? 'Workspace Chrome' : 'Primary connections');
  $('#detail-account').textContent = label;
  $('#connect').hidden = Boolean(provider);
  showSection('connections');
  $('#connections').scrollTop = 0;
}
function accountAction(title, description, action) {
  const button = document.createElement('button');
  button.type = 'button';
  button.className = 'btn';
  button.dataset.variant = 'outline';
  button.textContent = title;
  button.setAttribute('aria-label', title + ': ' + description);
  button.onclick = () => action(button);
  return button;
}
async function loadProfiles() {
  const request = ++profilesRequest;
  connectMarker = undefined;
  const list = $('#account-list'), browsers = $('#browser-list');
  list.textContent = browsers.textContent = 'Loading accounts…';
  const groups = await Promise.allSettled(Object.keys(providerNames).map(provider => api('/api/profiles?provider=' + provider)));
  if (request !== profilesRequest) return;
  list.replaceChildren();
  browsers.replaceChildren();
  // Each profile owns a separate workspace. Read status once per profile,
  // shared across its rows; never allocate a workspace just to show Settings.
  const byProfile = new Map();
  function row(group, provider, account, isDefault) {
    const name = account.email || (account.id === 'primary' ? 'Primary profile' : account.label);
    const context = (providerNames[provider] ?? 'Chrome') + ' · ' + name;
    const el = document.createElement('div'), info = document.createElement('div');
    el.className = 'profile-row';
    const title = document.createElement('strong'), status = document.createElement('small');
    title.textContent = name;
    info.append(title);
    if (account.id === 'primary' && account.email) {
      const source = document.createElement('small');
      source.textContent = 'Last known email · Primary profile';
      info.append(source);
    }
    if (isDefault) {
      const badge = document.createElement('span');
      badge.className = 'profile-default';
      badge.textContent = 'Default for new chats';
      info.append(badge);
    }
    status.textContent = 'Checking status…';
    info.append(status);
    const targets = byProfile.get(account.id) ?? [];
    targets.push({key:loginProvider(provider),status});
    byProfile.set(account.id,targets);
    const actions = document.createElement('div');
    actions.className = 'profile-actions';
    actions.append(accountAction('Manage',context,() => manage(provider,account.id,name)));
    if (provider !== 'chrome' && !isDefault) actions.append(accountAction('Make default',context,async () => {
      const controls = list.querySelectorAll('button');
      controls.forEach(control => { control.disabled = true; });
      try {
        await api('/api/profiles/select','POST',{profile:account.id,provider});
        if (request === profilesRequest) $('#profile-status').textContent = context + ' is now the default for new chats.';
      } catch (err) { if (request === profilesRequest) profileError(err); }
      if (request === profilesRequest) await loadProfiles();
    }));
    el.append(info,actions);
    group.append(el);
  }
  Object.entries(providerNames).forEach(([provider,name],index) => {
    const group = document.createElement('section'), heading = document.createElement('h3');
    heading.textContent = name;
    group.append(heading);
    list.append(group);
    const result = groups[index];
    if (result.status !== 'fulfilled') {
      const message = document.createElement('p');
      message.textContent = 'Could not load ' + name + ' accounts.';
      group.append(message);
      if (provider === 'gemini') browsers.textContent = 'Could not load browser profiles.';
      return;
    }
    const data = result.value;
    connectMarker = data.connectMarker;
    for (const account of data.profiles) {
      row(group,provider,account,account.id === data.selected);
      if (provider === 'gemini') row(browsers,'chrome',{...account,email:undefined},false);
    }
  });
  const pendingProfiles = [...byProfile.entries()];
  async function checkNext() {
    while (request === profilesRequest && pendingProfiles.length) {
      const [id,targets] = pendingProfiles.shift();
      let state;
      try { state = await api('/api/connections?profile=' + encodeURIComponent(id)); } catch { /* Unknown is not disconnected. */ }
      if (request !== profilesRequest) return;
      for (const {key,status} of targets)
        status.textContent = (state?.ready && health[state.providers?.[key]]) || 'Status unavailable';
    }
  }
  await Promise.all(Array.from({length:Math.min(3,pendingProfiles.length)},checkNext));
}
function profileError(err) {
  $('#profile-status').textContent = err.message;
}
settingsProvider.onchange = () => {
  const google = settingsProvider.value === 'gemini';
  $('#provider-account-form').hidden = google;
  $('#connect-google').hidden = !google;
  $('#provider-email').value = '';
};
$('#primary-setup').onclick = () => manage(undefined,'primary','Primary profile');
$('#provider-account-form').onsubmit = async event => {
  event.preventDefault();
  const button = $('#provider-account-form button'), provider = settingsProvider.value, current = epoch;
  button.disabled = settingsProvider.disabled = true;
  try {
    const account = await api('/api/profiles','POST',{provider,email:$('#provider-email').value});
    if (current !== epoch) return;
    $('#add-account').open = false;
    $('#provider-email').value = '';
    manage(provider,account.id,account.label);
    queue = [loginProvider(provider)];
    await refresh();
  } catch (err) {
    if (!$('#connections').hidden) report(err);
    else if (current === epoch) profileError(err);
  } finally { button.disabled = settingsProvider.disabled = false; }
};
// The native host follows this tap using its existing system Google sign-in flow.
$('#connect-google').onclick = event => {
  if (!event.isTrusted || !connectMarker) {
    event.preventDefault();
    $('#profile-status').textContent = 'Account settings are not ready. Reopen Settings and try again.';
    return;
  }
  const secure = location.protocol === 'https:';
  const name = (secure ? '__Host-kg_' : 'kg_local_') + 'connect';
  document.cookie = name + '=' + connectMarker + '; Path=/; SameSite=Lax; Max-Age=600' + (secure ? '; Secure' : '');
};
$('#profile-authorize').onclick = () => busy($('#profile-authorize'), async () => {
  const current = epoch, provider = active;
  const data = await api(scoped('/api/connections/' + provider + '/authorize'), 'POST');
  if (current === epoch && provider === active) await showDisplay(data.password, current, provider);
});
function showSection(name) {
  ++profilesRequest;
  for (const section of ['chats','connections','settings']) {
    const current = name === section, button = $('#nav-' + section);
    $('#' + section).hidden = !current;
    if (button) {
      if (current || (section === 'settings' && name === 'connections')) button.setAttribute('aria-current', 'page');
      else button.removeAttribute('aria-current');
    }
  }
  $(name === 'chats' ? '#chat-heading' : '#' + name + '-title').focus({ preventScroll: true });
  if (name === 'connections') {
    checkConnections();
  } else {
    resetConnections(profile);
    if (name === 'settings') {
      $('#settings').scrollTop = 0;
      void loadAccess();
      void loadProfiles().catch(profileError);
    }
  }
}
for (const name of ['chats','settings']) $('#nav-' + name).onclick = () => showSection(name);
$('#back-settings').onclick = () => showSection('settings');

// WebKit can resize only the visual viewport when the software keyboard opens.
function fitWindow() {
  const viewport = window.visualViewport;
  if (!viewport || viewport.scale !== 1) return;
  const style = document.documentElement.style;
  if (viewport.height + 1 < window.innerHeight)
    style.setProperty('--visible-height', viewport.height + 'px');
  else style.removeProperty('--visible-height');
}
window.visualViewport?.addEventListener('resize', fitWindow);
fitWindow();
$('#close-view').onclick = closeDisplay;
$('#skip').onclick = () =>
  busy($('#skip'), async () => {
    const current = epoch;
    const state = await api(scoped('/api/connections'));
    if (epoch === current) await next(state.providers);
  });
$('#instructions form').onsubmit = async (e) => {
  e.preventDefault();
  const field = $('#instructions input');
  await busy($('#instructions form button'), async () => {
    const current = epoch, provider = active;
    await api(scoped('/api/connections/' + provider + '/code'), 'POST', { code: field.value });
    if (epoch !== current || active !== provider) return;
    field.value = '';
    $('#instructions form').hidden = true;
    $('#instructions p').textContent = 'Checking the provider connection…';
    await refresh();
  });
};
$('#logout').onclick = () =>
  busy($('#logout'), async () => {
    await api('/auth/logout', 'POST');
    closeDisplay();
    location.replace('/');
  });
$('#connect').onclick = () =>
  busy($('#connect'), async () => {
    clearStep();
    queue = Object.keys(names);
    $('#status').textContent = 'Checking your connections…';
    await refresh();
  });
try {
  const me = await api('/api/me');
  $('#identity').textContent = me.email ?? '';
  $('#entry-status').textContent = 'Sign in to see your chats and connections.';
  $('#entry').hidden = !!me.email;
  $('#login').hidden = !!me.email;
  $('#workspace').hidden = !me.email;
  $('#logout').hidden = !me.email;
  if (me.email) {
    openChats(me.email);
    const params = new URL(location.href).searchParams;
    const connected = params.get('connected');
    if (connected || params.get('settings') === 'accounts') {
      // Return to account settings even if this device last had a chat open.
      document.querySelector('#all-chats:not([hidden])')?.click();
      history.replaceState(null,'','/');
      showSection('settings');
      if (connected) {
        const data = await api('/api/profiles');
        const account = data.profiles.find(row => row.id === connected);
        if (account) {
          $('#profile-status').textContent = 'Google profile added: ' + (connected === 'primary' ? me.email : account.label);
        }
      }
    }
    timer = setInterval(checkConnections, 5000);
    await api('/api/workspace', 'POST');
  }
} catch (err) {
  if ($('#workspace').hidden) $('#entry-status').textContent = err.message;
  else report(err);
}
window.addEventListener('pagehide', () => {
  clearInterval(timer);
  closeDisplay();
});
