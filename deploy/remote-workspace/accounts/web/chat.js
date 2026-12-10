import { renderReply } from './reply-markdown.js';
import { phoneUsage } from './usage.js';
import { createMobileDictationController } from './voice-dictation.js';
import { normalizeAvatarFile } from './avatar.js';
import { MAX_CHAT_IMAGES, isSupportedChatImageFile, normalizeChatImageFile } from './chat-images.js';
import {
  appendQueueItem,
  editQueueItem,
  moveQueueItem,
  normalizeQueuePromptText,
  queueBannerMessage,
  queueItemStatusLabel,
  removeQueueItem,
  sanitizeSyncedQueueForWire,
} from './queue.js';
import {
  activityLabel,
  agentWorkingPreview,
  formatWorkedFor,
  normalizeActivityItems,
  shouldShowActivityDisclosure,
} from './activity.js';
import { createEdgeSwipeBackController } from './swipe-back.js';
import { inferModelProvider, resolveCatalogModelId, shouldTreatAsEmptyDraft } from './model-sync.js';

const $ = (id) => document.getElementById(id);
const sourceName = (model) =>
  model?.startsWith('gemini/') ? 'Gemini' : model?.startsWith('claude/') ? 'Claude' : 'Codex';

function icon(name, className) {
  const svg = document.createElementNS('http://www.w3.org/2000/svg', 'svg');
  svg.setAttribute('aria-hidden', 'true');
  if (className) svg.setAttribute('class', className);
  const use = document.createElementNS(svg.namespaceURI, 'use');
  use.setAttribute('href', '#i-' + name);
  svg.append(use);
  return svg;
}

