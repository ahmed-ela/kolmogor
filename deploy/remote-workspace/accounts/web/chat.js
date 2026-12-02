import { renderReply } from './reply-markdown.js';
import { phoneUsage } from './usage.js';
import { installEdgeBack } from './iphone-edge-back.js';

const $ = (id) => document.getElementById(id);
const sourceName = model => model?.startsWith('gemini/') ? 'Gemini' : model?.startsWith('claude/') ? 'Claude' : 'Codex';

function icon(name, className) {
  const svg = document.createElementNS('http://www.w3.org/2000/svg', 'svg');
  svg.setAttribute('aria-hidden', 'true');
  if (className) svg.setAttribute('class', className);
  const use = document.createElementNS(svg.namespaceURI, 'use');
  use.setAttribute('href', '#i-' + name);
  svg.append(use);
  return svg;
}

async function api(path, data) {
  const response = await fetch(
    '/api/chats' + path,
    data
      ? {
          method: 'POST',
          headers: { 'Content-Type': 'application/json' },
          body: JSON.stringify(data),
        }
      : {},
  );
  const body = await response.json();
  if (response.status === 401) {
    location.replace('/');
    throw new Error('Sign in to reopen your workspace.');
  }
  if (!response.ok)
    throw Object.assign(new Error(body.error || 'Could not load chats.'), { status: response.status });
  return body;
}

