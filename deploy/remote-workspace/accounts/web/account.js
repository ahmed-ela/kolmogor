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
  $('#connections').dataset.profile = id;
  delete $('#connections').dataset.codexStatus;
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
  stepVersion = 0,
  opening = false,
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
  ++stepVersion;
  active = null;
  opening = false;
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
  const version = ++stepVersion;
  opening = true;
  pending = false;
  $('#status').textContent = '';
  setPairingCode('');
  $('#instructions').hidden = false;
  $('#instructions h2').textContent = names[provider];
  $('#instructions p').textContent = 'Opening this connection…';
  $('#skip').hidden = !queue;
  $('#instructions form').hidden = true;
  $('#authorize').hidden = true;
  $('#profile-authorize').hidden = true;
  let data;
  try {
    data = await api(scoped('/api/connections/' + provider + '/' + action), 'POST');
  } catch (err) {
    if (stepVersion !== version) return;
    queue = null;
    clearStep();
    report(err);
    return;
  }
  if (stepVersion !== version) return;
  opening = false;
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
      if (navigator.userAgent.includes('KolmogorDeviceCodeToolbar/1')) {
        $('#instructions p').textContent = 'When OpenAI asks for your device code, tap the copy icon in the sign-in toolbar, then paste into the first box.';
      } else {
        link.dataset.deviceCode = data.userCode;
        target.hash = 'kolmogor-copy-code';
        link.textContent = 'Copy code and open OpenAI';
        if (navigator.userAgent.includes('KolmogorDeviceCodeShare/1')) {
          $('#instructions p').textContent = 'Paste the device code when OpenAI asks. To copy it again without leaving OpenAI, tap Share, then Copy device code.';
        }
      }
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
function svgIcon(id, className) {
  const svg = document.createElementNS('http://www.w3.org/2000/svg', 'svg');
  svg.setAttribute('aria-hidden', 'true');
  if (className) svg.setAttribute('class', className);
  const use = document.createElementNS(svg.namespaceURI, 'use');
  use.setAttribute('href', '#i-' + id);
  svg.append(use);
  return svg;
}
function statusBadge(initialText = 'Checking…', tone = 'loading') {
  const meta = document.createElement('span');
  meta.className = 'settings-row-meta';
  const dot = document.createElement('span');
  dot.className = 'status-dot';
  dot.dataset.state = tone;
  dot.setAttribute('aria-hidden', 'true');
  const text = document.createElement('span');
  text.className = 'status-text';
  text.textContent = initialText;
  meta.append(dot, text);
  return { meta, dot, text };
}
function applyStatus(target, statusKey) {
  const info = health[statusKey] ?? { label: 'Status unavailable', tone: 'off' };
  target.dot.dataset.state = info.tone;
  target.text.textContent = info.label;
}
function renderProviders(providers) {
  const signature = JSON.stringify(Object.keys(names).map((key) => providers[key]));
  if (signature === renderedProviders) return;
  const rows = [];
  for (const [provider, name] of Object.entries(names)) {
    if (connectionProvider && provider !== loginProvider(connectionProvider)) continue;
    const row = document.createElement('li'),
      body = document.createElement('div'),
      title = document.createElement('span'),
      button = document.createElement('button');
    body.className = 'settings-row-body';
    title.className = 'settings-row-title';
    title.textContent = name;
    const status = providers[provider];
    const badge = statusBadge();
    applyStatus(badge, status);
    body.append(title, badge.meta);
    button.type = 'button';
    button.className = 'btn settings-compact-btn';
    button.dataset.variant = 'outline';
    button.textContent =
      provider === 'chrome'
        ? 'Open browser'
        : status === 'connected'
          ? 'Check'
          : status === 'pending'
            ? 'Continue'
            : status === 'identity_mismatch' ? 'Reconnect' : 'Connect';
    button.onclick = () =>
      busy(button, async () => {
        queue = null;
        if (provider !== 'chrome' && status === 'connected') await refresh();
        else await start(provider,status === 'identity_mismatch' ? 'switch' : 'start');
      });
    row.append(body, button);
    rows.push(row);
  }
  $('#providers').replaceChildren(...rows);
  renderedProviders = signature;
}
async function refresh() {
  if (loading) return;
  loading = true;
  const current = epoch, version = opening ? null : stepVersion;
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
    $('#connections').dataset.codexStatus = state.providers.codex;
    renderProviders(state.providers);
    if (opening || stepVersion !== version) return;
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
$('#connections').addEventListener('kolmogor-pairing-refresh', () => {
  if (!$('#connections').hidden) refresh().catch(report);
});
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
const health = {
  connected: { label: 'Connected', tone: 'ok' },
  disconnected: { label: 'Not connected', tone: 'off' },
  identity_mismatch: { label: 'Different account signed in', tone: 'warn' },
  pending: { label: 'Sign-in in progress', tone: 'warn' },
  ready: { label: 'Ready', tone: 'ok' },
};
let profilesRequest = 0, connectMarker;
function manage(provider,id,label) {
  connectionProvider = provider;
  resetConnections(id);
  $('#connections-title').textContent = providerNames[provider] ?? (provider === 'chrome' ? 'Workspace browser' : 'All connections');
  $('#detail-account').textContent = label || '';
  $('#connect').hidden = Boolean(provider);
  showSection('connections');
  $('#connections').scrollTop = 0;
}
function loadingRow(text) {
  const row = document.createElement('div');
  row.className = 'settings-row settings-loading';
  row.textContent = text;
  return row;
}
async function loadProfiles() {
  const request = ++profilesRequest;
  connectMarker = undefined;
  const list = $('#account-list'), browsers = $('#browser-list');
  if (!list.childElementCount) list.replaceChildren(loadingRow('Loading accounts…'));
  if (!browsers.childElementCount) browsers.replaceChildren(loadingRow('Loading browser…'));
  const groups = await Promise.allSettled(Object.keys(providerNames).map(provider => api('/api/profiles?provider=' + provider)));
  if (request !== profilesRequest) return;
  // Each profile owns a separate workspace. Read status once per profile,
  // shared across its rows; never allocate a workspace just to show Settings.
  const byProfile = new Map();
  const trackStatus = (profileId, key, badge) => {
    const targets = byProfile.get(profileId) ?? [];
    targets.push({ key, badge });
    byProfile.set(profileId, targets);
  };
  const accountNodes = [];
  const browserNodes = [];
  let hasMulti = false;
  Object.entries(providerNames).forEach(([provider, providerName], index) => {
    const group = document.createElement('section');
    group.className = 'provider-group';
    group.dataset.provider = provider;
    accountNodes.push(group);
    const result = groups[index];
    if (result.status !== 'fulfilled') {
      const row = document.createElement('div');
      row.className = 'settings-row';
      const body = document.createElement('div');
      body.className = 'settings-row-body';
      const title = document.createElement('span');
      title.className = 'settings-row-title';
      title.textContent = providerName;
      const sub = document.createElement('span');
      sub.className = 'settings-row-sub';
      sub.textContent = 'Could not load accounts';
      body.append(title, sub);
      row.append(body);
      group.append(row);
      if (provider === 'gemini') browserNodes.push(loadingRow('Could not load browser profiles'));
      return;
    }
    const data = result.value;
    connectMarker = data.connectMarker;
    const multi = data.profiles.length > 1;
    if (multi) hasMulti = true;
    if (!multi && data.profiles.length === 1) {
      const account = data.profiles[0];
      const email = account.email || (account.id !== 'primary' ? account.label : '');
      const manageLabel = email || 'Primary profile';
      const btn = document.createElement('button');
      btn.type = 'button';
      btn.className = 'settings-row settings-row-btn profile-row';
      btn.setAttribute('aria-label', 'Manage ' + providerName + (email ? ' · ' + email : ''));
      const body = document.createElement('span');
      body.className = 'settings-row-body';
      const title = document.createElement('span');
      title.className = 'settings-row-title';
      title.textContent = providerName;
      const badge = statusBadge();
      if (email) {
        const sep = document.createElement('span');
        sep.className = 'meta-sep';
        sep.setAttribute('aria-hidden', 'true');
        sep.textContent = '·';
        const detail = document.createElement('span');
        detail.className = 'meta-detail';
        detail.textContent = email;
        badge.meta.append(sep, detail);
      }
      body.append(title, badge.meta);
      btn.append(body, svgIcon('next', 'chevron'));
      btn.onclick = () => manage(provider, account.id, manageLabel);
      trackStatus(account.id, loginProvider(provider), badge);
      group.append(btn);
    } else {
      group.classList.add('is-multi');
      const heading = document.createElement('h3');
      heading.className = 'provider-group-label';
      heading.textContent = providerName;
      group.append(heading);
      for (const account of data.profiles) {
        const isDefault = account.id === data.selected;
        const name = account.email || (account.id === 'primary' ? 'Primary' : account.label);
        const context = providerName + ' · ' + name;
        const wrap = document.createElement('div');
        wrap.className = 'settings-row-wrap profile-row';
        const main = document.createElement('button');
        main.type = 'button';
        main.className = 'settings-row-main';
        main.setAttribute('aria-label', 'Manage: ' + context);
        main.onclick = () => manage(provider, account.id, name);
        const body = document.createElement('span');
        body.className = 'settings-row-body';
        const head = document.createElement('span');
        head.className = 'settings-row-head';
        const title = document.createElement('span');
        title.className = 'settings-row-title';
        title.textContent = name;
        head.append(title);
        if (isDefault) {
          const pill = document.createElement('span');
          pill.className = 'profile-default';
          pill.textContent = 'Default';
          head.append(pill);
        }
        const badge = statusBadge();
        body.append(head, badge.meta);
        main.append(body);
        const actions = document.createElement('div');
        actions.className = 'profile-actions';
        if (!isDefault) {
          const makeDefault = document.createElement('button');
          makeDefault.type = 'button';
          makeDefault.className = 'settings-pill-btn';
          makeDefault.textContent = 'Set default';
          makeDefault.setAttribute('aria-label', 'Make default: ' + context);
          makeDefault.onclick = async () => {
            const controls = list.querySelectorAll('button');
            controls.forEach(control => { control.disabled = true; });
            try {
              await api('/api/profiles/select', 'POST', { profile: account.id, provider });
              if (request === profilesRequest)
                $('#profile-status').textContent = name + ' is now the default for new ' + providerName + ' chats.';
            } catch (err) {
              if (request === profilesRequest) profileError(err);
            }
            if (request === profilesRequest) await loadProfiles();
          };
          actions.append(makeDefault);
        }
        actions.append(svgIcon('next', 'chevron'));
        wrap.append(main, actions);
        trackStatus(account.id, loginProvider(provider), badge);
        group.append(wrap);
      }
    }
    if (provider === 'gemini') {
      const multiBrowser = data.profiles.length > 1;
      for (const account of data.profiles) {
        const label = account.id === 'primary' ? 'Primary' : account.label;
        const rowTitle = multiBrowser ? 'Browser · ' + label : 'Browser';
        const btn = document.createElement('button');
        btn.type = 'button';
        btn.className = 'settings-row settings-row-btn profile-row';
        btn.setAttribute('aria-label', 'Manage ' + rowTitle);
        const body = document.createElement('span');
        body.className = 'settings-row-body';
        const title = document.createElement('span');
        title.className = 'settings-row-title';
        title.textContent = rowTitle;
        const badge = statusBadge();
        body.append(title, badge.meta);
        btn.append(body, svgIcon('next', 'chevron'));
        btn.onclick = () => manage('chrome', account.id, account.id === 'primary' ? 'Primary browser' : label);
        trackStatus(account.id, 'chrome', badge);
        browserNodes.push(btn);
      }
    }
  });
  list.replaceChildren(...accountNodes);
  browsers.replaceChildren(...browserNodes);
  const providersFootnote = $('#providers-footnote');
  if (providersFootnote) providersFootnote.hidden = !hasMulti;
  const pendingProfiles = [...byProfile.entries()];
  async function checkNext() {
    while (request === profilesRequest && pendingProfiles.length) {
      const [id, targets] = pendingProfiles.shift();
      let state;
      try { state = await api('/api/connections?profile=' + encodeURIComponent(id)); } catch { /* Unknown is not disconnected. */ }
      if (request !== profilesRequest) return;
      for (const { key, badge } of targets)
        applyStatus(badge, state?.ready ? state.providers?.[key] : undefined);
    }
  }
  await Promise.all(Array.from({ length: Math.min(3, pendingProfiles.length) }, checkNext));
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
$('#primary-setup').onclick = () => manage(undefined,'primary','Primary workspace');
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
      $('#profile-status').textContent = '';
      $('#access-status').textContent = '';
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