function renderAvatar(el, agent) {
  el.replaceChildren();
  if (agent?.avatarDataUrl) {
    const img = document.createElement('img');
    img.src = agent.avatarDataUrl;
    img.alt = '';
    el.append(img);
    el.classList.add('has-image');
    return;
  }
  el.classList.remove('has-image');
  const name = (agent?.name || '').trim();
  const initial = name ? Array.from(name)[0].toUpperCase() : '';
  if (initial && /[A-Z0-9]/.test(initial)) {
    el.textContent = initial;
  } else {
    el.append(icon('brand'));
  }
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

const clientId = 'web-' + (crypto.randomUUID ? crypto.randomUUID() : String(Date.now()));

async function agentApi(path, { method = 'GET', data } = {}) {
  const headers = { 'X-Kolmogor-Client-ID': clientId };
  if (data !== undefined) headers['Content-Type'] = 'application/json';
  const response = await fetch('/api/agents' + path, {
    method,
    headers,
    ...(data !== undefined ? { body: JSON.stringify({ ...data, clientId }) } : {}),
  });
  const body = await response.json();
  if (response.status === 401) {
    location.replace('/');
    throw new Error('Sign in to reopen your workspace.');
  }
  if (!response.ok)
    throw Object.assign(new Error(body.error || 'Could not update agents.'), { status: response.status });
  return body;
}

export function openChats(account) {
  const key = 'kolmogor.workspace.selectedAgent.' + account;
  const legacyKey = 'kolmogor.workspace.selectedChat.' + account;
  let selectedAgentId = null;
  let selectedChatId = null; // active chat or archived chat ID
  let viewingArchived = false;
  let generation = 0,
    next,
    working = false,
    workingSource = null,
    sending = false,
    retry;
  let rows = new Map(),
    agentsMap = new Map(),
    busyRead = false,
    timer;

  const usage = document.documentElement.dataset.ui === 'iphone' ? phoneUsage(api) : undefined;
  const phone = document.documentElement.dataset.ui === 'iphone';
  let workingRequest, pausePosting, pauseRequested = false;
  let queue = [], queueHeld = false;
  let syncedQueue = { key: null, paused: false, updatedAtMs: 0, items: [] };
  let queueExpanded = true;
  let queueBusy = false;
  let editingQueueId = null;
  let editingQueueDraft = '';
  const activityOpenState = new Map();
  let activityTicker = null;
  const sendButton = $('chat-send');
  const attachButton = $('chat-attach');
  const imageInput = $('chat-image-input');
  const attachmentsStrip = $('chat-attachments');
  const imageLightbox = $('image-lightbox');
  let pendingImages = [];
  let imageUploadOps = 0;
  const browserChoices = new Map();
  const browserPicker = $('chat-browser');
  browserPicker.onchange = () => browserChoices.set(selectedChatId || selectedAgentId, browserPicker.value);
  let savedBrowserMode = 'model';
  const drafts = new Map();
  const choices = new Map();
  const accountChoices = new Map();
  let codexAccounts = [], catalogUpdatedAt = 0;
  const picker = $('chat-model');
  const profilePicker = $('chat-profile'), providerPicker = $('chat-provider');
  let modelRequest = 0, draftProfile, catalogProfile, loadedModelsKey = null;
  let catalog = [], providers = {}, profilesByProvider = {}, lastProfiles = [], lastProfileLabel = '';
  let catalogError = '', storedModel, historyReady = false, draftProviderTouched = false;

  // Global real-time agent sync SSE stream (receives Mac & server events live!)
  let syncSource = null;
  let lastSyncSeq = 0;
  let syncReconnectTimer = null;

  function currentAgent() {
    return selectedAgentId ? agentsMap.get(selectedAgentId) ?? null : null;
  }

  function isEmptyDraftState() {
    const agent = currentAgent();
    const activeCount =
      agent?.activeChat && (!selectedChatId || agent.activeChat.id === selectedChatId)
        ? agent.activeChat.turnCount
        : undefined;
    return shouldTreatAsEmptyDraft({
      agentId: selectedAgentId,
      chatId: selectedChatId,
      viewingArchived,
      historyReady,
      rowsSize: rows.size,
      agentTurnCount: activeCount,
    });
  }

  function selectedModel() {
    const option = picker.selectedOptions[0];
    return option?.dataset.model ?? option?.value ?? '';
  }

  function pickedCodexProfile() {
    return picker.selectedOptions[0]?.dataset.profile;
  }

  function activeModelProfile(model = selectedModel()) {
    if (model === selectedModel() && pickedCodexProfile()) return pickedCodexProfile();
    const provider = inferModelProvider(model);
    if (provider && providers[provider]?.profile) return providers[provider].profile;
    return catalogProfile;
  }

  function renderAccountControls() {
    const isEmptyDraft = isEmptyDraftState();
    const activeProvider = isEmptyDraft
      ? providerPicker.value
      : inferModelProvider(selectedModel()) || providerPicker.value;
    const providerGroup = profilesByProvider[activeProvider];
    const providerChoices = providerGroup?.profiles ?? lastProfiles;
    const activeProfile =
      pickedCodexProfile() || providers[activeProvider]?.profile || providerGroup?.selected || catalogProfile || 'primary';
    const actual = codexAccounts.find(a => a.profile === pickedCodexProfile())?.account ?? providers[activeProvider]?.account;
    profilePicker.replaceChildren(
      ...providerChoices.map(
        (p) =>
          new Option(
            p.id === 'primary' && ((p.id === activeProfile && actual) || p.email)
              ? 'Primary · ' + ((p.id === activeProfile && actual) || p.email)
              : p.label,
            p.id,
          ),
      ),
    );
    if (providerChoices.some((p) => p.id === activeProfile)) profilePicker.value = activeProfile;
    profilePicker.hidden = !isEmptyDraft || providerChoices.length < 2;
    const indicator = $('thread-profile');
    const indicatorChoices = providerChoices.length >= 2 ? providerChoices : lastProfiles;
    indicator.hidden = !selectedChatId || isEmptyDraft || indicatorChoices.length < 2;
    const matched = indicatorChoices.find((p) => p.id === activeProfile);
    const label =
      matched?.id === 'primary' && (actual || matched.email)
        ? 'Primary · ' + (actual || matched.email)
        : matched?.label || lastProfileLabel || '';
    indicator.textContent = label ? 'Account · ' + label : '';
  }

  function renderPicker() {
    const scopeKey = selectedChatId || selectedAgentId || '';
    const explicitChoice = choices.get(scopeKey) || storedModel;
    const resolvedChoice = resolveCatalogModelId(explicitChoice, catalog);
    const preferredPool =
      isEmptyDraftState() && draftProviderTouched
        ? catalog.filter((m) => m.provider === providerPicker.value)
        : catalog;
    const fallbackPool = preferredPool.length ? preferredPool : catalog;
    const defaultChoice = fallbackPool.find((m) => m.isDefault)?.id || fallbackPool[0]?.id || '';
    const choice = resolvedChoice || (!explicitChoice ? defaultChoice : '');
    const options = [];
    let optionValue = choice;
    for (const [k, label] of [['codex', 'Codex'], ['gemini', 'Gemini'], ['claude', 'Claude']]) {
      if (k === 'codex' && codexAccounts.length) {
        const candidates = [];
        for (const { account, plan, profile, models } of codexAccounts) {
          if (!models.length) continue;
          const group = document.createElement('optgroup');
          group.label = [account, plan?.toUpperCase()].filter(Boolean).join(' · ');
          for (const model of models) {
            const balance = model.remaining == null ? 'usage unknown' : model.remaining + '% left';
            const option = new Option(model.name + ' · ' + balance, profile + ':' + model.id);
            option.dataset.model = model.id;
            option.dataset.profile = profile;
            option.disabled = model.remaining === 0;
            group.append(option);
            if (model.id === choice && !option.disabled)
              candidates.push({ value: option.value, profile, remaining: model.remaining });
          }
          options.push(group);
        }
        if (catalog.some(m => m.id === choice && m.provider === k)) {
          const preferred = accountChoices.get(scopeKey) ?? providers.codex?.profile;
          const available = candidates.filter(c => c.remaining > 0);
          const pool = available.length ? available : candidates;
          const picked = pool.find(c => c.profile === preferred)
            ?? pool.sort((a, b) => (b.remaining ?? -1) - (a.remaining ?? -1))[0];
          optionValue = picked?.value ?? '';
          if (!picked) options.unshift(new Option(choice + ' · no usage left', ''));
        }
        continue;
      }
      const models = catalog.filter((row) => row.provider === k);
      if (!models.length) continue;
      const group = document.createElement('optgroup');
      const tier = providers[k]?.plan;
      group.label = tier ? label + ' · ' + tier[0].toUpperCase() + tier.slice(1) : label;
      for (const { id, name } of models) group.append(new Option(name, id));
      options.push(group);
    }
    if (!options.length) options.push(new Option(catalogError || 'Loading models…', ''));
    else if (explicitChoice && !resolvedChoice)
      options.unshift(new Option(explicitChoice + ' (unavailable)', ''));
    picker.replaceChildren(...options);
    picker.value = optionValue || '';
    renderAccountControls();
    controls();
  }

  async function loadModels({ refreshOnly = false } = {}) {
    const current = ++modelRequest;
    const agentId = selectedAgentId;
    const chat = selectedChatId;
    const isEmptyDraft = isEmptyDraftState();
    if (isEmptyDraft && !draftProviderTouched) {
      const inferred = inferModelProvider(choices.get(chat || agentId || '') || storedModel);
      if (inferred) providerPicker.value = inferred;
    }
    const query = new URLSearchParams(
      chat && !isEmptyDraft ? { chat } : draftProfile ? { profile: draftProfile } : {},
    );
    if (phone && chat && !isEmptyDraft && !viewingArchived) query.set('accounts', '1');
    loadedModelsKey = chat && !isEmptyDraft ? 'chat:' + chat : 'draft:' + (draftProfile || 'auto');
    if (!refreshOnly) {
      catalog = [];
      codexAccounts = [];
      catalogProfile = undefined;
      catalogError = '';
      renderPicker();
    }
    try {
      const result = await api('/models' + (query.size ? '?' + query : ''));
      if (current !== modelRequest || selectedAgentId !== agentId || selectedChatId !== chat) return;
      catalogUpdatedAt = Date.now();
      catalogError = '';
      catalogProfile = result.profile;
      catalog = result.models || [];
      codexAccounts = result.codexAccounts || [];
      const knownModels = new Set(catalog.map(m => m.id));
      for (const account of codexAccounts) {
        for (const model of account.models) {
          if (!knownModels.has(model.id)) catalog.push(model);
          knownModels.add(model.id);
        }
      }
      providers = result.providers || {};
      profilesByProvider = result.profilesByProvider || {};
      lastProfiles = result.profiles ?? [];
      lastProfileLabel = result.profileLabel ?? '';
      const currentDraft = isEmptyDraftState();
      const scopeKey = chat || agentId || '';
      const resolvedChoice = resolveCatalogModelId(choices.get(scopeKey) || storedModel, catalog);
      const selectedChoice = resolvedChoice || catalog.find((m) => m.isDefault)?.id || catalog[0]?.id || '';
      const activeProvider = inferModelProvider(selectedChoice);
      if (currentDraft && !draftProviderTouched && activeProvider) {
        providerPicker.value = activeProvider;
      }
      const mismatchedActive = Boolean(activeProvider && providers[activeProvider]?.status === 'identity_mismatch');
      if ((!catalog.length && Object.values(providers).some((p) => p.status === 'identity_mismatch')) || mismatchedActive)
        catalogError = 'Signed in with a different account. Check AI provider accounts in Settings.';
      else if (!catalog.length) catalogError = 'Connect this account in Settings → AI provider accounts';
      else if (Object.values(providers).some((p) => p.status === 'unavailable'))
        catalogError = 'Some models are unavailable';
    } catch {
      if (current !== modelRequest || selectedAgentId !== agentId) return;
      if (!refreshOnly) loadedModelsKey = null;
      catalogError = 'Models unavailable';
    }
    renderPicker();
  }

  function syncAgentModelChoice(nextModel, targetAgentId, targetChatId, codexProfile) {
    if (!targetAgentId || viewingArchived || !nextModel) return;
    const existingAgent = agentsMap.get(targetAgentId);
    if (existingAgent) {
      existingAgent.model = nextModel;
      if (existingAgent.activeChat && (!targetChatId || existingAgent.activeChat.id === targetChatId)) {
        existingAgent.activeChat.model = nextModel;
      }
    }
    void agentApi('/' + targetAgentId, {
      method: 'PATCH',
      data: {
        model: nextModel,
        ...(codexProfile && { codexProfile }),
        ...(targetChatId ? { chatId: targetChatId } : {}),
      },
    })
      .then((res) => {
        if (res.syncSeq) lastSyncSeq = Math.max(lastSyncSeq, res.syncSeq);
        if (res.agent) agentsMap.set(res.agent.id, res.agent);
      })
      .catch((err) => {
        if (selectedAgentId === targetAgentId && selectedChatId === targetChatId) {
          $('chat-status').textContent = err.message || 'Could not sync model selection.';
        }
      });
  }

  providerPicker.onchange = () => {
    if (rows.size || sending || (retry && retry.prompt === input.value)) return;
    draftProviderTouched = true;
    const hadDraftProfile = Boolean(draftProfile);
    draftProfile = undefined;
    const scopeKey = selectedChatId || selectedAgentId || '';
    const providerModels = catalog.filter((row) => row.provider === providerPicker.value);
    if (!hadDraftProfile && providerModels.length) {
      const nextModel = providerModels.find((m) => m.isDefault)?.id || providerModels[0].id;
      if (scopeKey) choices.set(scopeKey, nextModel);
      storedModel = nextModel;
      renderPicker();
      syncAgentModelChoice(nextModel, selectedAgentId, selectedChatId);
      return;
    }
    choices.delete(scopeKey);
    storedModel = undefined;
    void loadModels();
  };
  profilePicker.onchange = () => {
    if (rows.size || sending || (retry && retry.prompt === input.value)) return;
    draftProviderTouched = true;
    retry = undefined;
    draftProfile = profilePicker.value;
    choices.delete(selectedChatId || selectedAgentId || '');
    void loadModels();
  };
  picker.onchange = () => {
    const nextModel = selectedModel();
    const targetAgentId = selectedAgentId;
    const targetChatId = selectedChatId;
    const scopeKey = targetChatId || targetAgentId || '';
    if (scopeKey) choices.set(scopeKey, nextModel);
    const codexProfile = pickedCodexProfile();
    if (scopeKey && codexProfile) accountChoices.set(scopeKey, codexProfile);
    if (nextModel) storedModel = nextModel;
    const nextProvider = inferModelProvider(nextModel);
    let needsReload = false;
    if (isEmptyDraftState() && nextProvider) {
      draftProviderTouched = true;
      providerPicker.value = nextProvider;
      const validProfiles = profilesByProvider[nextProvider]?.profiles ?? [];
      if (draftProfile && !validProfiles.some((p) => p.id === draftProfile)) {
        draftProfile = undefined;
        needsReload = true;
      }
    }
    renderAccountControls();
    controls();
    syncAgentModelChoice(nextModel, targetAgentId, targetChatId, codexProfile);
    if (needsReload) void loadModels();
  };
  function refreshAccountBalances() {
    if (document.hidden || !codexAccounts.length || Date.now() - catalogUpdatedAt < 60_000) return;
    catalogUpdatedAt = Date.now();
    void loadModels({ refreshOnly: true });
  }
  $('retry-models').onclick = () => loadModels();

  const input = $('chat-input');
  const scroller = $('conversation');
  let dictation = null;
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
    if (!request || !selectedChatId || document.hidden) return;
    const events = new EventSource('/api/chats/' + selectedChatId + '/turns/' + request + '/events');
    streamRequest = request;
    source = events;
    for (const type of ['actions', 'queue']) {
      events.addEventListener(type, () => {
        if (source === events) requestRefresh();
      });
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
      schedule();
    };
  }

  function sizeInput() {
    input.style.height = 'auto';
    input.style.height = input.scrollHeight + 'px';
  }

  function updateHeader() {
    const agent = currentAgent();
    const visible = selectedAgentId !== null;
    const avatarEl = $('agent-header-avatar');
    avatarEl.hidden = !visible;
    if (visible) {
      renderAvatar(avatarEl, agent);
      const draftAvatar = $('draft-agent-avatar');
      if (draftAvatar) renderAvatar(draftAvatar, agent);
      $('chat-heading').textContent = agent?.name || 'Agent';
      $('draft-agent-title').textContent = agent?.name ? agent.name : 'Kolmogor will take care of it.';
      const pill = $('agent-instructions-pill');
      const instr = (agent?.instructions || '').trim();
      pill.hidden = !instr;
      pill.textContent = instr;
    } else {
      $('chat-heading').textContent = 'Agents';
    }
  }

  function controls() {
    const visible = selectedAgentId !== null;
    const isEmptyActive = visible && !viewingArchived && rows.size === 0 && !working;
    $('all-chats').hidden = !visible;
    $('agent-manage').hidden = !visible;
    $('chat-index').hidden = visible;
    $('conversation').hidden = !visible;
    $('archived-banner').hidden = !visible || !viewingArchived;
    $('chat-form').hidden = !visible || viewingArchived;
    $('new-chat').hidden = visible;
    $('draft-greeting').hidden = !isEmptyActive;
    $('workspace').toggleAttribute('data-thread', visible);
    $('destinations').hidden = visible;
    picker.hidden = !visible || viewingArchived;
    const effectiveProfile = activeModelProfile(selectedModel());
    usage?.select(isEmptyDraftState() || pickedCodexProfile() ? '' : selectedChatId, effectiveProfile, selectedModel(), picker.selectedOptions[0]?.text);
    $('browser-profile-choice').hidden = !visible || viewingArchived || !effectiveProfile || effectiveProfile === 'primary';
    browserPicker.value = browserChoices.get(selectedChatId || selectedAgentId) ?? savedBrowserMode;
    browserPicker.disabled = !historyReady || sending || Boolean(retry && retry.prompt === input.value);
    profilePicker.disabled = sending || Boolean(retry && retry.prompt === input.value);
    providerPicker.disabled = profilePicker.disabled;
    picker.disabled = !historyReady || !catalog.length || sending || Boolean(retry && retry.prompt === input.value);
    $('retry-models').hidden = !visible || viewingArchived || !catalogError;
    const hasText = Boolean(input.value.trim());
    const readyImages = pendingImages.filter((item) => item.id && !item.uploading);
    const hasImages = readyImages.length > 0;
    const hasContent = hasText || hasImages;
    const uploadingImages = imageUploadOps > 0 || pendingImages.some((item) => item.uploading);
    const canPause = working && Boolean(workingRequest) && !hasContent && !uploadingImages;
    const hasSyncedQueue = syncedQueue.items.length > 0;
    const willQueueToSynced =
      !viewingArchived &&
      Boolean(selectedChatId) &&
      (working || hasSyncedQueue || queue.length > 0);
    const enqueue = working || hasSyncedQueue || queue.length > 0;
    const label = canPause ? 'Pause reply' : enqueue ? 'Queue message' : 'Send';
    input.placeholder = enqueue ? 'Queue a message' : 'Message';
    sendButton.type = canPause ? 'button' : 'submit';
    sendButton.setAttribute('aria-label', label);
    sendButton.title = label;
    sendButton.lastElementChild.hidden = canPause || !enqueue || !hasContent;
    sendButton.classList.toggle('enqueue', !sendButton.lastElementChild.hidden);
    sendButton.querySelector('use').setAttribute('href', canPause ? '#i-pause' : '#i-send');
    const dictating = Boolean(dictation?.isActive);
    sendButton.disabled = canPause
      ? pauseRequested || pausePosting === workingRequest
      : willQueueToSynced
        ? sending || uploadingImages || queueBusy || dictating || !selectedModel() || !hasContent || viewingArchived
        : sending || uploadingImages || queueBusy || dictating || !historyReady || !selectedModel() || !hasContent || viewingArchived;
    if (attachButton) {
      attachButton.disabled = sending || viewingArchived || pendingImages.length >= MAX_CHAT_IMAGES;
    }
    const micBtn = $('chat-mic');
    if (micBtn) micBtn.disabled = sending || viewingArchived || dictation?.state === 'starting' || dictation?.state === 'transcribing';
    input.readOnly = sending;
    $('new-chat').disabled = sending;
    $('all-chats').disabled = sending;
  }

  function openImageLightbox(url, filename) {
    if (!imageLightbox || !url) return;
    $('image-lightbox-title').textContent = filename || 'Image';
    const imgEl = $('image-lightbox-img');
    imgEl.src = url;
    imgEl.alt = filename || 'Attached image';
    if (!imageLightbox.open) imageLightbox.showModal();
  }

  if (imageLightbox) {
    imageLightbox.addEventListener('click', (event) => {
      if (event.target === imageLightbox) imageLightbox.close();
    });
    imageLightbox.addEventListener('close', () => {
      $('image-lightbox-img').removeAttribute('src');
    });
  }

  $('chat-messages')?.addEventListener('click', (event) => {
    const btn = event.target?.closest?.('.reply-image-btn');
    if (!btn) return;
    const url = btn.getAttribute('data-image-url');
    const alt = btn.getAttribute('data-image-alt') || 'Image';
    if (url) openImageLightbox(url, alt);
  });

  function renderAttachments() {
    if (!attachmentsStrip) return;
    if (!pendingImages.length) {
      attachmentsStrip.hidden = true;
      attachmentsStrip.replaceChildren();
      return;
    }
    const chips = pendingImages.map((item) => {
      const chip = document.createElement('div');
      chip.className = 'composer-attachment-chip' + (item.uploading ? ' is-uploading' : '');
      chip.setAttribute('role', 'listitem');
      const img = document.createElement('img');
      img.src = item.previewUrl || item.url;
      img.alt = item.filename || 'Attached image';
      const rm = document.createElement('button');
      rm.type = 'button';
      rm.className = 'composer-attachment-remove';
      rm.setAttribute('aria-label', 'Remove ' + (item.filename || 'image'));
      rm.title = 'Remove';
      rm.append(icon('close'));
      rm.onclick = () => {
        pendingImages = pendingImages.filter((entry) => entry.localId !== item.localId);
        retry = undefined;
        renderAttachments();
        controls();
      };
      chip.append(img, rm);
      return chip;
    });
    attachmentsStrip.hidden = false;
    attachmentsStrip.replaceChildren(...chips);
  }

  async function attachImageFiles(fileList) {
    if (!selectedAgentId || viewingArchived || sending) return;
    const files = Array.from(fileList || []).filter(Boolean);
    if (!files.length) return;
    const remainingSlots = MAX_CHAT_IMAGES - pendingImages.length;
    if (remainingSlots <= 0) {
      $('chat-status').textContent = `You can attach up to ${MAX_CHAT_IMAGES} images per message.`;
      return;
    }
    const chosen = files.slice(0, remainingSlots);
    if (files.length > remainingSlots) {
      $('chat-status').textContent = `Only the first ${remainingSlots} image${remainingSlots === 1 ? '' : 's'} were added (max ${MAX_CHAT_IMAGES}).`;
    }
    const targetDraftKey = selectedChatId || selectedAgentId;
    for (const file of chosen) {
      if (!isSupportedChatImageFile(file)) {
        $('chat-status').textContent = 'Choose a PNG, JPEG, HEIC, WebP, or GIF image.';
        continue;
      }
      const localId = crypto.randomUUID ? crypto.randomUUID() : String(Date.now() + Math.random());
      imageUploadOps++;
      let entry = null;
      try {
        $('chat-status').textContent = 'Preparing image…';
        const normalized = await normalizeChatImageFile(file);
        if ((selectedChatId || selectedAgentId) !== targetDraftKey) continue;
        entry = {
          localId,
          id: null,
          url: null,
          previewUrl: normalized.dataUrl,
          mimeType: normalized.mimeType,
          filename: normalized.filename,
          width: normalized.width,
          height: normalized.height,
          uploading: true,
        };
        pendingImages = [...pendingImages, entry];
        retry = undefined;
        renderAttachments();
        controls();
        $('chat-status').textContent = 'Uploading image…';
        const uploaded = await api('/images', {
          mimeType: normalized.mimeType,
          dataBase64: normalized.dataBase64,
          filename: normalized.filename,
          width: normalized.width,
          height: normalized.height,
        });
        const match = pendingImages.find((item) => item.localId === localId);
        if (match) {
          match.id = uploaded.id;
          match.url = uploaded.url;
          match.filename = uploaded.filename;
          match.uploading = false;
        }
        if ((selectedChatId || selectedAgentId) === targetDraftKey) {
          $('chat-status').textContent = '';
        }
      } catch (err) {
        if (entry) pendingImages = pendingImages.filter((item) => item.localId !== localId);
        if ((selectedChatId || selectedAgentId) === targetDraftKey) {
          $('chat-status').textContent = err.message || 'Could not upload image.';
        }
      } finally {
        imageUploadOps = Math.max(0, imageUploadOps - 1);
        renderAttachments();
        controls();
      }
    }
  }

  if (attachButton && imageInput) {
    attachButton.onclick = () => {
      if (!attachButton.disabled) imageInput.click();
    };
    imageInput.onchange = (event) => {
      const files = event.currentTarget.files;
      void attachImageFiles(files);
      event.currentTarget.value = '';
    };
  }
  input.addEventListener('paste', (event) => {
    const items = Array.from(event.clipboardData?.items || []);
    const files = items
      .filter((item) => item.kind === 'file' && item.type.startsWith('image/'))
      .map((item) => item.getAsFile())
      .filter(Boolean);
    if (files.length) {
      event.preventDefault();
      void attachImageFiles(files);
    }
  });
  const chatFormEl = $('chat-form');
  if (chatFormEl) {
    chatFormEl.addEventListener('dragover', (event) => {
      if (event.dataTransfer?.types && Array.from(event.dataTransfer.types).includes('Files')) {
        event.preventDefault();
        chatFormEl.classList.add('is-dragover');
      }
    });
    chatFormEl.addEventListener('dragleave', (event) => {
      if (!chatFormEl.contains(event.relatedTarget)) chatFormEl.classList.remove('is-dragover');
    });
    chatFormEl.addEventListener('drop', (event) => {
      chatFormEl.classList.remove('is-dragover');
      const files = Array.from(event.dataTransfer?.files || []).filter(isSupportedChatImageFile);
      if (files.length) {
        event.preventDefault();
        void attachImageFiles(files);
      }
    });
  }

  // --- Sign-in dialog (preserved verbatim) ---
  const signInDialog = $('chat-sign-in');
  const signInStatus = signInDialog.querySelector('[role=status]');
  let signInAttempt = 0, disconnectSignIn, signInTimer;
  const unavailableSignIns = new Set();
  const signInRoute = (chat, request, id) => '/' + chat + '/turns/' + request + '/actions/' + id + '/sign-in';
  const verifiedLegacySignIns = new Set();
  let legacyChecks = Promise.resolve();
  const legacyObserver = new IntersectionObserver((entries) => {
    for (const { target, isIntersecting } of entries) {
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
  signInDialog.addEventListener('close', () => {
    if (!signInDialog.open) closeSignIn();
  });
  async function openSignIn(chat, request, id) {
    if (selectedChatId !== chat || signInDialog.open) return;
    const attempt = ++signInAttempt;
    const current = () => attempt === signInAttempt && selectedChatId === chat && signInDialog.open;
    const route = signInRoute(chat, request, id);
    const title = $('chat-sign-in-title'), check = $('check-chat-sign-in'), browser = $('show-chat-sign-in-tab');
    const handoff = $('chat-provider-handoff'), display = signInDialog.querySelector('.browser-display');
    display.hidden = true;
    display.replaceChildren();
    signInDialog.classList.remove('display-open', 'phone-display');
    title.textContent = 'Continue sign-in';
    signInStatus.textContent = 'Checking the original tab…';
    signInDialog.showModal();

    let priorStep, showingGitHub = false, opened = false;
    const isNarrow = matchMedia('(max-width: 600px)').matches;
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
      if (current() && Date.now() < watchUntil) signInTimer = setTimeout(verifyReturn, ms);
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
      } catch {
        setKeyboardField(undefined);
      } finally {
        checkingReturn = false;
      }
      scheduleReturnCheck(version === layoutVersion ? 5000 : 0);
    }
    async function checkTab() {
      signInStatus.textContent = 'Checking the original tab…';
      check.disabled = true;
      browser.hidden = handoff.hidden = true;
      handoff.removeAttribute('href');
      try {
        const { host, step, login } = await api(route + '/status', {});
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
        } else if (step === 'codex-device' && ['auth.openai.com', 'chatgpt.com'].includes(host)) {
          signInStatus.textContent = 'Open the provider’s form on this device and enter your device code there.';
          handoff.textContent = 'Continue on this device';
          handoff.href = 'https://' + host + '/codex/device';
          handoff.hidden = false;
        } else if (host === 'github.com' && step === 'github-sms') {
          title.textContent = 'GitHub verification code';
          signInStatus.textContent = same ? 'GitHub is still waiting for the code it texted you.' : 'Enter the code GitHub texted you.';
          browser.textContent = 'Enter code on GitHub';
          browser.dataset.variant = 'primary';
          if (isNarrow && !opened) await openBrowser(true);
        } else if (host === 'github.com' && step === 'github-passkey') {
          signInStatus.textContent = same ? 'GitHub is still asking for a passkey in this tab.' : 'GitHub is asking for a passkey in this tab.';
        } else {
          signInStatus.textContent = 'The website needs you to continue in its original tab.';
        }
      } catch (error) {
        if (current()) {
          signInStatus.textContent = error.message;
          check.hidden = error.status === 409;
          if (check.hidden) {
            unavailableSignIns.add(route);
            for (const button of $('messages').querySelectorAll('button[data-sign-in-route]'))
              if (button.dataset.signInRoute === route) button.remove();
          }
        }
      } finally {
        if (current()) check.disabled = false;
      }
    }
    check.hidden = true;
    check.onclick = checkTab;
    async function openBrowser(mobile) {
      if (opened) return;
      opened = true;
      showingGitHub = priorStep === 'github-sms@github.com' || priorStep === 'github-passkey@github.com';
      browser.hidden = check.hidden = handoff.hidden = true;
      signInStatus.textContent = 'Opening the original tab…';
      try {
        const { view } = await import('/display.js');
        if (!current()) return;
        const { profile, password, inset } = await api(route, {});
        if (!current()) return;
        signInDialog.classList.add('display-open');
        signInDialog.classList.toggle('phone-display', mobile);
        display.style.visibility = mobile ? 'hidden' : '';
        display.hidden = false;
        title.textContent = showingGitHub ? 'Sign in on github.com' : 'Workspace browser';
        signInStatus.textContent = 'Connecting to the workspace browser…';
        disconnectSignIn = view(
          display,
          password,
          () => {
            if (!current()) return;
            display.hidden = true;
            opened = false;
            signInDialog.classList.remove('display-open', 'phone-display');
            signInStatus.textContent = 'The browser view has closed. Check the sign-in or reopen the tab.';
            browser.hidden = check.hidden = false;
            if (showingGitHub) scheduleReturnCheck(0);
          },
          profile,
          mobile ? '/api/chats' + route + '/display' : undefined,
          inset,
          async () => {
            if (!current()) return;
            if (mobile && priorStep === 'github-sms@github.com') {
              await verifyReturn();
              if (!current() || !opened) return;
              display.style.visibility = '';
              signInStatus.textContent = keyboardField ? 'Tap the code field to type.' : 'Tap the code field, then Keyboard to type.';
            } else {
              display.style.visibility = '';
              signInStatus.textContent = showingGitHub
                ? 'This card closes when GitHub confirms your account.'
                : 'Finish signing in here, then return to the chat.';
            }
          },
          signInDialog.querySelector('header form'),
          { field: () => keyboardField, refresh: refreshKeyboardLayout, changes: fieldChanges },
        );
        if (showingGitHub && !mobile) scheduleReturnCheck(2000);
      } catch (error) {
        if (current()) {
          opened = false;
          signInStatus.textContent = error.message;
          browser.hidden = check.hidden = false;
        }
      }
    }
    browser.onclick = () => openBrowser(isNarrow && priorStep === 'github-sms@github.com');
    await checkTab();
  }

  // --- Agent Creation & Agent Settings / History Dialogs ---
  const newAgentDialog = $('new-agent-dialog');
  const agentSheet = $('agent-sheet');
  let confirmDeleteArmed = false;
  let pendingNewAgentAvatar = null;
  let newAvatarBusy = false;
  let editAvatarBusy = false;

  function renderNewAgentAvatar() {
    const previewEl = $('new-agent-avatar-preview');
    const pickBtn = $('new-agent-avatar-pick');
    const removeBtn = $('new-agent-avatar-remove');
    renderAvatar(previewEl, {
      name: $('new-agent-name').value.trim(),
      avatarDataUrl: pendingNewAgentAvatar,
    });
    previewEl.disabled = newAvatarBusy;
    pickBtn.disabled = newAvatarBusy;
    pickBtn.textContent = pendingNewAgentAvatar ? 'Change photo…' : 'Choose photo…';
    removeBtn.hidden = !pendingNewAgentAvatar;
    removeBtn.disabled = newAvatarBusy;
  }

  function openNewAgentDialog() {
    pendingNewAgentAvatar = null;
    newAvatarBusy = false;
    $('new-agent-name').value = '';
    $('new-agent-instructions').value = '';
    $('new-agent-avatar-file').value = '';
    $('new-agent-status').textContent = '';
    $('create-agent-submit').disabled = false;
    renderNewAgentAvatar();
    newAgentDialog.showModal();
    $('new-agent-name').focus();
  }

  $('new-agent-name').addEventListener('input', () => {
    if (!pendingNewAgentAvatar) renderNewAgentAvatar();
  });
  $('new-agent-avatar-preview').onclick = $('new-agent-avatar-pick').onclick = () => {
    if (!newAvatarBusy) $('new-agent-avatar-file').click();
  };
  $('new-agent-avatar-remove').onclick = () => {
    if (newAvatarBusy) return;
    pendingNewAgentAvatar = null;
    $('new-agent-avatar-file').value = '';
    $('new-agent-status').textContent = '';
    renderNewAgentAvatar();
  };
  $('new-agent-avatar-file').onchange = async (event) => {
    const inputEl = event.currentTarget;
    const file = inputEl.files?.[0];
    if (!file) return;
    newAvatarBusy = true;
    $('create-agent-submit').disabled = true;
    $('new-agent-status').textContent = 'Processing photo…';
    renderNewAgentAvatar();
    try {
      pendingNewAgentAvatar = await normalizeAvatarFile(file);
      $('new-agent-status').textContent = 'Photo ready.';
    } catch (err) {
      $('new-agent-status').textContent = err.message || 'Could not use that photo.';
    } finally {
      inputEl.value = '';
      newAvatarBusy = false;
      $('create-agent-submit').disabled = false;
      renderNewAgentAvatar();
    }
  };

  $('new-agent-form').onsubmit = async (event) => {
    event.preventDefault();
    if (newAvatarBusy) return;
    const btn = $('create-agent-submit');
    const name = $('new-agent-name').value.trim() || 'New agent';
    const instructions = $('new-agent-instructions').value.trim();
    const avatarDataUrl = pendingNewAgentAvatar;
    btn.disabled = true;
    $('new-agent-status').textContent = 'Creating agent…';
    try {
      const payload = { name, instructions };
      if (avatarDataUrl) payload.avatarDataUrl = avatarDataUrl;
      const res = await agentApi('', { method: 'POST', data: payload });
      if (res.syncSeq) lastSyncSeq = Math.max(lastSyncSeq, res.syncSeq);
      agentsMap.set(res.agent.id, res.agent);
      pendingNewAgentAvatar = null;
      newAgentDialog.close();
      selectAgent(res.agent.id, res.agent.activeChatId, true);
      input.focus();
    } catch (err) {
      $('new-agent-status').textContent = err.message;
    } finally {
      btn.disabled = false;
    }
  };

  function renderAgentHistoryList(agent) {
    const listEl = $('agent-history-list');
    listEl.replaceChildren();
    if (!agent) return;
    const entries = [];
    if (agent.activeChat) {
      entries.push({
        id: agent.activeChat.id,
        title: agent.activeChat.title || 'Current conversation',
        turnCount: agent.activeChat.turnCount ?? 0,
        isCurrent: true,
      });
    }
    for (const h of agent.history || []) {
      entries.push({
        id: h.id,
        title: h.title || 'Previous conversation',
        turnCount: h.turnCount ?? 0,
        isCurrent: false,
      });
    }
    for (const entry of entries) {
      const li = document.createElement('li');
      const btn = document.createElement('button');
      btn.type = 'button';
      btn.className = 'history-row' + (selectedChatId === entry.id ? ' active' : '');
      const title = document.createElement('span');
      title.className = 'history-title';
      title.textContent = entry.title;
      const meta = document.createElement('span');
      meta.className = 'history-meta';
      meta.textContent = (entry.isCurrent ? 'Current · ' : '') + entry.turnCount + (entry.turnCount === 1 ? ' turn' : ' turns');
      btn.append(title, meta);
      btn.onclick = () => {
        agentSheet.close();
        selectAgent(agent.id, entry.id, true);
      };
      li.append(btn);
      listEl.append(li);
    }
  }

  function renderAgentSheetAvatar(agent) {
    const previewEl = $('agent-avatar-preview');
    const pickBtn = $('agent-avatar-pick');
    const removeBtn = $('agent-avatar-remove');
    renderAvatar(previewEl, agent);
    previewEl.disabled = editAvatarBusy;
    pickBtn.disabled = editAvatarBusy;
    pickBtn.textContent = agent?.avatarDataUrl ? 'Change photo…' : 'Choose photo…';
    removeBtn.hidden = !agent?.avatarDataUrl;
    removeBtn.disabled = editAvatarBusy;
  }

  function refreshMessageAvatars() {
    const agent = currentAgent();
    const badges = $('messages').querySelectorAll('li.agent-message > strong > [data-agent-reply-badge]');
    for (const oldBadge of badges) {
      oldBadge.replaceWith(createAgentReplyBadge(agent));
    }
  }

  function createAgentReplyBadge(agent) {
    if (agent?.avatarDataUrl) {
      const badge = document.createElement('span');
      badge.className = 'agent-avatar agent-avatar-xs';
      badge.dataset.agentReplyBadge = '1';
      badge.setAttribute('aria-hidden', 'true');
      renderAvatar(badge, agent);
      return badge;
    }
    const svg = icon('brand');
    svg.dataset.agentReplyBadge = '1';
    return svg;
  }

  function openAgentSheet() {
    const agent = currentAgent();
    if (!agent) return;
    confirmDeleteArmed = false;
    editAvatarBusy = false;
    $('agent-delete').textContent = 'Delete agent';
    $('agent-edit-name').value = agent.name || '';
    $('agent-edit-instructions').value = agent.instructions || '';
    $('agent-avatar-file').value = '';
    $('agent-sheet-status').textContent = '';
    $('agent-save-btn').disabled = false;
    $('agent-start-fresh').disabled = working;
    renderAgentSheetAvatar(agent);
    renderAgentHistoryList(agent);
    agentSheet.showModal();
  }

  $('agent-avatar-preview').onclick = $('agent-avatar-pick').onclick = () => {
    if (!editAvatarBusy) $('agent-avatar-file').click();
  };
  $('agent-avatar-file').onchange = async (event) => {
    const inputEl = event.currentTarget;
    const file = inputEl.files?.[0];
    const agent = currentAgent();
    if (!file || !agent) return;
    editAvatarBusy = true;
    $('agent-sheet-status').textContent = 'Uploading photo…';
    renderAgentSheetAvatar(agent);
    try {
      const avatarDataUrl = await normalizeAvatarFile(file);
      const res = await agentApi('/' + agent.id, { method: 'PATCH', data: { avatarDataUrl } });
      if (res.syncSeq) lastSyncSeq = Math.max(lastSyncSeq, res.syncSeq);
      agentsMap.set(res.agent.id, res.agent);
      updateHeader();
      renderList();
      refreshMessageAvatars();
      $('agent-sheet-status').textContent = 'Photo updated and synced.';
    } catch (err) {
      $('agent-sheet-status').textContent = err.message || 'Could not update photo.';
    } finally {
      inputEl.value = '';
      editAvatarBusy = false;
      renderAgentSheetAvatar(currentAgent());
    }
  };
  $('agent-avatar-remove').onclick = async () => {
    const agent = currentAgent();
    if (!agent || !agent.avatarDataUrl || editAvatarBusy) return;
    editAvatarBusy = true;
    $('agent-sheet-status').textContent = 'Removing photo…';
    renderAgentSheetAvatar(agent);
    try {
      const res = await agentApi('/' + agent.id, { method: 'PATCH', data: { avatarDataUrl: null } });
      if (res.syncSeq) lastSyncSeq = Math.max(lastSyncSeq, res.syncSeq);
      agentsMap.set(res.agent.id, res.agent);
      updateHeader();
      renderList();
      refreshMessageAvatars();
      $('agent-sheet-status').textContent = 'Photo removed and synced.';
    } catch (err) {
      $('agent-sheet-status').textContent = err.message || 'Could not remove photo.';
    } finally {
      editAvatarBusy = false;
      renderAgentSheetAvatar(currentAgent());
    }
  };

  $('agent-manage').onclick = openAgentSheet;
  $('agent-header-avatar').onclick = openAgentSheet;
  $('draft-agent-avatar').onclick = openAgentSheet;
  $('chat-heading').onclick = () => {
    if (selectedAgentId) openAgentSheet();
  };

  $('agent-edit-form').onsubmit = async (event) => {
    event.preventDefault();
    const agent = currentAgent();
    if (!agent) return;
    const name = $('agent-edit-name').value.trim();
    const instructions = $('agent-edit-instructions').value.trim();
    if (!name) {
      $('agent-sheet-status').textContent = 'Enter a name for this agent.';
      return;
    }
    $('agent-save-btn').disabled = true;
    $('agent-sheet-status').textContent = 'Saving…';
    try {
      const res = await agentApi('/' + agent.id, { method: 'PATCH', data: { name, instructions } });
      if (res.syncSeq) lastSyncSeq = Math.max(lastSyncSeq, res.syncSeq);
      agentsMap.set(res.agent.id, res.agent);
      updateHeader();
      renderList();
      $('agent-sheet-status').textContent = 'Saved and synced.';
    } catch (err) {
      $('agent-sheet-status').textContent = err.message;
    } finally {
      $('agent-save-btn').disabled = false;
    }
  };

  $('agent-start-fresh').onclick = async () => {
    const agent = currentAgent();
    if (!agent) return;
    const btn = $('agent-start-fresh');
    btn.disabled = true;
    $('agent-sheet-status').textContent = 'Starting fresh conversation…';
    try {
      const res = await agentApi('/' + agent.id + '/start-fresh', { method: 'POST', data: {} });
      if (res.syncSeq) lastSyncSeq = Math.max(lastSyncSeq, res.syncSeq);
      agentsMap.set(res.agent.id, res.agent);
      agentSheet.close();
      selectAgent(res.agent.id, res.activeChatId, true);
    } catch (err) {
      $('agent-sheet-status').textContent = err.message;
    } finally {
      btn.disabled = false;
    }
  };

  $('agent-delete').onclick = async () => {
    const agent = currentAgent();
    if (!agent) return;
    const btn = $('agent-delete');
    if (!confirmDeleteArmed) {
      confirmDeleteArmed = true;
      btn.textContent = 'Tap again to delete agent';
      return;
    }
    btn.disabled = true;
    $('agent-sheet-status').textContent = 'Deleting…';
    try {
      const res = await agentApi('/' + agent.id, { method: 'DELETE' });
      if (res.syncSeq) lastSyncSeq = Math.max(lastSyncSeq, res.syncSeq);
      agentsMap.delete(agent.id);
      agentSheet.close();
      selectAgent(null, null, true);
    } catch (err) {
      $('agent-sheet-status').textContent = err.message;
    } finally {
      btn.disabled = false;
      confirmDeleteArmed = false;
      btn.textContent = 'Delete agent';
    }
  };

  $('back-to-active-chat').onclick = () => {
    const agent = currentAgent();
    if (agent) selectAgent(agent.id, agent.activeChatId, true);
  };

  function selectAgent(agentId, chatId = null, moveFocus = false) {
    dictation?.cancel({ revert: false });
    closeSignIn();
    const prevKey = selectedChatId || selectedAgentId;
    if (prevKey !== null) {
      if (input.value || pendingImages.length) {
        drafts.set(prevKey, { value: input.value, retry, images: pendingImages.filter((item) => !item.uploading) });
      } else {
        drafts.delete(prevKey);
      }
    }
    if (selectedAgentId !== agentId || selectedChatId !== chatId) {
      $('chat-sign-in-result').hidden = true;
      unavailableSignIns.clear();
      verifiedLegacySignIns.clear();
    }
    generation++;
    closeStream();
    selectedAgentId = agentId;
    const agent = agentId ? agentsMap.get(agentId) : null;
    selectedChatId = agentId ? chatId || agent?.activeChatId || null : null;
    viewingArchived = Boolean(agent && selectedChatId && agent.activeChatId && selectedChatId !== agent.activeChatId);

    modelRequest++;
    draftProfile = undefined;
    draftProviderTouched = false;
    loadedModelsKey = null;
    catalog = [];
    codexAccounts = [];
    providers = {};
    profilesByProvider = {};
    lastProfiles = [];
    lastProfileLabel = '';
    catalogProfile = undefined;
    $('thread-profile').hidden = true;
    profilePicker.hidden = true;
    storedModel = agent?.model || undefined;
    savedBrowserMode = 'model';
    historyReady = false;
    if (agentId) {
      localStorage.setItem(key, agentId);
      localStorage.removeItem(legacyKey);
    } else {
      localStorage.removeItem(key);
      localStorage.removeItem(legacyKey);
    }
    next = null;
    rows = new Map();
    busyRead = false;
    sending = false;
    working = false;
    workingSource = null;
    workingRequest = undefined;
    pausePosting = undefined;
    pauseRequested = false;
    const nextKey = selectedChatId || selectedAgentId;
    retry = nextKey ? drafts.get(nextKey)?.retry : undefined;
    pendingImages = nextKey && Array.isArray(drafts.get(nextKey)?.images) ? drafts.get(nextKey).images.slice() : [];
    renderAttachments();
    followReply = true;
    input.value = (nextKey ? drafts.get(nextKey)?.value : '') || '';
    $('chat-status').textContent = '';
    queue = [];
    queueHeld = false;
    syncedQueue = { key: null, paused: false, updatedAtMs: 0, items: [] };
    queueExpanded = true;
    queueBusy = false;
    editingQueueId = null;
    editingQueueDraft = '';
    $('chat-queue').hidden = true;
    $('messages').replaceChildren();
    $('more-chats').hidden = true;
    $('older-turns').hidden = true;
    $('chat-empty').hidden = true;
    updateHeader();
    renderPicker();
    if (agentId !== null) {
      void loadModels();
      sizeInput();
    } else {
      renderList();
    }
    if (moveFocus) $('chat-heading').focus();
    void refresh();
  }

  function renderList() {
    const items = [...agentsMap.values()]
      .filter((a) => !a.deleted)
      .sort((a, b) => (b.updatedAt || 0) - (a.updatedAt || 0))
      .map((agent) => {
        const li = document.createElement('li');
        const button = document.createElement('button');
        button.type = 'button';
        const avatar = document.createElement('span');
        avatar.className = 'agent-avatar';
        renderAvatar(avatar, agent);

        const body = document.createElement('span');
        body.className = 'agent-row-body';
        const titleRow = document.createElement('span');
        titleRow.className = 'agent-row-head';
        const title = document.createElement('span');
        title.className = 'row-title';
        title.textContent = agent.name || 'New agent';
        titleRow.append(title);
        if (agent.activeChat?.working) {
          const dot = document.createElement('span');
          dot.className = 'live-dot';
          dot.title = 'Working';
          titleRow.append(dot);
        }
        if ((agent.activeChat?.queuedCount ?? 0) > 0) {
          const qBadge = document.createElement('span');
          qBadge.className = 'queue-pill';
          qBadge.textContent = agent.activeChat.queuedCount + ' queued';
          titleRow.append(qBadge);
        }

        const previewEl = document.createElement('span');
        previewEl.className = 'row-preview';
        if (agent.activeChat?.working) {
          previewEl.textContent = agentWorkingPreview(agent.activeChat);
          if (typeof agent.activeChat.workingStartedAt === 'number' && agent.activeChat.workingStartedAt > 0) {
            previewEl.dataset.liveStartedAt = String(agent.activeChat.workingStartedAt);
          }
        } else if (agent.activeChat?.lastReply) {
          previewEl.textContent = agent.activeChat.lastReply.replace(/\s+/g, ' ').slice(0, 96);
        } else if (agent.activeChat?.lastPrompt) {
          previewEl.textContent = agent.activeChat.lastPrompt.replace(/\s+/g, ' ').slice(0, 96);
        } else if (agent.instructions) {
          previewEl.textContent = agent.instructions.replace(/\s+/g, ' ').slice(0, 96);
        } else {
          previewEl.textContent = 'New agent · ready to chat';
        }

        body.append(titleRow, previewEl);
        button.append(avatar, body, icon('next', 'chevron'));
        button.onclick = () => selectAgent(agent.id, agent.activeChatId, true);
        li.append(button);
        return li;
      });
    $('chat-list').replaceChildren(...items);
    $('chat-empty').hidden = items.length !== 0;
    $('more-chats').hidden = true;
    syncActivityTicker();
  }

  function updateLiveDurationLabels() {
    const now = Date.now();
    const nodes = document.querySelectorAll('[data-live-started-at]');
    for (const node of nodes) {
      const started = Number(node.dataset.liveStartedAt);
      if (Number.isFinite(started) && started > 0) {
        node.textContent = 'Working for ' + formatWorkedFor((now - started) / 1000);
      }
    }
    if (nodes.length === 0 && activityTicker !== null) {
      clearInterval(activityTicker);
      activityTicker = null;
    }
  }

  function syncActivityTicker() {
    const hasLive = !document.hidden && document.querySelector('[data-live-started-at]') !== null;
    if (hasLive && activityTicker === null) {
      activityTicker = window.setInterval(updateLiveDurationLabels, 1000);
    } else if (!hasLive && activityTicker !== null) {
      clearInterval(activityTicker);
      activityTicker = null;
    }
  }

  function buildActivityDisclosure(turn) {
    const items = normalizeActivityItems(turn.activity);
    const isWorking = turn.state === 'working';
    const li = document.createElement('li');
    li.className = 'turn-activity-row';
    li.dataset.turnRequest = turn.request;

    const details = document.createElement('details');
    details.className = 'turn-activity' + (isWorking ? ' is-streaming' : '');
    const manual = activityOpenState.get(turn.request);
    const hasReply = Boolean((turn.reply && turn.reply.trim()) || (streamRequest === turn.request && preview.trim()));
    details.open = manual !== undefined ? manual : (isWorking && !hasReply);
    details.addEventListener('toggle', () => {
      activityOpenState.set(turn.request, details.open);
    });

    const summary = document.createElement('summary');
    const labelSpan = document.createElement('span');
    labelSpan.className = 'turn-activity-label';
    labelSpan.textContent = activityLabel(turn);
    if (isWorking && typeof turn.startedAt === 'number' && turn.startedAt > 0) {
      labelSpan.dataset.liveStartedAt = String(turn.startedAt);
    }
    summary.append(labelSpan);
    if (items.length > 0 || isWorking) {
      summary.append(icon('next', 'turn-activity-chevron'));
    } else {
      details.classList.add('is-static');
    }

    const body = document.createElement('div');
    body.className = 'turn-activity-body';
    if (items.length > 0) {
      for (const item of items) {
        const entry = document.createElement('div');
        entry.className = 'activity-item activity-item-' + item.kind;
        const head = document.createElement('div');
        head.className = 'activity-item-head';
        const title = document.createElement('strong');
        title.textContent = item.title;
        head.append(title);
        if (item.status) {
          const badge = document.createElement('span');
          badge.className = 'activity-item-status is-' + item.status;
          badge.textContent = item.status;
          head.append(badge);
        }
        entry.append(head);
        if (item.body) {
          const text = document.createElement('div');
          text.className = 'activity-item-copy';
          text.textContent = item.body;
          entry.append(text);
        }
        body.append(entry);
      }
    } else if (isWorking) {
      const placeholder = document.createElement('p');
      placeholder.className = 'turn-activity-placeholder';
      placeholder.textContent = 'Preparing response…';
      body.append(placeholder);
    }
    details.append(summary, body);
    li.append(details);
    return li;
  }

  function updateAgentQueuedCount(agentId, count) {
    const agent = agentId ? agentsMap.get(agentId) : null;
    if (agent?.activeChat) {
      agent.activeChat.queuedCount = Math.max(0, Number(count) || 0);
    }
  }

  async function persistSyncedQueue(nextItems, nextPaused) {
    if (!selectedAgentId || !selectedChatId || viewingArchived) return false;
    const targetAgentId = selectedAgentId;
    const targetChatId = selectedChatId;
    queueBusy = true;
    renderQueue();
    controls();
    try {
      const paused = nextItems.length > 0 && Boolean(nextPaused);
      const res = await agentApi('/' + targetAgentId + '/chats/' + targetChatId + '/queue', {
        method: 'POST',
        data: {
          paused,
          items: sanitizeSyncedQueueForWire(nextItems),
        },
      });
      if (res.syncSeq) lastSyncSeq = Math.max(lastSyncSeq, res.syncSeq);
      if (selectedAgentId === targetAgentId && selectedChatId === targetChatId) {
        syncedQueue = res.syncedQueue ?? { key: syncedQueue.key, paused, updatedAtMs: Date.now(), items: nextItems };
        if (editingQueueId && !syncedQueue.items.some((item) => item.id === editingQueueId)) {
          editingQueueId = null;
          editingQueueDraft = '';
        }
      }
      updateAgentQueuedCount(targetAgentId, (res.syncedQueue?.items?.length ?? nextItems.length) + queue.length);
      return true;
    } catch (err) {
      if (selectedAgentId === targetAgentId && selectedChatId === targetChatId) {
        $('chat-status').textContent = err.message || 'Could not update queue.';
      }
      return false;
    } finally {
      queueBusy = false;
      renderQueue();
      controls();
    }
  }

  async function sendQueuedMessageNow(item, { unpauseAfter = false } = {}) {
    if (!item || !selectedAgentId || !selectedChatId || viewingArchived || queueBusy || sending) return;
    if (item.deliveryUncertain) {
      $('chat-status').textContent = 'Review this message before resending — delivery was uncertain.';
      return;
    }
    const targetAgentId = selectedAgentId;
    const targetChatId = selectedChatId;
    const modelToUse = item.model || selectedModel() || undefined;
    if (!modelToUse) {
      $('chat-status').textContent = 'Select a model before sending this queued message.';
      return;
    }
    queueBusy = true;
    sending = true;
    renderQueue();
    controls();
    $('chat-status').textContent = 'Sending queued message…';
    try {
      const isEmptyDraft = isEmptyDraftState();
      const codexProfile = item.codexProfile ?? (!item.model || item.model === selectedModel() ? pickedCodexProfile() : undefined);
      const targetProfile = codexProfile ?? activeModelProfile(modelToUse);
      const payload = {
        prompt: item.text ?? '',
        ...(Array.isArray(item.imageIds) && item.imageIds.length ? { imageIds: item.imageIds } : {}),
        queue: true,
        model: modelToUse,
        ...(codexProfile && { codexProfile }),
        ...(isEmptyDraft && targetProfile ? { profile: targetProfile } : {}),
        browserMode: item.browserMode ?? (!targetProfile || targetProfile === 'primary' ? 'model' : browserPicker.value),
        request: crypto.randomUUID(),
        source: phone ? 'phone' : 'server',
      };
      const result = await agentApi('/' + targetAgentId + '/messages', { method: 'POST', data: payload });
      selectedChatId = result.id;
      followReply = true;
      const sentRequest = result.request || payload.request;
      if (sentRequest && ![...rows.values()].some((r) => r.request === sentRequest)) {
        const seq = rows.size ? Math.max(...rows.keys()) + 1 : 1;
        rows.set(seq, {
          seq,
          request: sentRequest,
          prompt: payload.prompt || '',
          images: Array.isArray(item.images) ? item.images : [],
          reply: null,
          state: 'working',
          pauseRequested: 0,
          error: null,
          requestedModel: payload.model || null,
          model: null,
          source: payload.source || (phone ? 'phone' : 'server'),
          startedAt: Date.now(),
          workedForSeconds: null,
          activity: [],
          actions: [],
        });
      }
      renderTurns(false);
      const remaining = removeQueueItem(syncedQueue.items, item.id) ?? syncedQueue.items;
      const nextPaused = unpauseAfter ? false : syncedQueue.paused;
      const qRes = await agentApi('/' + targetAgentId + '/chats/' + selectedChatId + '/queue', {
        method: 'POST',
        data: {
          paused: remaining.length > 0 && nextPaused,
          items: sanitizeSyncedQueueForWire(remaining),
        },
      });
      if (qRes.syncSeq) lastSyncSeq = Math.max(lastSyncSeq, qRes.syncSeq);
      syncedQueue = qRes.syncedQueue ?? { key: syncedQueue.key, paused: remaining.length > 0 && nextPaused, updatedAtMs: Date.now(), items: remaining };
      updateAgentQueuedCount(targetAgentId, syncedQueue.items.length + queue.length);
      $('chat-status').textContent = 'Queued message sent.';
    } catch (err) {
      if (selectedAgentId === targetAgentId) $('chat-status').textContent = err.message || 'Could not send queued message.';
    } finally {
      sending = false;
      queueBusy = false;
      renderQueue();
      controls();
    }
    await refresh();
    schedule();
  }

  async function removeServerQueuedItem(requestId) {
    if (!selectedAgentId || !selectedChatId || !requestId || queueBusy) return;
    const targetAgentId = selectedAgentId;
    const targetChatId = selectedChatId;
    queueBusy = true;
    renderQueue();
    controls();
    try {
      const res = await agentApi('/' + targetAgentId + '/chats/' + targetChatId + '/prompt-queue/' + requestId, {
        method: 'DELETE',
      });
      if (res.syncSeq) lastSyncSeq = Math.max(lastSyncSeq, res.syncSeq);
      if (selectedAgentId === targetAgentId && selectedChatId === targetChatId) {
        queue = res.queue ?? [];
        queueHeld = Boolean(res.queueHeld);
      }
      updateAgentQueuedCount(targetAgentId, syncedQueue.items.length + queue.length);
    } catch (err) {
      if (selectedAgentId === targetAgentId) $('chat-status').textContent = err.message || 'Could not remove queued message.';
    } finally {
      queueBusy = false;
      renderQueue();
      controls();
    }
  }

  function renderQueue(page) {
    if (page) {
      if (page.queue !== undefined) queue = page.queue ?? [];
      if (page.queueHeld !== undefined) queueHeld = Boolean(page.queueHeld);
      if (page.syncedQueue !== undefined) {
        const sq = page.syncedQueue;
        syncedQueue = {
          key: sq?.key ?? syncedQueue.key,
          paused: Boolean(sq?.paused),
          updatedAtMs: Number(sq?.updatedAtMs ?? 0),
          items: Array.isArray(sq?.items) ? sq.items : [],
        };
      }
    }
    const section = $('chat-queue');
    const total = syncedQueue.items.length + queue.length;
    const visible = selectedAgentId !== null && !viewingArchived && total > 0;
    section.hidden = !visible;
    if (!visible) return;

    section.classList.toggle('is-paused', Boolean(syncedQueue.paused || queueHeld));
    $('queue-heading').textContent = 'Up next';
    $('queue-count').textContent = String(total);

    const disclosure = $('queue-disclosure');
    disclosure.setAttribute('aria-expanded', String(queueExpanded));
    disclosure.setAttribute('aria-label', queueExpanded ? 'Collapse queue' : 'Expand queue');
    disclosure.querySelector('use').setAttribute('href', queueExpanded ? '#i-down' : '#i-up');

    const resumeBtn = $('resume-queue');
    const pauseBtn = $('queue-toggle-pause');
    if (queueHeld && queue.length > 0) {
      resumeBtn.hidden = false;
      resumeBtn.textContent = 'Resume queue';
      resumeBtn.disabled = queueBusy || sending;
      pauseBtn.hidden = true;
    } else if (syncedQueue.items.length > 0 && syncedQueue.paused) {
      resumeBtn.hidden = false;
      resumeBtn.textContent = working ? 'Resume' : 'Start queued';
      resumeBtn.disabled = queueBusy || sending;
      pauseBtn.hidden = true;
    } else if (syncedQueue.items.length > 0 && !syncedQueue.paused) {
      resumeBtn.hidden = true;
      pauseBtn.hidden = false;
      pauseBtn.textContent = 'Pause';
      pauseBtn.disabled = queueBusy || sending;
    } else {
      resumeBtn.hidden = true;
      pauseBtn.hidden = true;
    }

    const banner = $('queue-banner');
    const bannerText = queueBannerMessage({
      items: syncedQueue.items,
      paused: syncedQueue.paused,
      serverQueue: queue,
      queueHeld,
      working,
      workingSource,
    });
    banner.hidden = !bannerText;
    banner.textContent = bannerText;

    const listEl = $('queued-prompts');
    listEl.hidden = !queueExpanded;
    if (!queueExpanded) return;

    const rowsOut = [];
    syncedQueue.items.forEach((item, index) => {
      const li = document.createElement('li');
      li.className = 'queue-row' + (item.status === 'failed' ? ' is-failed' : '');
      li.dataset.queueId = item.id;

      if (editingQueueId === item.id) {
        const editWrap = document.createElement('div');
        editWrap.className = 'queue-edit';
        const ta = document.createElement('textarea');
        ta.className = 'textarea queue-edit-input';
        ta.rows = 2;
        ta.value = editingQueueDraft;
        ta.setAttribute('aria-label', 'Edit queued message');
        ta.oninput = () => {
          editingQueueDraft = ta.value;
          saveBtn.disabled = queueBusy || !normalizeQueuePromptText(editingQueueDraft);
        };
        const actions = document.createElement('div');
        actions.className = 'queue-edit-actions';
        const cancelBtn = document.createElement('button');
        cancelBtn.type = 'button';
        cancelBtn.className = 'btn queue-mini-btn';
        cancelBtn.dataset.variant = 'ghost';
        cancelBtn.textContent = 'Cancel';
        cancelBtn.onclick = () => {
          editingQueueId = null;
          editingQueueDraft = '';
          renderQueue();
        };
        const saveBtn = document.createElement('button');
        saveBtn.type = 'button';
        saveBtn.className = 'btn queue-mini-btn primary';
        saveBtn.dataset.variant = 'primary';
        saveBtn.textContent = 'Save';
        saveBtn.disabled = queueBusy || !normalizeQueuePromptText(editingQueueDraft);
        saveBtn.onclick = async () => {
          try {
            const nextItems = editQueueItem(syncedQueue.items, item.id, editingQueueDraft);
            if (!nextItems) return;
            editingQueueId = null;
            editingQueueDraft = '';
            await persistSyncedQueue(nextItems, syncedQueue.paused);
          } catch (err) {
            $('chat-status').textContent = err.message;
          }
        };
        actions.append(cancelBtn, saveBtn);
        editWrap.append(ta, actions);
        li.append(editWrap);
        rowsOut.push(li);
        return;
      }

      const copy = document.createElement('div');
      copy.className = 'queue-row-copy';
      const textEl = document.createElement('span');
      textEl.className = 'queue-row-text';
      const qImages = Array.isArray(item.images) ? item.images : [];
      textEl.textContent = item.text || (qImages.length === 1 ? '1 image' : `${qImages.length} images`);
      const meta = document.createElement('span');
      meta.className = 'queue-row-status' + (item.status === 'failed' ? ' is-error' : '');
      meta.textContent = queueItemStatusLabel(item);
      copy.append(textEl, meta);
      if (qImages.length) {
        const thumbs = document.createElement('div');
        thumbs.className = 'queue-row-images';
        for (const imgMeta of qImages) {
          const thumb = document.createElement('img');
          thumb.className = 'queue-row-thumb';
          thumb.src = imgMeta.url;
          thumb.alt = imgMeta.filename || 'Attached image';
          thumb.loading = 'lazy';
          thumbs.append(thumb);
        }
        copy.append(thumbs);
      }
      if (item.error) {
        const errEl = document.createElement('span');
        errEl.className = 'queue-row-error';
        errEl.textContent = item.error;
        copy.append(errEl);
      }

      const controlsWrap = document.createElement('div');
      controlsWrap.className = 'queue-row-actions';

      if (!working && !item.deliveryUncertain) {
        const sendBtn = document.createElement('button');
        sendBtn.type = 'button';
        sendBtn.className = 'btn queue-mini-btn';
        sendBtn.dataset.variant = 'outline';
        sendBtn.disabled = queueBusy || sending || (!item.model && !selectedModel());
        sendBtn.setAttribute('aria-label', 'Send queued message now');
        sendBtn.append(icon('play'), document.createTextNode('Send'));
        sendBtn.onclick = () => void sendQueuedMessageNow(item);
        controlsWrap.append(sendBtn);
      }

      const editBtn = document.createElement('button');
      editBtn.type = 'button';
      editBtn.className = 'btn icon-button queue-icon-btn';
      editBtn.dataset.variant = 'ghost';
      editBtn.disabled = queueBusy || sending;
      editBtn.setAttribute('aria-label', 'Edit queued message');
      editBtn.title = 'Edit';
      editBtn.append(icon('edit'));
      editBtn.onclick = () => {
        editingQueueId = item.id;
        editingQueueDraft = item.text;
        renderQueue();
      };

      const upBtn = document.createElement('button');
      upBtn.type = 'button';
      upBtn.className = 'btn icon-button queue-icon-btn';
      upBtn.dataset.variant = 'ghost';
      upBtn.disabled = queueBusy || sending || index === 0;
      upBtn.setAttribute('aria-label', 'Move queued message up');
      upBtn.title = 'Move up';
      upBtn.append(icon('up'));
      upBtn.onclick = () => {
        const nextItems = moveQueueItem(syncedQueue.items, item.id, -1);
        if (nextItems) void persistSyncedQueue(nextItems, syncedQueue.paused);
      };

      const downBtn = document.createElement('button');
      downBtn.type = 'button';
      downBtn.className = 'btn icon-button queue-icon-btn';
      downBtn.dataset.variant = 'ghost';
      downBtn.disabled = queueBusy || sending || index === syncedQueue.items.length - 1;
      downBtn.setAttribute('aria-label', 'Move queued message down');
      downBtn.title = 'Move down';
      downBtn.append(icon('down'));
      downBtn.onclick = () => {
        const nextItems = moveQueueItem(syncedQueue.items, item.id, 1);
        if (nextItems) void persistSyncedQueue(nextItems, syncedQueue.paused);
      };

      const delBtn = document.createElement('button');
      delBtn.type = 'button';
      delBtn.className = 'btn icon-button queue-icon-btn queue-del-btn';
      delBtn.dataset.variant = 'ghost';
      delBtn.disabled = queueBusy || sending;
      delBtn.setAttribute('aria-label', 'Remove queued message');
      delBtn.title = 'Remove';
      delBtn.append(icon('trash'));
      delBtn.onclick = () => {
        const nextItems = removeQueueItem(syncedQueue.items, item.id);
        if (nextItems) void persistSyncedQueue(nextItems, syncedQueue.paused);
      };

      controlsWrap.append(editBtn, upBtn, downBtn, delBtn);
      li.append(copy, controlsWrap);
      rowsOut.push(li);
    });

    for (const item of queue) {
      const li = document.createElement('li');
      li.className = 'queue-row queue-row-server';
      const copy = document.createElement('div');
      copy.className = 'queue-row-copy';
      const textEl = document.createElement('span');
      textEl.className = 'queue-row-text';
      textEl.textContent = item.prompt;
      const meta = document.createElement('span');
      meta.className = 'queue-row-status';
      meta.textContent = 'Queued on server';
      copy.append(textEl, meta);

      const controlsWrap = document.createElement('div');
      controlsWrap.className = 'queue-row-actions';
      const delBtn = document.createElement('button');
      delBtn.type = 'button';
      delBtn.className = 'btn icon-button queue-icon-btn queue-del-btn';
      delBtn.dataset.variant = 'ghost';
      delBtn.disabled = queueBusy || sending;
      delBtn.setAttribute('aria-label', 'Remove server queued message');
      delBtn.title = 'Remove';
      delBtn.append(icon('trash'));
      delBtn.onclick = () => void removeServerQueuedItem(item.request);
      controlsWrap.append(delBtn);
      li.append(copy, controlsWrap);
      rowsOut.push(li);
    }

    listEl.replaceChildren(...rowsOut);
  }

  $('queue-disclosure').onclick = () => {
    queueExpanded = !queueExpanded;
    renderQueue();
  };

  $('queue-toggle-pause').onclick = () => {
    if (syncedQueue.items.length === 0 || queueBusy || sending) return;
    void persistSyncedQueue(syncedQueue.items, !syncedQueue.paused);
  };

  $('resume-queue').onclick = async () => {
    if (queueBusy || sending) return;
    if (queueHeld && queue.length > 0) {
      const chat = selectedChatId, first = queue[0]?.request, button = $('resume-queue');
      if (!chat || !first) return;
      button.disabled = true;
      try {
        await api('/' + chat + '/queue/' + first + '/resume', {});
      } catch (err) {
        if (chat === selectedChatId) $('chat-status').textContent = err.message;
      } finally {
        button.disabled = false;
        if (chat === selectedChatId) requestRefresh();
      }
      return;
    }
    if (syncedQueue.items.length > 0 && syncedQueue.paused) {
      if (working) {
        await persistSyncedQueue(syncedQueue.items, false);
      } else {
        const nextSendable = syncedQueue.items.find((item) => !item.deliveryUncertain);
        if (nextSendable) {
          await sendQueuedMessageNow(nextSendable, { unpauseAfter: true });
        } else {
          $('chat-status').textContent = 'Review uncertain queued messages before sending.';
        }
      }
    }
  };

  function renderTurns(older) {
    const anchor = scroller.scrollHeight - scroller.scrollTop;
    const atEnd = anchor - scroller.clientHeight < 48;
    const jumpToEnd = followReply || atEnd;
    const turns = [...rows.values()].sort((a, b) => a.seq - b.seq);
    const messages = [];
    legacyObserver.disconnect();
    const activeAgent = currentAgent();
    const agentName = activeAgent?.name || '';
    const line = (role, text, modelLabel, images = []) => {
      const li = document.createElement('li'),
        who = document.createElement('strong');
      li.className = role === 'You' ? 'user-message' : 'agent-message';
      if (role === 'Codex' || role === 'Gemini' || role === 'Claude') who.append(createAgentReplyBadge(activeAgent));
      who.append(modelLabel || role);
      li.append(who);
      if (role === 'You' && Array.isArray(images) && images.length > 0) {
        const gallery = document.createElement('ul');
        gallery.className = 'turn-images';
        gallery.setAttribute('aria-label', 'Attached images');
        for (const imgMeta of images) {
          const itemLi = document.createElement('li');
          const btn = document.createElement('button');
          btn.type = 'button';
          btn.className = 'turn-image-btn';
          btn.setAttribute('aria-label', 'View ' + (imgMeta.filename || 'image'));
          const img = document.createElement('img');
          img.className = 'turn-image-thumb';
          img.src = imgMeta.url;
          img.alt = imgMeta.filename || 'Attached image';
          img.loading = 'lazy';
          btn.onclick = () => openImageLightbox(imgMeta.url, imgMeta.filename);
          btn.append(img);
          itemLi.append(btn);
          gallery.append(itemLi);
        }
        li.append(gallery);
      }
      const cleanedText = role === 'You' && Array.isArray(images) && images.length > 0
        ? (text.trim() === '[Image]'
            ? ''
            : text.trim().endsWith('\n[Image]')
              ? text.trim().slice(0, -'\n[Image]'.length).trimEnd()
              : text)
        : text;
      if (role !== 'You' || cleanedText) {
        const content = document.createElement('div');
        if (role === 'You' || role === 'Workspace') content.textContent = cleanedText;
        else renderReply(content, cleanedText);
        li.append(content);
      }
      messages.push(li);
      return li;
    };
    for (const turn of turns) {
      const turnImages = Array.isArray(turn.images) ? turn.images : [];
      if (turn.prompt || turnImages.length > 0) line('You', turn.prompt || '', undefined, turnImages);
      if (shouldShowActivityDisclosure(turn)) {
        messages.push(buildActivityDisclosure(turn));
      }
      const signIns = new Map();
      for (const item of turn.actions || []) {
        const a = item.action;
        const card = document.createElement('li');
        card.className = 'action-card card';
        const title = document.createElement('strong'), details = document.createElement('pre');
        const methodLabel = { menu: 'Open verification options', sms: 'Select text message', send: 'Request verification text' };
        const toolName =
          a.tool === 'browser_choose_method'
            ? methodLabel[a.ref?.split('.')[0]] || 'Choose verification method'
            : a.tool === 'browser_resend_sms'
              ? 'Resend GitHub SMS'
              : a.tool === 'contacts_list'
                ? 'List Apple Contacts'
                : a.tool === 'contacts_get'
                  ? 'Read contact details'
                  : a.tool === 'imessage_send'
                    ? 'Send iMessage'
                    : a.tool === 'imessage_status'
                      ? 'Check iMessage connection'
                      : a.tool === 'dev_terminal'
                        ? 'Dev container'
                        : a.tool === 'deploy_status'
                          ? 'Deploy status'
                          : a.tool === 'macos_terminal'
                            ? 'macOS dev VM'
                            : a.tool === 'macos_status'
                              ? 'macOS dev VM status'
                              : a.tool === 'browser_navigate'
                                ? 'Navigate tab'
                                : a.tool === 'browser_scroll'
                                  ? 'Scroll page'
                                  : a.tool === 'browser_wait'
                                    ? 'Wait for page'
                                    : a.tool === 'browser_close'
                                      ? 'Close tab'
                                      : a.tool.replaceAll('_', ' ');
        title.textContent = toolName + ' · ' + (item.state === 'pending' ? 'Approval needed' : item.state);
        details.textContent =
          a.tool === 'browser_choose_method'
            ? 'Use the original sign-in tab'
            : a.tool === 'terminal' || a.tool === 'dev_terminal' || a.tool === 'macos_terminal'
              ? a.command
              : a.tool === 'deploy_status'
                ? 'Read live t5810-u01 control-plane deploy status'
                : a.tool === 'macos_status'
                  ? 'Check paired macOS dev VM connection and toolchain status'
                : a.tool === 'connections'
                ? 'Read provider connection statuses'
                : a.tool === 'contacts_list'
                  ? (a.query ? 'Search for ' + a.query : 'List contact names') + (a.offset ? ' (from ' + (a.offset + 1) + ')' : '')
                  : a.tool === 'contacts_get'
                    ? 'Read phone numbers and emails for ' + a.name + (a.offset ? ' (from ' + (a.offset + 1) + ')' : '')
                    : a.tool === 'imessage_send'
                      ? 'To: ' + a.recipient + '\n' + a.text
                      : a.tool === 'imessage_status'
                        ? 'Check the paired Mac’s Messages worker'
                        : Object.entries(a)
                            .filter(([k]) => k !== 'tool')
                            .map(([k, v]) => k + ': ' + v)
                            .join('\n') || 'List workspace browser tabs';
        card.append(title, details);
        const selectedAccount = ['browser_choose_account', 'browser_resume_sms', 'browser_resend_sms'].includes(a.tool) && item.state === 'completed';
        const signInBrowserTool = ['browser_read', 'browser_open', 'browser_navigate'].includes(a.tool) && Boolean(a.tab);
        if (selectedAccount || (signInBrowserTool && item.state === 'sign_in_required')) {
          if (!selectedAccount) title.textContent = 'Browser · Sign-in needed';
          signIns.set(JSON.stringify([a.tab, a.url]), { item, card });
        } else if (signInBrowserTool && item.state === 'failed') {
          const button = document.createElement('button'), chat = selectedChatId;
          button.type = 'button';
          button.className = 'btn';
          button.dataset.variant = 'outline';
          button.dataset.signInRoute = signInRoute(chat, turn.request, item.id);
          button.textContent = 'Check for sign-in tab';
          button.onclick = () => openSignIn(chat, turn.request, item.id);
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
          const chat = selectedChatId;
          for (const choice of ['Allow once', 'Deny']) {
            const button = document.createElement('button');
            button.type = 'button';
            button.className = 'btn';
            button.dataset.variant = choice === 'Deny' ? 'outline' : 'primary';
            button.textContent = choice;
            button.onclick = async () => {
              for (const b of buttons.children) b.disabled = true;
              try {
                const response = await fetch('/api/chats/' + chat + '/turns/' + turn.request + '/actions/' + item.id, {
                  method: 'POST',
                  body: new URLSearchParams({ decision: choice === 'Deny' ? 'deny' : 'allow' }),
                });
                if (!response.ok) throw Error((await response.json()).error);
              } catch (err) {
                error.textContent = err.message;
                for (const b of buttons.children) b.disabled = false;
              }
              if (selectedChatId === chat) void refresh();
            };
            buttons.append(button);
          }
          card.append(buttons, error);
        }
        messages.push(card);
      }
      if (turn.pauseRequested && turn.reply) line(sourceName(turn.requestedModel), turn.reply, 'Partial reply');
      if (turn.state === 'paused') line('Workspace', 'Reply paused.');
      if (turn.state === 'completed') {
        const rawModel = turn.model ? turn.model.replace(/^gemini\//, '') : '';
        const label =
          rawModel && turn.requestedModel && turn.requestedModel !== turn.model
            ? rawModel + ' (requested ' + turn.requestedModel + ')'
            : rawModel || agentName || sourceName(turn.model);
        line(sourceName(turn.model), turn.reply ?? '', label);
      }
      if (turn.state === 'working' && !turn.pauseRequested) {
        const text = streamRequest === turn.request ? preview : turn.liveReply || '';
        const live = line(sourceName(turn.requestedModel), text, agentName || sourceName(turn.requestedModel));
        live.id = 'live-reply';
        live.hidden = !text;
      }
      if (turn.error) line('Workspace', turn.error);
      for (const { item, card } of signIns.values()) {
        const chat = selectedChatId, button = document.createElement('button');
        const url = URL.canParse(item.action.url) ? new URL(item.action.url) : null;
        const host = url?.protocol === 'https:' ? url.hostname : '';
        const label = item.state === 'sign_in_required' || item.action.tool === 'browser_resume_sms' ? 'Continue sign-in' : 'Check sign-in';
        button.type = 'button';
        button.className = 'btn';
        button.dataset.variant = 'primary';
        button.dataset.signInRoute = signInRoute(chat, turn.request, item.id);
        if (unavailableSignIns.has(button.dataset.signInRoute)) continue;
        button.textContent = host ? label + ' for ' + host : label;
        button.onclick = () => openSignIn(chat, turn.request, item.id);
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
    const activeWorkingTurn = [...turns].reverse().find((t) => t.state === 'working') ?? null;
    working = Boolean(activeWorkingTurn);
    workingSource = working ? activeWorkingTurn.source || 'server' : null;
    $('messages').replaceChildren(...messages);
    $('older-turns').hidden = !next;
    workingRequest = working ? activeWorkingTurn.request : undefined;
    pauseRequested = Boolean(working && activeWorkingTurn.pauseRequested);
    $('chat-status').textContent = !working
      ? ''
      : pauseRequested
        ? activeWorkingTurn.actions?.at(-1)?.state === 'running'
          ? 'Pausing after the current action…'
          : 'Pausing…'
        : activeWorkingTurn.actions?.at(-1)?.state === 'pending'
          ? 'Waiting for your approval'
          : '';
    syncActivityTicker();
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
    if (busyRead || sending || (older && !next)) return;
    const epoch = generation;
    busyRead = true;
    refreshPending = false;
    try {
      if (!selectedAgentId) {
        const res = await agentApi('?limit=150');
        if (epoch !== generation) return;
        if (res.syncSeq) lastSyncSeq = Math.max(lastSyncSeq, res.syncSeq);
        agentsMap.clear();
        for (const a of res.agents || []) agentsMap.set(a.id, a);
        renderList();
        $('chat-status').textContent = '';
        return;
      }

      if (!selectedChatId) {
        const res = await agentApi('/' + selectedAgentId);
        if (epoch !== generation) return;
        if (res.syncSeq) lastSyncSeq = Math.max(lastSyncSeq, res.syncSeq);
        agentsMap.set(res.agent.id, res.agent);
        selectedChatId = res.agent.activeChatId;
        updateHeader();
      }

      const before = older ? '?before=' + next : '';
      const res = await agentApi('/' + selectedAgentId + '/chats/' + selectedChatId + before);
      if (epoch !== generation) return;
      if (res.syncSeq) lastSyncSeq = Math.max(lastSyncSeq, res.syncSeq);
      if (res.agent) {
        const prevAvatar = agentsMap.get(res.agent.id)?.avatarDataUrl ?? null;
        agentsMap.set(res.agent.id, res.agent);
        viewingArchived = Boolean(res.agent.activeChatId && selectedChatId !== res.agent.activeChatId);
        updateHeader();
        if (prevAvatar !== (res.agent.avatarDataUrl ?? null)) refreshMessageAvatars();
      }
      const page = res.chat;
      const incoming = page.turns || [];
      const oldest = rows.size ? Math.min(...rows.keys()) : Infinity;
      if (!rows.size || older || incoming.some((row) => row.seq <= oldest)) next = page.next;
      else if (incoming.length && !incoming.some((row) => rows.has(row.seq))) {
        rows.clear();
        next = page.next;
      }
      let changed = false;
      for (const row of incoming) {
        for (const [existingSeq, existingRow] of rows.entries()) {
          if (existingRow.request === row.request && existingSeq !== row.seq) {
            rows.delete(existingSeq);
            changed = true;
          }
        }
        const prior = rows.get(row.seq);
        if (
          !prior ||
          prior.request !== row.request ||
          prior.prompt !== row.prompt ||
          prior.state !== row.state ||
          prior.reply !== row.reply ||
          prior.error !== row.error ||
          prior.pauseRequested !== row.pauseRequested ||
          prior.startedAt !== row.startedAt ||
          prior.workedForSeconds !== row.workedForSeconds ||
          JSON.stringify(prior.activity || []) !== JSON.stringify(row.activity || []) ||
          JSON.stringify(prior.actions) !== JSON.stringify(row.actions)
        ) {
          changed = true;
        }
        rows.set(row.seq, row);
      }
      const incomingSynced = page.syncedQueue ?? { key: selectedChatId, paused: false, updatedAtMs: 0, items: [] };
      const queueChanged =
        JSON.stringify(queue) !== JSON.stringify(page.queue ?? []) ||
        queueHeld !== Boolean(page.queueHeld) ||
        JSON.stringify(syncedQueue) !== JSON.stringify(incomingSynced);
      if (queueChanged) {
        renderQueue(page);
        changed = true;
      } else {
        renderQueue();
      }
      if (!older) savedBrowserMode = page.browserMode ?? 'model';
      const latestTurn = incoming.at(-1);
      const currentModel =
        page.model ||
        res.agent?.model ||
        syncedQueue.items.at(-1)?.model ||
        queue.at(-1)?.model ||
        (!older && latestTurn?.state === 'working' ? latestTurn.requestedModel : null);
      if (!historyReady || (!older && storedModel !== currentModel)) {
        storedModel = currentModel;
        historyReady = true;
        renderPicker();
      }
      const desiredModelsKey = isEmptyDraftState()
        ? 'draft:' + (draftProfile || 'auto')
        : selectedChatId
          ? 'chat:' + selectedChatId
          : null;
      if (desiredModelsKey && desiredModelsKey !== loadedModelsKey && !viewingArchived) {
        void loadModels();
      }
      controls();
      if (changed || followReply || !rows.size) renderTurns(older);
      const activeWorking = working && [...rows.values()].find((row) => row.state === 'working');
      if (activeWorking && activeWorking.source !== 'mac') watchReply(activeWorking.request);
      else if (!activeWorking) closeStream();
    } catch (err) {
      if (epoch !== generation) return;
      if (err.status === 404 && selectedAgentId) {
        agentsMap.delete(selectedAgentId);
        selectAgent(null);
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

  // --- Live Agent Sync SSE (real-time Mac <-> Server <-> Phone propagation!) ---
  function handleSyncEnvelope(ev) {
    if (ev.seq) lastSyncSeq = Math.max(lastSyncSeq, ev.seq);
    const { kind, agentId, chatId, request, payload } = ev;

    if (kind === 'agent_upserted' && payload?.agent) {
      const prevAvatar = agentsMap.get(payload.agent.id)?.avatarDataUrl ?? null;
      agentsMap.set(payload.agent.id, payload.agent);
      if (!selectedAgentId) renderList();
      else if (selectedAgentId === payload.agent.id) {
        updateHeader();
        if (!viewingArchived) {
          const scopeKey = selectedChatId || selectedAgentId || '';
          const incomingModel = payload.agent.activeChat?.model || payload.agent.model || undefined;
          const isOwnStaleEcho =
            ev.originClientId === clientId &&
            scopeKey &&
            choices.has(scopeKey) &&
            choices.get(scopeKey) !== incomingModel;
          if (incomingModel && incomingModel !== storedModel && !isOwnStaleEcho) {
            storedModel = incomingModel;
            choices.delete(scopeKey);
            const inferred = inferModelProvider(incomingModel);
            if (isEmptyDraftState() && inferred) {
              providerPicker.value = inferred;
            }
            renderPicker();
          }
          if (
            payload.agent.activeChat?.working === true &&
            !working &&
            (!selectedChatId || payload.agent.activeChat.id === selectedChatId)
          ) {
            requestRefresh();
          }
        }
        if (prevAvatar !== (payload.agent.avatarDataUrl ?? null)) {
          refreshMessageAvatars();
        }
        if (agentSheet.open) {
          renderAgentSheetAvatar(payload.agent);
          renderAgentHistoryList(payload.agent);
        }
      }
      return;
    }

    if (kind === 'agent_deleted' && agentId) {
      agentsMap.delete(agentId);
      if (selectedAgentId === agentId) {
        if (agentSheet.open) agentSheet.close();
        selectAgent(null, null, true);
      } else if (!selectedAgentId) {
        renderList();
      }
      return;
    }

    if (kind === 'agent_started_fresh' && payload?.agent) {
      agentsMap.set(payload.agent.id, payload.agent);
      if (!selectedAgentId) {
        renderList();
      } else if (selectedAgentId === payload.agent.id) {
        if (!viewingArchived && payload.activeChatId && payload.activeChatId !== selectedChatId) {
          selectAgent(payload.agent.id, payload.activeChatId, false);
        } else {
          updateHeader();
          if (agentSheet.open) renderAgentHistoryList(payload.agent);
        }
      }
      return;
    }

    if (kind === 'turn_started' && agentId && chatId) {
      const existingAgent = agentsMap.get(agentId);
      if (existingAgent) {
        existingAgent.updatedAt = payload?.updatedAt || Date.now();
        existingAgent.activeChat = {
          ...(existingAgent.activeChat || { id: chatId }),
          id: chatId,
          working: true,
          workingRequest: request,
          workingSource: payload?.source || 'server',
          workingStartedAt: payload?.startedAt || payload?.updatedAt || Date.now(),
          lastPrompt: payload?.prompt ?? existingAgent.activeChat?.lastPrompt ?? null,
        };
        if (!selectedAgentId) renderList();
      } else {
        requestRefresh();
      }
      if (selectedAgentId === agentId && selectedChatId === chatId) {
        const alreadyEntry = [...rows.entries()].find(([, r]) => r.request === request);
        const seq = payload?.seq || alreadyEntry?.[0] || (rows.size ? Math.max(...rows.keys()) + 1 : 1);
        if (alreadyEntry && alreadyEntry[0] !== seq) rows.delete(alreadyEntry[0]);
        const priorRow = alreadyEntry?.[1];
        rows.set(seq, {
          ...(priorRow || {}),
          seq,
          request,
          prompt: payload?.prompt ?? priorRow?.prompt ?? '',
          images: Array.isArray(payload?.images) ? payload.images : (priorRow?.images || []),
          reply: payload?.reply ?? priorRow?.reply ?? null,
          state: 'working',
          pauseRequested: 0,
          error: null,
          requestedModel: payload?.requestedModel || payload?.model || priorRow?.requestedModel || null,
          model: payload?.model ?? priorRow?.model ?? null,
          source: payload?.source || priorRow?.source || 'server',
          startedAt: payload?.startedAt || priorRow?.startedAt || payload?.updatedAt || Date.now(),
          workedForSeconds: null,
          activity: Array.isArray(payload?.activity) ? payload.activity : (priorRow?.activity || []),
          actions: priorRow?.actions || [],
        });
        streamRequest = request;
        preview = payload?.reply || '';
        followReply = true;
        renderTurns(false);
        if (payload?.source !== 'mac') watchReply(request);
      }
      return;
    }

    if (kind === 'turn_delta' && agentId && chatId) {
      if (selectedAgentId === agentId && selectedChatId === chatId) {
        streamRequest = request;
        if (typeof payload?.text === 'string' && payload.text.length >= preview.length) {
          preview = payload.text;
        } else if (typeof payload?.delta === 'string') {
          preview += payload.delta;
        }
        let stateChanged = false;
        let activityChanged = false;
        const match = [...rows.values()].find((r) => r.request === request);
        if (match) {
          if (match.state !== 'working') {
            match.state = 'working';
            match.error = null;
            match.workedForSeconds = null;
            stateChanged = true;
          }
          if (typeof payload?.startedAt === 'number' && payload.startedAt > 0 && !match.startedAt) {
            match.startedAt = payload.startedAt;
            activityChanged = true;
          }
          if (Array.isArray(payload?.activity)) {
            if (JSON.stringify(match.activity || []) !== JSON.stringify(payload.activity)) {
              match.activity = payload.activity;
              activityChanged = true;
            }
          }
        } else if (request) {
          const seq = rows.size ? Math.max(...rows.keys()) + 1 : 1;
          rows.set(seq, {
            seq,
            request,
            prompt: '',
            images: [],
            reply: preview || null,
            state: 'working',
            pauseRequested: 0,
            error: null,
            requestedModel: null,
            model: null,
            source: payload?.source || 'server',
            startedAt: payload?.startedAt || Date.now(),
            workedForSeconds: null,
            activity: Array.isArray(payload?.activity) ? payload.activity : [],
            actions: [],
          });
          stateChanged = true;
          requestRefresh();
        }
        if (!$('live-reply') || activityChanged || stateChanged) {
          renderTurns(false);
        }
        paint ??= requestAnimationFrame(showPreview);
      }
      return;
    }

    if (kind === 'turn_pause_requested' && agentId && chatId) {
      const existingAgent = agentsMap.get(agentId);
      if (existingAgent?.activeChat?.id === chatId && existingAgent.activeChat.workingRequest === request) {
        existingAgent.activeChat.workingPauseRequested = true;
      }
      if (selectedAgentId === agentId && selectedChatId === chatId) {
        const match = [...rows.values()].find((r) => r.request === request);
        if (match && match.state === 'working') {
          match.pauseRequested = 1;
          if (workingRequest === request) {
            pauseRequested = true;
            $('chat-status').textContent = 'Pausing…';
          }
          controls();
        }
      }
      return;
    }

    if (kind === 'turn_settled' && agentId && chatId) {
      const existingAgent = agentsMap.get(agentId);
      if (existingAgent) {
        existingAgent.updatedAt = payload?.updatedAt || Date.now();
        if (existingAgent.activeChat?.id === chatId) {
          existingAgent.activeChat.working = false;
          existingAgent.activeChat.workingRequest = null;
          existingAgent.activeChat.workingSource = null;
          existingAgent.activeChat.workingStartedAt = null;
          if (payload?.reply) existingAgent.activeChat.lastReply = payload.reply;
          if (payload?.prompt) existingAgent.activeChat.lastPrompt = payload.prompt;
        }
        if (!selectedAgentId) renderList();
      }
      if (selectedAgentId === agentId && selectedChatId === chatId) {
        const matchEntry = [...rows.entries()].find(([, r]) => r.request === request);
        const seq = payload?.seq || matchEntry?.[0] || (rows.size ? Math.max(...rows.keys()) + 1 : 1);
        if (matchEntry && matchEntry[0] !== seq) rows.delete(matchEntry[0]);
        rows.set(seq, {
          ...(matchEntry?.[1] || {}),
          seq,
          request,
          prompt: payload?.prompt ?? matchEntry?.[1]?.prompt ?? '',
          images: Array.isArray(payload?.images) ? payload.images : (matchEntry?.[1]?.images || []),
          reply: payload?.reply ?? null,
          error: payload?.error ?? null,
          state: payload?.state || 'completed',
          model: payload?.model ?? null,
          requestedModel: payload?.requestedModel ?? matchEntry?.[1]?.requestedModel ?? null,
          source: payload?.source || 'server',
          startedAt: payload?.startedAt ?? matchEntry?.[1]?.startedAt ?? null,
          workedForSeconds:
            typeof payload?.workedForSeconds === 'number'
              ? payload.workedForSeconds
              : matchEntry?.[1]?.workedForSeconds ?? null,
          activity: Array.isArray(payload?.activity) ? payload.activity : (matchEntry?.[1]?.activity || []),
          actions: matchEntry?.[1]?.actions || [],
        });
        if (streamRequest === request) closeStream();
        followReply = true;
        renderTurns(false);
        requestRefresh();
      }
      return;
    }

    if (kind === 'queue_updated' && payload) {
      if (agentId && typeof payload.queuedCount === 'number') {
        updateAgentQueuedCount(agentId, payload.queuedCount);
        if (!selectedAgentId) renderList();
      }
      const matchesSelected =
        selectedAgentId === agentId &&
        (selectedChatId === chatId || (payload.queueKey && selectedChatId === payload.queueKey));
      if (matchesSelected) {
        syncedQueue = {
          key: payload.queueKey ?? syncedQueue.key,
          paused: Boolean(payload.paused),
          updatedAtMs: Number(payload.updatedAtMs ?? Date.now()),
          items: Array.isArray(payload.items) ? payload.items : [],
        };
        if (Array.isArray(payload.serverQueue)) queue = payload.serverQueue;
        if (typeof payload.queueHeld === 'boolean') queueHeld = payload.queueHeld;
        if (editingQueueId && !syncedQueue.items.some((item) => item.id === editingQueueId)) {
          editingQueueId = null;
          editingQueueDraft = '';
        }
        renderQueue();
        controls();
      }
      return;
    }

    if (kind === 'chat_updated') {
      if (selectedAgentId === agentId && selectedChatId === chatId && payload?.reordered) {
        rows.clear();
        next = undefined;
      }
      if (!selectedAgentId || (selectedAgentId === agentId && selectedChatId === chatId)) {
        requestRefresh();
      }
    }
  }

  function closeAgentSync() {
    clearTimeout(syncReconnectTimer);
    syncReconnectTimer = null;
    syncSource?.close();
    syncSource = null;
  }

  function connectAgentSync() {
    if (document.hidden || syncSource) return;
    const qs = lastSyncSeq > 0 ? '?since=' + lastSyncSeq : '';
    const es = new EventSource('/api/agents/events' + qs);
    syncSource = es;
    es.addEventListener('ready', (e) => {
      if (syncSource !== es) return;
      try {
        const data = JSON.parse(e.data);
        if (data.syncSeq) lastSyncSeq = Math.max(lastSyncSeq, data.syncSeq);
      } catch {}
    });
    es.addEventListener('resync', () => {
      if (syncSource !== es) return;
      requestRefresh();
    });
    es.addEventListener('sync', (e) => {
      if (syncSource !== es) return;
      try {
        handleSyncEnvelope(JSON.parse(e.data));
      } catch {}
    });
    es.onerror = () => {
      if (syncSource !== es) return;
      es.close();
      syncSource = null;
      if (!document.hidden) {
        clearTimeout(syncReconnectTimer);
        syncReconnectTimer = setTimeout(() => {
          connectAgentSync();
          requestRefresh();
        }, 3000);
      }
    };
  }

  $('first-chat').onclick = $('new-chat').onclick = openNewAgentDialog;
  $('all-chats').onclick = () => selectAgent(null, null, true);
  $('older-turns').onclick = () => refresh(true);

  function openDialogForBack() {
    for (const id of ['image-lightbox', 'chat-sign-in', 'agent-sheet', 'new-agent-dialog']) {
      const dialog = $(id);
      if (dialog?.open) return dialog;
    }
    return null;
  }

  function canEdgeNavigateBack() {
    if (openDialogForBack()) return true;
    const connectionsSection = $('connections');
    const backSettings = $('back-settings');
    if (connectionsSection && !connectionsSection.hidden && backSettings && !backSettings.hidden && !backSettings.disabled) {
      return true;
    }
    const chatsSection = $('chats');
    const backBtn = $('all-chats');
    return Boolean(chatsSection && !chatsSection.hidden && backBtn && !backBtn.hidden && !backBtn.disabled);
  }

  const edgeSwipeBack = createEdgeSwipeBackController({
    root: document,
    getTarget: () => {
      const dialog = openDialogForBack();
      if (dialog) return dialog;
      const connectionsSection = $('connections');
      if (connectionsSection && !connectionsSection.hidden) return connectionsSection;
      return $('chats');
    },
    canGoBack: canEdgeNavigateBack,
    onBack: () => {
      const dialog = openDialogForBack();
      if (dialog) {
        if (dialog === signInDialog) closeSignIn();
        else dialog.close();
        return;
      }
      const connectionsSection = $('connections');
      const backSettings = $('back-settings');
      if (connectionsSection && !connectionsSection.hidden && backSettings && !backSettings.hidden && !backSettings.disabled) {
        backSettings.click();
        return;
      }
      const backBtn = $('all-chats');
      if (backBtn && !backBtn.hidden && !backBtn.disabled) {
        backBtn.click();
      }
    },
  });
  window.__kolmogorEdgeBack = () => edgeSwipeBack.triggerFromNative();
  dictation = createMobileDictationController({
    input,
    micButton: $('chat-mic'),
    bar: $('dictation-bar'),
    meter: $('dictation-meter'),
    timerEl: $('dictation-timer'),
    labelEl: $('dictation-label'),
    cancelButton: $('dictation-cancel'),
    onInputChanged: () => {
      sizeInput();
      controls();
    },
    onStateChanged: () => {
      controls();
    },
  });
  input.oninput = () => {
    dictation?.observeManualInput(input.value);
    sizeInput();
    controls();
  };

  sendButton.addEventListener('click', async (event) => {
    if (sendButton.type !== 'button') return;
    event.preventDefault();
    const agent = selectedAgentId, chat = selectedChatId, request = workingRequest;
    if (!chat || !request || sendButton.disabled) return;
    pausePosting = request;
    controls();
    try {
      if (agent) {
        await agentApi('/' + agent + '/chats/' + chat + '/turns/' + request + '/pause', { method: 'POST', data: {} });
      } else {
        await api('/' + chat + '/turns/' + request + '/pause', {});
      }
      if (selectedChatId === chat && workingRequest === request) {
        pauseRequested = true;
        const match = [...rows.values()].find((r) => r.request === request);
        if (match) match.pauseRequested = 1;
        $('chat-status').textContent = 'Pausing…';
        requestRefresh();
      }
    } catch (err) {
      if (selectedChatId === chat && workingRequest === request) $('chat-status').textContent = err.message;
    } finally {
      if (pausePosting === request) pausePosting = undefined;
      controls();
    }
  });

  $('chat-form').onsubmit = async (event) => {
    event.preventDefault();
    const prompt = $('chat-input').value;
    const attached = pendingImages.filter((item) => item.id && !item.uploading);
    const imageIds = attached.map((item) => item.id);
    if (sendButton.type !== 'submit' || sendButton.disabled || (!prompt.trim() && !imageIds.length) || !selectedAgentId || viewingArchived) return;

    // Whenever a reply is running (Mac or server/phone) or this chat already has queued items,
    // append directly to the single server-synced queue so Mobile and Desktop share one queue.
    const queueToSynced = Boolean(selectedChatId) && (working || syncedQueue.items.length > 0 || queue.length > 0);
    if (queueToSynced) {
      try {
        const nextItems = appendQueueItem(syncedQueue.items, prompt, {
          model: selectedModel() || null,
          codexProfile: pickedCodexProfile(),
          browserMode: browserPicker.value,
          imageIds,
          images: attached.map(({ id, url, filename, mimeType }) => ({ id, url, filename, mimeType })),
        });
        const nextPaused = syncedQueue.items.length > 0 ? syncedQueue.paused : false;
        const ok = await persistSyncedQueue(nextItems, nextPaused);
        if (ok) {
          const prevKey = selectedChatId || selectedAgentId;
          drafts.delete(prevKey);
          pendingImages = [];
          renderAttachments();
          input.value = '';
          sizeInput();
          queueExpanded = true;
          renderQueue();
          $('chat-status').textContent = 'Added to queue.';
        }
      } catch (err) {
        $('chat-status').textContent = err.message || 'Could not queue message.';
      }
      return;
    }

    const retryKey = JSON.stringify([prompt, imageIds]);
    if (!retry || retry._key !== retryKey) {
      const isEmptyDraft = isEmptyDraftState();
      const targetProfile = activeModelProfile(selectedModel());
      retry = {
        _key: retryKey,
        prompt,
        ...(imageIds.length ? { imageIds } : {}),
        queue: true,
        model: selectedModel(),
        ...(pickedCodexProfile() && { codexProfile: pickedCodexProfile() }),
        ...(isEmptyDraft && targetProfile ? { profile: targetProfile } : {}),
        browserMode: !targetProfile || targetProfile === 'primary' ? 'model' : browserPicker.value,
        request: crypto.randomUUID(),
        source: phone ? 'phone' : 'server',
      };
    }
    const targetAgentId = selectedAgentId;
    generation++;
    busyRead = false;
    sending = true;
    controls();
    $('chat-status').textContent = 'Sending…';
    try {
      const { _key, ...wirePayload } = retry;
      const sentImages = attached.map(({ id, url, filename, mimeType }) => ({ id, url, filename, mimeType }));
      const result = await agentApi('/' + targetAgentId + '/messages', { method: 'POST', data: wirePayload });
      const prevKey = selectedChatId || targetAgentId;
      drafts.delete(prevKey);
      savedBrowserMode = retry.browserMode;
      browserChoices.delete(prevKey);
      choices.delete(prevKey);
      storedModel = retry.model;
      followReply = true;
      selectedChatId = result.id;
      draftProfile = undefined;
      profilePicker.hidden = true;
      $('thread-profile').hidden = profilePicker.options.length < 2;
      retry = undefined;
      pendingImages = [];
      renderAttachments();
      input.value = '';
      sizeInput();
      const sentRequest = result.request || wirePayload.request;
      if (sentRequest && ![...rows.values()].some((r) => r.request === sentRequest)) {
        const seq = rows.size ? Math.max(...rows.keys()) + 1 : 1;
        rows.set(seq, {
          seq,
          request: sentRequest,
          prompt: wirePayload.prompt || '',
          images: sentImages,
          reply: null,
          state: 'working',
          pauseRequested: 0,
          error: null,
          requestedModel: wirePayload.model || null,
          model: null,
          source: wirePayload.source || (phone ? 'phone' : 'server'),
          startedAt: Date.now(),
          workedForSeconds: null,
          activity: [],
          actions: [],
        });
      }
      renderTurns(false);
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

  // Boot: restore selected agent (or show Agents list) and open live SSE sync
  const savedAgent = localStorage.getItem(key) || localStorage.getItem(legacyKey);
  selectAgent(savedAgent && /^[0-9a-f-]{36}$/.test(savedAgent) ? savedAgent : null);
  connectAgentSync();

  async function poll() {
    refreshAccountBalances();
    void usage?.refresh();
    if (!document.hidden && (!syncSource || syncSource.readyState !== EventSource.OPEN) && source?.readyState !== EventSource.OPEN) {
      await refresh();
    }
    schedule();
  }
  function schedule() {
    clearTimeout(timer);
    timer = window.setTimeout(poll, working || (queue.length && !queueHeld) ? 2000 : 12000);
  }
  schedule();
  document.addEventListener('visibilitychange', () => {
    if (document.hidden) {
      dictation?.cancel({ revert: false });
      closeStream();
      closeAgentSync();
      syncActivityTicker();
    } else {
      refreshAccountBalances();
      void usage?.refresh();
      connectAgentSync();
      void refresh();
      syncActivityTicker();
    }
  });
  window.addEventListener('pagehide', () => {
    dictation?.cancel({ revert: false });
    closeSignIn();
    clearTimeout(timer);
    closeStream();
    closeAgentSync();
    if (activityTicker !== null) {
      clearInterval(activityTicker);
      activityTicker = null;
    }
  });
  window.addEventListener('pageshow', (event) => {
    if (event.persisted) {
      connectAgentSync();
      void refresh();
      schedule();
    }
  });
}