export function openChats(account) {
  const key = 'kolmogor.workspace.selectedChat.' + account;
  let selected = null,
    generation = 0,
    next,
    working = false,
    sending = false,
    retry;
  let rows = new Map(),
    list = new Map(),
    busyRead = false,
    timer;

  const usage = document.documentElement.dataset.ui === 'iphone' ? phoneUsage(api) : undefined;
  const phone = document.documentElement.dataset.ui === 'iphone';
  let workingRequest, pausePosting, pauseRequested = false;
  let queue = [], queueHeld = false;
  const sendButton = $('chat-send');
  const browserChoices = new Map();
  const browserPicker = $('chat-browser');
  browserPicker.onchange = () => browserChoices.set(selected,browserPicker.value);
  let savedBrowserMode = 'model';
  const drafts = new Map();
  const choices = new Map();
  const picker = $('chat-model');
  const profilePicker = $('chat-profile'), providerPicker = $('chat-provider');
  let modelRequest = 0, draftProfile, catalogProfile;
  let catalog = [], providers = {}, catalogError = '', storedModel, historyReady = false;
  function renderPicker() {
    const choice = choices.get(selected) || storedModel || catalog.find((m) => m.isDefault)?.id || catalog[0]?.id;
    const options = [];
    for (const [key,label] of [['codex','Codex'],['gemini','Gemini'],['claude','Claude']]) {
      const models = catalog.filter(row => row.provider === key);
      if (!models.length) continue;
      const group = document.createElement('optgroup');
      const tier = providers[key]?.plan;
      group.label = tier ? label + ' · ' + tier[0].toUpperCase() + tier.slice(1) : label;
      for (const {id,name} of models) group.append(new Option(name,id));
      options.push(group);
    }
    if (!options.length) options.push(new Option(catalogError || 'Loading models…', ''));
    else if (choice && !catalog.some((m) => m.id === choice))
      options.unshift(new Option(choice + ' (unavailable)', ''));
    picker.replaceChildren(...options);
    picker.value = catalog.some((m) => m.id === choice) ? choice : '';
    controls();
  }
  async function loadModels() {
    const current = ++modelRequest, chat = selected;
    const query = new URLSearchParams(chat ? {chat} : draftProfile ? {profile:draftProfile} : {});
    if (chat === '') query.set('provider',providerPicker.value);
    catalog = [];
    catalogProfile = undefined;
    catalogError = '';
    renderPicker();
    try {
      const result = await api('/models' + (query.size ? '?' + query : ''));
      if (current !== modelRequest || selected !== chat) return;
      catalogProfile = result.profile;
      catalog = result.models || [];
      providers = result.providers || {};
      const choices = result.profiles ?? [];
      const actual = providers[providerPicker.value]?.account;
      profilePicker.replaceChildren(...choices.map(p => new Option(
        p.id === 'primary' && ((p.id === catalogProfile && actual) || p.email) ? 'Primary · ' + ((p.id === catalogProfile && actual) || p.email) : p.label,p.id)));
      profilePicker.value = catalogProfile;
      profilePicker.hidden = chat !== '';
      const indicator = $('thread-profile');
      indicator.hidden = !chat;
      indicator.textContent = 'Account · ' + (result.profileLabel ?? choices.find(p => p.id === catalogProfile)?.label ?? '');
      if (Object.values(providers).some(p => p.status === 'identity_mismatch')) catalogError = 'Signed in with a different account. Check Connections.';
      else if (!catalog.length) catalogError = 'Connect this account in Connections';
      else if (Object.values(providers).some(p => p.status === 'unavailable')) catalogError = 'Some models are unavailable';
    } catch {
      if (current !== modelRequest || selected !== chat) return;
      catalogError = 'Models unavailable';
    }
    renderPicker();
  }
  providerPicker.onchange = () => {
    if (selected !== '' || sending || (retry && retry.prompt === input.value)) return;
    draftProfile = undefined;
    choices.delete('');
    void loadModels();
  };
  profilePicker.onchange = () => {
    if (selected !== '' || sending || (retry && retry.prompt === input.value)) return;
    retry = undefined;
    draftProfile = profilePicker.value;
    choices.delete('');
    void loadModels();
  };
  picker.onchange = () => {
    choices.set(selected, picker.value);
    controls();
  };
  $('retry-models').onclick = loadModels;
  const input = $('chat-input');
  const scroller = $('conversation');
  let followReply = true;
  let source, streamRequest, paint, preview = '';

  function closeStream() {
    cancelAnimationFrame(paint);
    paint = undefined;
    source?.close();
    source = undefined;
    streamRequest = undefined;
    preview = '';
  }

  function showPreview() {
    paint = undefined;
    const line = $('live-reply');
    if (!line) return;
    const atEnd = scroller.scrollHeight - scroller.scrollTop - scroller.clientHeight < 48;
    line.hidden = !preview;
    renderReply(line.lastElementChild, preview);
    if (atEnd) scroller.scrollTop = scroller.scrollHeight;
  }

  function watchReply(request) {
    if (request && streamRequest === request) return;
    closeStream();
    if (!request || document.hidden) return;
    const events = new EventSource('/api/chats/' + selected + '/turns/' + request + '/events');
    streamRequest = request;
    source = events;
    for (const type of ['actions','queue']) {
      events.addEventListener(type, () => { if (source === events) requestRefresh(); });
    }
    for (const type of ['snapshot', 'delta']) {
      events.addEventListener(type, (event) => {
        if (source !== events) return;
        const text = JSON.parse(event.data);
        preview = type === 'snapshot' ? text : preview + text;
        if (type === 'snapshot') requestRefresh();
        paint ??= requestAnimationFrame(showPreview);
      });
    }
    events.addEventListener('settled', () => {
      if (source !== events) return;
      closeStream();
      void refresh();
    });
    events.onerror = () => {
      if (source !== events) return;
      if (events.readyState === EventSource.CLOSED) closeStream();
      // The scheduled read rechecks authorization and history. A rejected subscription
      // must not immediately create another one; EventSource retries transient disconnects.
      schedule();
    };
  }

  function sizeInput() {
    input.style.height = 'auto';
    input.style.height = input.scrollHeight + 'px';
  }

  function controls() {
    const visible = selected !== null;
    $('all-chats').hidden = !visible;
    $('chat-index').hidden = visible;
    $('conversation').hidden = !visible;
    $('chat-form').hidden = !visible;
    $('new-chat').hidden = visible;
    $('draft-greeting').hidden = selected !== '';
    $('workspace').toggleAttribute('data-thread', visible);
    $('destinations').hidden = visible;
    picker.hidden = !visible;
    usage?.select(selected,catalogProfile,picker.value,picker.selectedOptions[0]?.text);
    $('browser-profile-choice').hidden = !visible || !catalogProfile || catalogProfile === 'primary';
    browserPicker.value = browserChoices.get(selected) ?? savedBrowserMode;
    browserPicker.disabled = !historyReady || sending || Boolean(retry && retry.prompt === input.value);
    profilePicker.disabled = sending || Boolean(retry && retry.prompt === input.value);
    providerPicker.disabled = profilePicker.disabled;
    picker.disabled = !historyReady || !catalog.length || sending || Boolean(retry && retry.prompt === input.value);
    $('retry-models').hidden = !visible || !catalogError;
    const canPause = phone && working && Boolean(workingRequest) && !input.value.trim();
    const enqueue = working || queue.length > 0;
    const label = canPause ? 'Pause reply' : enqueue ? 'Queue message' : 'Send';
    input.placeholder = enqueue ? 'Queue a message' : 'Message';
    sendButton.type = canPause ? 'button' : 'submit';
    sendButton.setAttribute('aria-label',label);
    sendButton.title = label;
    sendButton.lastElementChild.hidden = canPause || !enqueue || !input.value.trim();
    sendButton.classList.toggle('enqueue', !sendButton.lastElementChild.hidden);
    sendButton.querySelector('use').setAttribute('href',canPause ? '#i-pause' : '#i-send');
    sendButton.disabled = canPause ? pauseRequested || pausePosting === workingRequest :
      sending || !historyReady || !picker.value || !input.value.trim();
    input.readOnly = sending;
    $('new-chat').disabled = sending || selected === '';
    $('all-chats').disabled = sending;
  }

  const signInDialog = $('chat-sign-in');
  const signInStatus = signInDialog.querySelector('[role=status]');
  let signInAttempt = 0, disconnectSignIn, signInTimer;
  const unavailableSignIns = new Set();
  const signInRoute = (chat,request,id) => '/' + chat + '/turns/' + request + '/actions/' + id + '/sign-in';
  // Older clients recorded both private redirects and ordinary read failures as "failed".
  // Check only visible legacy receipts, one at a time. Opening always verifies the tab again.
  const verifiedLegacySignIns = new Set();
  let legacyChecks = Promise.resolve();
  const legacyObserver = new IntersectionObserver(entries => {
    for (const {target,isIntersecting} of entries) {
      if (!isIntersecting) continue;
      legacyObserver.unobserve(target);
      legacyChecks = legacyChecks.then(async () => {
        if (!target.isConnected) return;
        const route = target.dataset.signInRoute;
        try {
          if (!verifiedLegacySignIns.has(route)) await api(route + '/status', {});
          if (!target.isConnected) return;
          verifiedLegacySignIns.add(route);
        } catch (error) {
          if (!target.isConnected) return;
          if (error.status === 409) {
            unavailableSignIns.add(route);
            return;
          }
        }
        const button = target.querySelector('button[data-sign-in-route]');
        if (button) button.hidden = false;
      });
    }
  });
  function closeSignIn() {
    signInAttempt++;
    clearTimeout(signInTimer);
    const disconnect = disconnectSignIn;
    disconnectSignIn = undefined;
    disconnect?.();
    if (signInDialog.open) signInDialog.close();
  }
  signInDialog.addEventListener('close', () => { if (!signInDialog.open) closeSignIn(); });
  async function openSignIn(chat, request, id, continueSignIn = false) {
    if (selected !== chat || signInDialog.open) return;
    const attempt = ++signInAttempt;
    const current = () => attempt === signInAttempt && selected === chat && signInDialog.open;
    const route = signInRoute(chat,request,id);
    const title = $('chat-sign-in-title'), check = $('check-chat-sign-in'), browser = $('show-chat-sign-in-tab');
    const handoff = $('chat-provider-handoff'), display = signInDialog.querySelector('.browser-display');
    display.hidden = true;
    display.replaceChildren();
    signInDialog.classList.remove('display-open','phone-display');
    title.textContent = 'Continue sign-in';
    signInStatus.textContent = 'Checking the original tab…';
    signInDialog.showModal();

    let priorStep, showingGitHub = false, opened = false;
    const phone = matchMedia('(max-width: 600px)').matches;
    const result = $('chat-sign-in-result');
    result.hidden = true;
    let checkingReturn = false, keyboardField, layoutVersion = 0;
    const fieldChanges = new EventTarget();
    function setKeyboardField(field) {
      keyboardField = field;
      fieldChanges.dispatchEvent(new Event('change'));
    }
    function refreshKeyboardLayout(invalidate = true) {
      if (invalidate) setKeyboardField(undefined);
      layoutVersion++;
      scheduleReturnCheck(0);
    }
    const watchUntil = Date.now() + 15 * 60_000;
    function scheduleReturnCheck(ms) {
      clearTimeout(signInTimer);
      if (current() && Date.now() < watchUntil) signInTimer = setTimeout(verifyReturn,ms);
    }
    function finishGitHub(login) {
      closeSignIn();
      result.textContent = 'Signed in to GitHub as ' + login + '.';
      result.hidden = false;
    }
    async function verifyReturn() {
      if (!current() || checkingReturn) return;
      checkingReturn = true;
      const version = layoutVersion;
      try {
        if (!document.hidden) {
          const status = await api(route + '/status', {});
          if (!current()) return;
          if (version === layoutVersion) {
            setKeyboardField(status.host === 'github.com' && status.step === 'github-sms' ? status.keyboardField : undefined);
          }
          if (status.host === 'github.com' && status.step === 'signed-in' && status.login) {
            finishGitHub(status.login);
            return;
          }
        }
      } catch { setKeyboardField(undefined); }
      finally { checkingReturn = false; }
      scheduleReturnCheck(version === layoutVersion ? 5000 : 0);
    }
    function showSignInError(error) {
      signInStatus.textContent = error.message;
      check.hidden = error.status === 409;
      if (check.hidden) {
        browser.hidden = true;
        unavailableSignIns.add(route);
        for (const button of $('messages').querySelectorAll('button[data-sign-in-route]'))
          if (button.dataset.signInRoute === route) button.remove();
      }
    }
    async function checkTab(openProvider = false) {
      signInStatus.textContent = 'Checking the original tab…';
      check.disabled = true;
      browser.hidden = handoff.hidden = true;
      handoff.removeAttribute('href');
      try {
        const {host,step,login} = await api(route + '/status', {});
        if (!current()) return;
        const same = priorStep === step + '@' + host;
        priorStep = step + '@' + host;
        browser.textContent = 'Open workspace browser';
        browser.dataset.variant = 'ghost';
        title.textContent = 'Sign in to ' + host;
        check.hidden = step === 'signed-in';
        browser.hidden = step === 'signed-in';
        if (step === 'signed-in') {
          if (showingGitHub && host === 'github.com' && login) { finishGitHub(login); return; }
          title.textContent = 'Signed in to ' + host;
          signInStatus.textContent = 'The original tab is signed in as ' + login + '.';
        } else if (host === 'login.microsoftonline.com' && step === 'outlook-saved-login') {
          title.textContent = 'Use your saved Microsoft login';
          signInStatus.textContent = 'Approve on your iPhone to use the login filled by workspace Chrome.';
          handoff.href = '/api/chats' + route + '/saved-login/review';
          handoff.textContent = 'Approve with Face ID';
          handoff.hidden = false;
        } else if (host === 'login.microsoftonline.com' && step === 'outlook-choose-login') {
          signInStatus.textContent = 'Choose your saved Microsoft login in workspace Chrome, or add it in Chrome Password Manager. Then tap Check again.';
          browser.textContent = 'Open Microsoft sign-in';
        } else if (step === 'codex-device' && ['auth.openai.com','chatgpt.com'].includes(host)) {
          signInStatus.textContent = 'Open the provider’s form on this device and enter your device code there.';
          handoff.textContent = 'Continue on this device';
          handoff.href = 'https://' + host + '/codex/device';
          handoff.hidden = false;
        } else if (host === 'github.com' && step === 'github-sms') {
          title.textContent = 'GitHub verification code';
          signInStatus.textContent = same ? 'GitHub is still waiting for the code it texted you.' : 'Enter the code GitHub texted you.';
          browser.textContent = 'Enter code on GitHub';
          browser.dataset.variant = 'primary';
          if (phone && !opened) await openBrowser(true);
        } else if (host === 'github.com' && step === 'github-passkey') {
          signInStatus.textContent = same ? 'GitHub is still asking for a passkey in this tab.' : 'GitHub is asking for a passkey in this tab.';
        } else if (openProvider && !phone && step === 'provider') {
          await openBrowser(false);
        } else {
          signInStatus.textContent = 'The website needs you to continue in its original tab.';
        }
      } catch (error) {
        if (current()) showSignInError(error);
      } finally {
        if (current()) check.disabled = false;
      }
    }
    check.hidden = true;
    check.onclick = () => checkTab();
    async function openBrowser(mobile) {
      if (opened) return;
      opened = true;
      showingGitHub = priorStep === 'github-sms@github.com' || priorStep === 'github-passkey@github.com';
      browser.hidden = check.hidden = handoff.hidden = true;
      signInStatus.textContent = 'Opening the original tab…';
      try {
        const {view} = await import('/display.js');
        if (!current()) return;
        const {profile,password,inset} = await api(route, {});
        if (!current()) return;
        signInDialog.classList.add('display-open');
        signInDialog.classList.toggle('phone-display',mobile);
        // Keep the viewer's dimensions during the first measurement. The first
        // visible frame can then respond to a field tap in that same gesture.
        display.style.visibility = mobile ? 'hidden' : '';
        display.hidden = false;
        title.textContent = showingGitHub ? 'Sign in on github.com' : 'Workspace browser';
        signInStatus.textContent = 'Connecting to the workspace browser…';
        disconnectSignIn = view(display, password, () => {
          if (!current()) return;
          display.hidden = true;
          opened = false;
          signInDialog.classList.remove('display-open','phone-display');
          signInStatus.textContent = 'The browser view has closed. Check the sign-in or reopen the tab.';
          browser.hidden = check.hidden = false;
          if (showingGitHub) scheduleReturnCheck(0);
        }, profile, mobile ? '/api/chats' + route + '/display' : undefined,inset,async()=>{
          if (!current()) return;
          if (mobile && priorStep === 'github-sms@github.com') {
            await verifyReturn();
            if (!current() || !opened) return;
            display.style.visibility = '';
            signInStatus.textContent = keyboardField ? 'Tap the code field to type.' : 'Tap the code field, then Keyboard to type.';
          } else {
            display.style.visibility = '';
            signInStatus.textContent = showingGitHub ? 'This card closes when GitHub confirms your account.' : 'Finish signing in here, then return to the chat.';
          }
        },signInDialog.querySelector('header form'),{field:()=>keyboardField,refresh:refreshKeyboardLayout,changes:fieldChanges});
        if (showingGitHub && !mobile) scheduleReturnCheck(2000);
      } catch (error) {
        if (current()) {
          opened = false;
          browser.hidden = false;
          showSignInError(error);
        }
      }
    }
    browser.onclick = () => openBrowser(phone && priorStep === 'github-sms@github.com');
    await checkTab(continueSignIn);
  }

  function select(id, moveFocus = false) {
    closeSignIn();
    if (selected !== id) {
      $('chat-sign-in-result').hidden = true;
      unavailableSignIns.clear();
      verifiedLegacySignIns.clear();
    }
    if (selected !== null) {
      if (input.value) drafts.set(selected, { value: input.value, retry });
      else drafts.delete(selected);
    }
    generation++;
    closeStream();
    selected = id;
    modelRequest++;
    catalog = [];
    catalogProfile = undefined;
    $('thread-profile').hidden = true;
    profilePicker.hidden = true;
    if (id === '' && !drafts.has('')) { draftProfile = undefined; providerPicker.value = 'codex'; choices.delete(''); }
    storedModel = undefined;
    savedBrowserMode = 'model';
    historyReady = id === '';
    if (id) localStorage.setItem(key, id);
    else localStorage.removeItem(key);
    next = null;
    rows = new Map();
    list = new Map();
    busyRead = false;
    sending = false;
    working = false;
    workingRequest = undefined; pausePosting = undefined; pauseRequested = false;
    retry = drafts.get(id)?.retry;
    followReply = true;
    $('chat-heading').textContent = id === null ? 'Chats' : 'New chat';
    input.value = drafts.get(id)?.value || '';
    $('chat-status').textContent = '';
    queue = [];
    queueHeld = false;
    $('chat-queue').hidden = true;
    $('messages').replaceChildren();
    $('chat-list').replaceChildren();
    $('more-chats').hidden = true;
    $('older-turns').hidden = true;
    $('chat-empty').hidden = true;
    renderPicker();
    if (id !== null) void loadModels();
    if (id !== null) sizeInput();
    if (id === '') {
      input.focus();
      return;
    }
    if (moveFocus) $('chat-heading').focus();
    void refresh();
  }

  function renderList() {
    const items = [...list.values()]
      .sort((a, b) => b.updated - a.updated)
      .map((chat) => {
        const li = document.createElement('li'),
          button = document.createElement('button');
        button.type = 'button';
        const glyph = document.createElement('span'), title = document.createElement('span');
        glyph.className = 'chat-glyph';
        glyph.append(icon('chats'));
        title.className = 'row-title';
        title.textContent = chat.title;
        button.append(glyph, title, icon('next', 'chevron'));
        button.onclick = () => select(chat.id, true);
        li.append(button);
        return li;
      });
    $('chat-list').replaceChildren(...items);
    $('chat-empty').hidden = items.length !== 0;
    $('more-chats').hidden = !next;
  }

  function renderQueue(page) {
    queue = page.queue ?? [];
    queueHeld = Boolean(page.queueHeld);
    $('chat-queue').hidden = !queue.length;
    $('queue-heading').textContent = queueHeld ? 'Queue paused' : 'Queued';
    $('resume-queue').hidden = !queueHeld;
    $('queued-prompts').replaceChildren(...queue.map(item => {
      const li = document.createElement('li');
      li.textContent = item.prompt;
      return li;
    }));
  }

  $('resume-queue').onclick = async () => {
    const chat = selected, first = queue[0]?.request, button = $('resume-queue');
    if (!queueHeld || !first) return;
    button.disabled = true;
    try { await api('/' + chat + '/queue/' + first + '/resume', {}); }
    catch (err) { if (chat === selected) $('chat-status').textContent = err.message; }
    finally {
      button.disabled = false;
      if (chat === selected) requestRefresh();
    }
  };

  function renderTurns(older) {
    const anchor = scroller.scrollHeight - scroller.scrollTop;
    const atEnd = anchor - scroller.clientHeight < 48;
    const jumpToEnd = followReply || atEnd;
    const turns = [...rows.values()].sort((a, b) => a.seq - b.seq);
    const messages = [];
    legacyObserver.disconnect();
    const line = (role, text, modelLabel) => {
      const li = document.createElement('li'),
        who = document.createElement('strong'),
        content = document.createElement('div');
      li.className = role === 'You' ? 'user-message' : 'agent-message';
      if (role === 'Codex' || role === 'Gemini') who.append(icon('brand'));
      who.append(modelLabel || role);
      if (role === 'You' || role === 'Workspace') content.textContent = text;
      else renderReply(content, text);
      li.append(who, content);
      messages.push(li);
      return li;
    };
    for (const turn of turns) {
      if (turn.prompt) line('You', turn.prompt);
      const signIns = new Map();
      for (const item of turn.actions || []) {
        const a = item.action;
        const card = document.createElement('li');
        card.className = 'action-card card';
        const title = document.createElement('strong'), details = document.createElement('pre');
        const methodLabel = {menu:'Open verification options',sms:'Select text message',send:'Request verification text'};
        const toolName = a.tool === 'browser_choose_method' ? methodLabel[a.ref?.split('.')[0]] || 'Choose verification method' :
          a.tool === 'browser_resend_sms' ? 'Resend GitHub SMS' : a.tool === 'contacts_list' ? 'List Apple Contacts' : a.tool === 'contacts_get' ? 'Read contact details' :
          a.tool === 'imessage_send' ? 'Send iMessage' : a.tool === 'imessage_status' ? 'Check iMessage connection' : a.tool.replaceAll('_',' ');
        title.textContent = toolName + ' · ' + (item.state === 'pending' ? 'Approval needed' : item.state);
        details.textContent = a.tool === 'browser_choose_method' ? 'Use the original sign-in tab' : a.tool === 'terminal' ? a.command : a.tool === 'connections' ? 'Read provider connection statuses' :
          a.tool === 'contacts_list' ? (a.query ? 'Search for ' + a.query : 'List contact names') + (a.offset ? ' (from ' + (a.offset+1) + ')' : '') :
          a.tool === 'contacts_get' ? 'Read phone numbers and emails for ' + a.name + (a.offset ? ' (from ' + (a.offset+1) + ')' : '') :
          a.tool === 'imessage_send' ? 'To: ' + a.recipient + '\n' + a.text : a.tool === 'imessage_status' ? 'Check the paired Mac’s Messages worker' :
          Object.entries(a).filter(([k])=>k !== 'tool').map(([k,v])=>k + ': ' + v).join('\n') || 'List workspace browser tabs';
        card.append(title,details);
        const selectedAccount = ['browser_choose_account','browser_resume_sms','browser_resend_sms'].includes(a.tool) && item.state === 'completed';
        if (selectedAccount || (a.tool === 'browser_read' && item.state === 'sign_in_required')) {
          if (!selectedAccount) title.textContent = 'Browser · Sign-in needed';
          signIns.set(JSON.stringify([a.tab, a.url]), {item, card});
        } else if (a.tool === 'browser_read' && item.state === 'failed') {
          const button = document.createElement('button'), chat = selected;
          button.type = 'button';
          button.className = 'btn';
          button.dataset.variant = 'outline';
          button.dataset.signInRoute = signInRoute(chat,turn.request,item.id);
          button.textContent = 'Check for sign-in tab';
          button.onclick = () => openSignIn(chat,turn.request,item.id);
          if (!unavailableSignIns.has(button.dataset.signInRoute)) {
            button.hidden = !verifiedLegacySignIns.has(button.dataset.signInRoute);
            card.append(button);
            if (button.hidden) {
              card.dataset.signInRoute = button.dataset.signInRoute;
              legacyObserver.observe(card);
            }
          }
        }
        if (item.state === 'pending') {
          const buttons = document.createElement('div'), error = document.createElement('p');
          const chat = selected;
          for (const choice of ['Allow once','Deny']) {
            const button = document.createElement('button');
            button.type = 'button';
            button.className = 'btn';
            button.dataset.variant = choice === 'Deny' ? 'outline' : 'primary';
            button.textContent = choice;
            button.onclick = async () => {
              for (const b of buttons.children) b.disabled = true;
              try {
                const response = await fetch('/api/chats/' + chat + '/turns/' + turn.request + '/actions/' + item.id,
                  {method:'POST',body:new URLSearchParams({decision:choice === 'Deny' ? 'deny' : 'allow'})});
                if (!response.ok) throw Error((await response.json()).error);
              } catch (err) { error.textContent = err.message; for (const b of buttons.children) b.disabled = false; }
              if (selected === chat) void refresh();
            };
            buttons.append(button);
          }
          card.append(buttons,error);
        }
        messages.push(card);
      }
      if (turn.pauseRequested && turn.reply) line(sourceName(turn.requestedModel),turn.reply,'Partial reply');
      if (turn.state === 'paused') line('Workspace','Reply paused.');
      if (turn.state === 'completed') {
        const label = turn.model && (turn.requestedModel && turn.requestedModel !== turn.model
          ? turn.model + ' (requested ' + turn.requestedModel + ')' : turn.model.replace(/^gemini\//,''));
        line(sourceName(turn.model), turn.reply, label);
      }
      if (turn.state === 'working' && !turn.pauseRequested) {
        const text = streamRequest === turn.request ? preview : '';
        const live = line(sourceName(turn.requestedModel), text);
        live.id = 'live-reply';
        live.hidden = !text;
      }
      if (turn.error) line('Workspace', turn.error);
      for (const {item, card} of signIns.values()) {
        const chat = selected, button = document.createElement('button');
        const url = URL.canParse(item.action.url) ? new URL(item.action.url) : null;
        const host = url?.protocol === 'https:' ? url.hostname : '';
        const needsInput = item.state === 'sign_in_required' || item.action.tool === 'browser_resume_sms';
        const label = needsInput ? 'Continue sign-in' : 'Check sign-in';
        button.type = 'button';
        button.className = 'btn';
        button.dataset.variant = 'primary';
        button.dataset.signInRoute = signInRoute(chat,turn.request,item.id);
        if (unavailableSignIns.has(button.dataset.signInRoute)) continue;
        button.textContent = host ? label + ' for ' + host : label;
        button.onclick = () => openSignIn(chat,turn.request,item.id,needsInput);
        if (signIns.size === 1) {
          const li = document.createElement('li');
          li.className = 'sign-in-action';
          li.append(button);
          messages.push(li);
        } else {
          card.append(button);
        }
      }
    }
    working = turns.at(-1)?.state === 'working';
    $('messages').replaceChildren(...messages);
    $('older-turns').hidden = !next;
    const latest = turns.at(-1);
    workingRequest = working ? latest.request : undefined;
    pauseRequested = Boolean(working && latest.pauseRequested);
    $('chat-status').textContent = !working ? '' : pauseRequested ?
      (latest.actions?.at(-1)?.state === 'running' ? 'Pausing after the current action…' : 'Pausing…') :
      latest.actions?.at(-1)?.state === 'pending'
      ? 'Waiting for your approval' : sourceName(latest.requestedModel) + ' is replying…';
    controls();
    if (older) scroller.scrollTop = scroller.scrollHeight - anchor;
    else if (jumpToEnd) scroller.scrollTop = scroller.scrollHeight;
    followReply = false;
  }

  let refreshPending = false;
  function requestRefresh() {
    refreshPending = true;
    if (!busyRead && !sending) void refresh();
  }
  async function refresh(older = false) {
    if (selected === '' || busyRead || sending || (older && !next)) return;
    const epoch = generation,
      before = older ? '?before=' + next : '';
    busyRead = true;
    refreshPending = false;
    try {
      const page = await api((selected ? '/' + selected : '') + before);
      if (epoch !== generation) return;
      // Retain older pages during a refresh. A page cursor always refers to the oldest loaded page.
      const cache = selected ? rows : list,
        incoming = selected ? page.turns : page.chats;
      const idOf = (row) => (selected ? row.seq : row.id);
      const oldest = selected
        ? Math.min(...rows.keys())
        : Math.min(...[...list.values()].map((chat) => chat.updated));
      const order = (row) => (selected ? row.seq : row.updated);
      if (!cache.size || older || incoming.some((row) => order(row) <= oldest)) next = page.next;
      else if (incoming.length && !incoming.some((row) => cache.has(idOf(row)))) {
        cache.clear();
        next = page.next;
      }
      let changed = false;
      for (const row of incoming) {
        const id = idOf(row),
          prior = cache.get(id);
        if (!prior || (selected ? prior.state !== row.state || prior.pauseRequested !== row.pauseRequested || JSON.stringify(prior.actions) !== JSON.stringify(row.actions) : prior.updated !== row.updated))
          changed = true;
        cache.set(id, row);
      }
      if (selected) {
        if (JSON.stringify(queue) !== JSON.stringify(page.queue ?? []) || queueHeld !== Boolean(page.queueHeld)) {
          renderQueue(page);
          changed = true;
        }
        if (!older) savedBrowserMode = page.browserMode ?? 'model';
        controls();
        const latestTurn = incoming.at(-1);
        const currentModel = queue.at(-1)?.model || (!older && latestTurn?.state === 'working' ? latestTurn.requestedModel : null) || page.model;
        if (!historyReady || (!older && storedModel !== currentModel)) {
          storedModel = currentModel;
          historyReady = true;
          renderPicker();
        }
        $('chat-heading').textContent = page.title;
        if (changed || followReply) renderTurns(older);
        const latest = working && [...rows.values()].find((row) => row.state === 'working');
        watchReply(latest?.request);
      } else {
        if (changed || !cache.size) renderList();
        $('chat-status').textContent = '';
      }
    } catch (err) {
      if (epoch !== generation) return;
      if (err.status === 404 && selected) {
        select(null);
        return;
      }
      $('chat-status').textContent = err.message;
    } finally {
      if (generation === epoch) {
        busyRead = false;
        if (refreshPending) void refresh();
      }
    }
  }

  $('first-chat').onclick = $('new-chat').onclick = () => select('');
  $('all-chats').onclick = () => select(null, true);
  if (phone) installEdgeBack($('chats'), () => {
    if (selected === null || $('chats').closest('[hidden]') || $('usage-detail').matches(':popover-open')) return;
    if (signInDialog.open) return { button: signInDialog.querySelector('form[method="dialog"] button'), version: signInAttempt };
    return { button: $('all-chats'), version: generation };
  });
  $('more-chats').onclick = $('older-turns').onclick = () => refresh(true);
  input.oninput = () => {
    sizeInput();
    controls();
  };
  sendButton.addEventListener('click',async event => {
    if (sendButton.type !== 'button') return;
    event.preventDefault();
    const chat = selected, request = workingRequest;
    if (!request || sendButton.disabled) return;
    pausePosting = request;
    controls();
    try {
      await api('/'+chat+'/turns/'+request+'/pause',{});
      if (selected === chat && workingRequest === request) {
        pauseRequested = true;
        $('chat-status').textContent = 'Pausing…';
        requestRefresh();
      }
    } catch (err) {
      if (selected === chat && workingRequest === request) $('chat-status').textContent = err.message;
    } finally {
      if (pausePosting === request) pausePosting = undefined;
      controls();
    }
  });
  $('chat-form').onsubmit = async (event) => {
    event.preventDefault();
    const prompt = $('chat-input').value;
    if (sendButton.type !== 'submit' || sendButton.disabled || !prompt.trim()) return;
    if (!retry || retry.prompt !== prompt) retry = { prompt, queue:true, model: picker.value, profile:catalogProfile,
      browserMode:catalogProfile === 'primary' ? 'model' : browserPicker.value, request: crypto.randomUUID() };
    generation++;
    busyRead = false;
    sending = true;
    controls();
    $('chat-status').textContent = 'Sending…';
    try {
      const result = await api(selected ? '/' + selected : '', retry);
      const same = selected === result.id;
      drafts.delete(selected);
      savedBrowserMode = retry.browserMode;
      browserChoices.delete(selected);
      choices.delete(selected);
      storedModel = retry.model;
      followReply = true;
      selected = result.id;
      if (!same) {
        draftProfile = undefined;
        profilePicker.hidden = true;
        $('thread-profile').hidden = profilePicker.options.length < 2;
      }
      localStorage.setItem(key, selected);
      if (!same) rows.clear();
      retry = undefined;
      input.value = '';
      sizeInput();
      $('chat-status').textContent = 'Message received.';
    } catch (err) {
      if (err.status >= 400 && err.status < 500) retry = undefined;
      $('chat-status').textContent = err.message;
      return;
    } finally {
      sending = false;
      controls();
    }
    await refresh();
    schedule();
  };
  const saved = localStorage.getItem(key);
  select(saved && /^[0-9a-f-]{36}$/.test(saved) ? saved : null);
  async function poll() {
    void usage?.refresh();
    if (!document.hidden && source?.readyState !== EventSource.OPEN) await refresh();
    schedule();
  }
  function schedule() {
    clearTimeout(timer);
    timer = window.setTimeout(poll, working || (queue.length && !queueHeld) ? 1400 : 8000);
  }
  schedule();
  document.addEventListener('visibilitychange', () => {
    if (document.hidden) closeStream();
    else { void usage?.refresh(); void refresh(); }
  });
  window.addEventListener('pagehide', () => {
    closeSignIn();
    clearTimeout(timer);
    closeStream();
  });
  window.addEventListener('pageshow', (event) => {
    if (event.persisted) { void refresh(); schedule(); }
  });
}
