// Shared source copied into each standalone private-world provider adapter.
// Model names come only from the provider's associated picker, never messages.
// This private-world notification carries no page content and grants no authority.
function websiteModelDiagnosticPhase(phase) {
  try {
    const phases = ['adapter_entry', 'model_proof', 'model_wait', 'model_wait_initial_disabled', 'model_wait_done', 'first_user_hash',
      'first_user_expand', 'first_user_expand_wait', 'page_action', 'final_model_guard'];
    if (typeof input !== 'object' || input === null || !phases.includes(phase)
      || !/^[a-f0-9-]{36}$/i.test(input.ownerToken || '') || !/^[a-f0-9-]{36}$/i.test(input.operationID || '')
      || window !== window.top) return;
    window.webkit?.messageHandlers?.computaModelDiagnostic?.postMessage({
      ownerToken: input.ownerToken, operationID: input.operationID, phase });
  } catch { /* An unavailable diagnostic channel must not change adapter behavior. */ }
}
websiteModelDiagnosticPhase('adapter_entry');
function websiteModelNormalize(value) {
  return typeof value === 'string' ? value.normalize('NFC').replace(/\s+/g, ' ').trim() : '';
}
function websiteModelChoiceValid(choice) {
  return !!choice && !Array.isArray(choice) && typeof choice === 'object'
    && Object.keys(choice).length === 2 && typeof choice.key === 'string' && typeof choice.label === 'string'
    && choice.key.length > 0 && choice.key.length <= 160 && choice.label.length > 0 && choice.label.length <= 120
    && websiteModelNormalize(choice.key) === choice.key && websiteModelNormalize(choice.label) === choice.label;
}
function websiteModelChoiceEqual(left, right) {
  return websiteModelChoiceValid(left) && websiteModelChoiceValid(right)
    && left.key === right.key && left.label === right.label;
}
function websiteChatClaimInvocation(request) {
  if (request?.provider !== 'chatgpt' || typeof window !== 'object' || window !== window.top
    || location.origin !== 'https://chatgpt.com' || document.URL !== request.expectedURL
    || typeof request.ownerToken !== 'string' || !request.ownerToken
    || globalThis.__computaModelOwner !== request.ownerToken
      && !(globalThis.__computaModelOwner === undefined && request.bindOwner === true)) return null;
  // A native timeout cannot cancel JavaScript already queued in WebContent.
  // Claim at adapter entry, before any async hash/read, so a replacement can
  // revoke an older reader's proof and popup cleanup within the same document.
  const lease = { owner: request.ownerToken, document };
  globalThis.__computaChatActiveInvocation = lease;
  return lease;
}
const websiteChatInvocationLease = websiteChatClaimInvocation(input);
// Chat exposes power presets; the concrete plain GPT family is an independently
// observed automatic-selection policy, never another advertised model choice.
const websiteChatPowers = Object.freeze([
  Object.freeze({ key: 'instant', label: 'Instant' }),
  Object.freeze({ key: 'medium', label: 'Medium' }),
  Object.freeze({ key: 'high', label: 'High' }),
  Object.freeze({ key: 'extra-high', label: 'Extra High' }),
  Object.freeze({ key: 'pro', label: 'Pro' }),
]);
function websiteChatFamilyVersion(label) {
  if (typeof label !== 'string' || label.length > 128
    || !/^GPT-[1-9][0-9]*(?:\.(?:0|[1-9][0-9]*))*$/.test(label)) return null;
  const components = label.slice(4).split('.');
  while (components.length > 1 && components.at(-1) === '0') components.pop();
  return components;
}
function websiteChatCompareVersions(left, right) {
  for (let index = 0; index < Math.max(left.length, right.length); index++) {
    const a = left[index] || '0', b = right[index] || '0';
    if (a.length !== b.length) return a.length > b.length ? 1 : -1;
    if (a !== b) return a > b ? 1 : -1;
  }
  return 0;
}
function websiteChatNewestFamily(offered) {
  if (!Array.isArray(offered) || offered.length < 1 || offered.length > 32) return null;
  const versions = offered.map(websiteChatFamilyVersion);
  if (versions.some(version => !version)) return null;
  let newest = 0;
  for (let index = 0; index < versions.length; index++) {
    for (let preceding = 0; preceding < index; preceding++)
      if (websiteChatCompareVersions(versions[index], versions[preceding]) === 0) return null;
    if (websiteChatCompareVersions(versions[index], versions[newest]) > 0) newest = index;
  }
  return { key: offered[newest], label: offered[newest] };
}
function websiteChatPowerValid(power) {
  return !!power && !Array.isArray(power) && typeof power === 'object'
    && Object.keys(power).length === 2 && Object.hasOwn(power, 'key') && Object.hasOwn(power, 'label')
    && websiteChatPowers.some(known => known.key === power.key && known.label === power.label);
}
function websiteChatFamilyValid(family) {
  return !!family && !Array.isArray(family) && typeof family === 'object'
    && Object.keys(family).length === 2 && Object.hasOwn(family, 'key') && Object.hasOwn(family, 'label')
    && family.key === family.label && websiteChatFamilyVersion(family.label) !== null;
}
function websiteChatPresetChoice(family, power) {
  if (!websiteChatFamilyValid(family) || !websiteChatPowerValid(power)) return null;
  const choice = { key: 'chat/latest/' + power.key,
    label: power.key === 'pro' ? family.label + ' ' + power.label : power.label };
  return websiteModelChoiceValid(choice) ? choice : null;
}
function websiteChatPresetIntentValid(choice) {
  if (!websiteModelChoiceValid(choice)) return false;
  const power = websiteChatPowers.find(power => choice.key === 'chat/latest/' + power.key);
  return !!power && (choice.label === power.label || power.key === 'pro'
    && choice.label.endsWith(' Pro') && websiteChatFamilyVersion(choice.label.slice(0, -4)) !== null);
}
function websiteChatSelectionEvidence(family, power, offered, intent = null) {
  const newest = websiteChatNewestFamily(offered);
  let selected = websiteChatPresetChoice(family, power);
  if (!selected || !newest || newest.key !== family.key) return null;
  if (intent != null) {
    if (!websiteChatPresetIntentValid(intent) || intent.key !== selected.key
      || intent.label !== selected.label && !(power.key === 'pro' && intent.label === power.label)) return null;
    selected = { key: intent.key, label: intent.label };
  }
  return { selected, verification: 'website_selection', source: 'selected_model_indicator',
    chatSelection: { family: { key: family.key, label: family.label },
      power: { key: power.key, label: power.label },
      automaticFamily: { policy: 'highest_offered_plain_gpt', offered: [...offered] } } };
}
function websiteChatResolvedSelectionEqual(left, right) {
  return websiteChatFamilyValid(left?.family) && websiteChatFamilyValid(right?.family)
    && websiteChatPowerValid(left?.power) && websiteChatPowerValid(right?.power)
    && left.family.key === right.family.key && left.family.label === right.family.label
    && left.power.key === right.power.key && left.power.label === right.power.label;
}
function websiteChatHeaderPresentation(value, negativeCompact = false) {
  if (typeof value !== 'string' || value.length > 128) return { kind: 'unknown', power: null };
  const normalized = websiteModelNormalize(value);
  const canonical = websiteChatPowers.find(power => power.label === normalized);
  if (canonical) return { kind: 'canonical', power: canonical };
  // The Chat picker also renders "6.2 Medium". Its version is a constraint on
  // the checked family, never a substitute for reading the numbered radio.
  const versioned = /^(?:(Thinking effort)( ?))?([0-9.]+) (.+)$/.exec(normalized);
  const joined = versioned?.[1] && !versioned[2];
  if (versioned && (!joined || negativeCompact) && websiteChatFamilyVersion('GPT-' + versioned[3])) {
    const power = websiteChatPowers.find(item => item.label === versioned[4]);
    if (power) return { kind: joined ? 'versioned_power_compact' : 'versioned_power', family: 'GPT-' + versioned[3], power };
  }
  const composite = websiteChatPowers.find(power => 'Thinking effort ' + power.label === normalized);
  if (composite) return { kind: 'generic_power', power: composite };
  // Historical textContent reconstruction can lose rendered block separators.
  // This exact compact grammar is negative evidence only, never model proof.
  const compact = negativeCompact && websiteChatPowers.find(power => 'Thinking effort' + power.label === normalized);
  if (compact) return { kind: 'generic_power_compact', power: compact };
  return { kind: normalized === '' ? 'empty' : normalized === 'Thinking effort' ? 'generic' : 'unknown', power: null };
}
function websiteChatHeaderTextShape(value) {
  const present = typeof value === 'string';
  const normalized = present && value.length <= 512 ? websiteModelNormalize(value) : null;
  const ordinal = present && value.length <= 128
    ? websiteChatPowers.findIndex(power => power.label === normalized) : -1;
  const presentation = websiteChatHeaderPresentation(value);
  return { present, length: present ? Math.min(value.length, 513) : 0,
    normalizedLength: normalized === null ? null : Math.min(normalized.length, 512),
    empty: normalized === '', over128: present && value.length > 128,
    canonicalOrdinal: ordinal < 0 ? null : ordinal, generic: normalized === 'Thinking effort',
    presentation: presentation.kind,
    powerOrdinal: presentation.power ? websiteChatPowers.findIndex(power => power.key === presentation.power.key) : null };
}
// Generic chrome carries no model value. This predicate supplies only negative
// continuity after a full associated-menu proof on this exact owned header.
function websiteChatClosedHeaderMatches(state, power, pin = globalThis.__computaChatPresetPin) {
  if (!state.closedPresentation || !websiteChatPowerValid(power)) return false;
  if (state.headerFamily && state.headerFamily !== pin?.selection?.family?.key) return false;
  if (state.headerPower) return state.headerPower.key === power.key;
  return state.headerPresentation && pin?.genericHeaderVerified === state.trigger
    && pin.headerTrigger === state.trigger && pin.owner === globalThis.__computaModelOwner
    && pin.document === document && pin.invalidated !== true && pin.selection?.power?.key === power.key;
}
// The optional predecessor is private to one fresh Power-step rendering wait.
// Established selections always pass only their single pinned expected power.
function websiteChatHeaderMutationMismatch(records, trigger, expected, diagnostic = null, previous = null, family = null) {
  if (!trigger || !expected) return false;
  const fail = (stage, rule) => {
    if (diagnostic && diagnostic.rule == null) { diagnostic.stage = stage; diagnostic.rule = rule; }
    return true;
  };
  const different = value => {
    const caption = websiteChatHeaderPresentation(value, true);
    return !!(caption.family && family && caption.family !== family)
      || !!caption.power && caption.power.key !== expected.key && caption.power.key !== previous?.key;
  };
  if (different(trigger.innerText)) return fail('current', 'current_power');
  // Current ancestry loses an attached header child that changed and detached
  // before delivery. Undo structural records, then replay their exact lineage.
  // The bounded reconstruction supplies only negative drift evidence.
  if (records.length > 512) return fail('records', 'record_limit');
  const parents = new Map(), children = new Map(), text = new Map(), afterText = new Map();
  const parent = node => parents.has(node) ? parents.get(node) : node?.parentNode || node?.parentElement || null;
  const bounded = value => typeof value === 'string' && value.length <= 128 ? value : null;
  for (const record of records) if (record.type === 'childList') {
    const nodes = [...(record.addedNodes || []), ...(record.removedNodes || [])];
    if (nodes.length > 128) return fail('records', 'child_nodes_limit');
    const candidates = children.get(record.target) || new Set();
    for (const node of nodes) candidates.add(node);
    children.set(record.target, candidates);
  }
  for (let index = records.length - 1; index >= 0; index--) {
    const record = records[index];
    if (record.type === 'childList') {
      for (const node of record.addedNodes || []) if (parent(node) === record.target) parents.set(node, null);
      for (const node of record.removedNodes || []) parents.set(node, record.target);
    } else if (record.type === 'characterData') {
      afterText.set(record, text.has(record.target) ? text.get(record.target) : bounded(record.target?.textContent));
      text.set(record.target, bounded(record.oldValue));
    }
    if (parents.size + text.size > 4_096) return fail('reconstruction', 'reconstruction_limit');
  }
  const suppressed = node => node === trigger && node.nodeType === 1
    && (node.getAttribute('aria-hidden') === 'true' || node.getAttribute('inert') !== null);
  const headerTarget = node => {
    for (let depth = 0; node && depth < 64; depth++, node = parent(node)) {
      if (suppressed(node)) return false;
      if (node === trigger) return true;
    }
    return node ? null : false;
  };
  let textFailure = null;
  const rejectText = rule => { textFailure ||= rule; return null; };
  const textAt = (node, budget = { nodes: 128, depth: 0 }) => {
    if (!node) return rejectText('node_missing');
    if (--budget.nodes < 0) return rejectText('node_limit');
    if (budget.depth > 32) return rejectText('depth_limit');
    if (node.nodeType === 3) {
      const value = text.has(node) ? text.get(node) : bounded(node.textContent);
      return value === null ? rejectText('text_limit') : value;
    }
    // AX suppression below the header does not hide rendered innerText. These
    // bounded records can only reject a pin, including after a node detaches.
    if (node.nodeType !== 1 || suppressed(node)) return '';
    const current = [...(node.childNodes || [])];
    if (current.length > 128) return rejectText('children_limit');
    const candidates = new Set([...current, ...(children.get(node) || [])]);
    if (candidates.size > 128) return rejectText('candidate_limit');
    let value = '';
    budget.depth++;
    for (const child of candidates) if (parent(child) === node) {
      const part = textAt(child, budget);
      if (part === null || value.length + part.length > 128) {
        budget.depth--; return part === null ? null : rejectText('aggregate_limit');
      }
      value += part;
    }
    budget.depth--;
    return value;
  };
  for (const record of records) {
    if (record.type === 'characterData') {
      const owned = headerTarget(record.target);
      if (owned === null) return fail('character_data', 'ancestry_limit');
      if (owned) {
        if (bounded(record.oldValue) === null) return fail('character_data', 'old_text_limit');
        if (afterText.get(record) === null) return fail('character_data', 'new_text_limit');
        if (different(record.oldValue)) return fail('character_data', 'old_power');
        if (different(afterText.get(record))) return fail('character_data', 'new_power');
      }
      text.set(record.target, afterText.get(record));
    } else if (record.type === 'childList') {
      for (const node of record.removedNodes || []) {
        const owned = headerTarget(node), value = owned ? textAt(node) : '';
        if (owned === null) return fail('removed', 'ancestry_limit');
        if (owned && value === null) return fail('removed', textFailure);
        if (owned && different(value)) return fail('removed', 'power');
        if (parent(node) === record.target) parents.set(node, null);
      }
      for (const node of record.addedNodes || []) {
        parents.set(node, record.target);
        const owned = headerTarget(node), value = owned ? textAt(node) : '';
        if (owned === null) return fail('added', 'ancestry_limit');
        if (owned && value === null) return fail('added', textFailure);
        if (owned && different(value)) return fail('added', 'power');
      }
    }
  }
  return false;
}
function websiteChatInvalidatePin(pin, reason, facts = null, source = 'unknown') {
  pin.invalidated = true;
  // Preserve the first finite cause. This records negative evidence only;
  // it cannot revive a selection or change any model/ownership guard.
  if (!pin.invalidationReason && ['header_replaced', 'header_mutation', 'semantic_mutation'].includes(reason)) {
    pin.invalidationReason = reason;
    pin.invalidationFacts = facts;
    pin.invalidationSource = ['header_tracking', 'pinned_header', 'remount_header', 'remount_context', 'provisional_header',
      'provisional_context', 'semantic_observer', 'deferred_model'].includes(source) ? source : 'unknown';
  }
}
function websiteChatTrackPinnedHeader(pin, trigger) {
  if (!pin || pin.owner !== globalThis.__computaModelOwner || pin.document !== document) return;
  if (pin.headerTrigger && pin.headerTrigger !== trigger) {
    websiteChatInvalidatePin(pin, 'header_replaced', { stage: 'header_tracking', rule: 'trigger_identity' }, 'header_tracking'); return;
  }
  pin.headerTrigger = trigger;
  if (pin.headerObserver) return;
  pin.headerObserver = new MutationObserver(records => websiteChatObservePinnedHeader(pin, trigger, records));
  pin.headerObserver.observe(trigger, { subtree: true, childList: true, characterData: true,
    characterDataOldValue: true });
}
function websiteChatObservePinnedHeader(pin, trigger, records) {
  if (globalThis.__computaChatPresetPin !== pin || pin.owner !== globalThis.__computaModelOwner
    || pin.document !== document || window !== window.top || location.origin !== 'https://chatgpt.com') return;
  const diagnostic = {};
  if (websiteChatHeaderMutationMismatch(records, trigger, pin.selection.power, diagnostic, null, pin.selection.family.key))
    websiteChatInvalidatePin(pin, 'header_mutation', Object.freeze(diagnostic), 'pinned_header');
}
function websiteChatDrainPinnedMutations(pin) {
  // Only private model observers are drained. The shared notification observer
  // also owns product-mode evidence and must retain all of its pending records.
  if (pin?.headerTrigger) websiteChatObservePinnedHeader(pin, pin.headerTrigger, pin.headerObserver?.takeRecords?.() || []);
  if (pin) websiteChatObservePinnedMutations(pin.semanticObserver?.takeRecords?.() || [], pin);
}
function websiteChatTrackPinnedControls(pin, state) {
  if (!pin || pin.owner !== globalThis.__computaModelOwner || pin.document !== document
    || !websiteChatFamilyValid(pin.selection?.family) || !websiteChatPowerValid(pin.selection?.power)) return;
  pin.controls = pin.controls || new WeakMap();
  if (!pin.semanticObserver) {
    pin.semanticObserver = new MutationObserver(records => websiteChatObservePinnedMutations(records, pin));
    pin.semanticObserver.observe(document.documentElement || document, { subtree: true,
      attributes: true, attributeOldValue: true, attributeFilter: ['aria-valuenow', 'aria-checked'] });
  }
  const slider = state.slider || state.semanticSlider;
  if (slider) pin.controls.set(slider, { attribute: 'aria-valuenow',
    value: String(websiteChatPowers.findIndex(power => power.key === pin.selection.power.key)) });
  for (const control of state.familyControls) pin.controls.set(control.node,
    { attribute: 'aria-checked', value: String(control.choice?.key === pin.selection.family.key) });
}
function websiteChatObservePinnedMutations(records, pin = globalThis.__computaChatPresetPin) {
  if (!pin || pin.invalidated === true || !pin.controls || pin.owner !== globalThis.__computaModelOwner
    || globalThis.__computaChatPresetPin !== pin || pin.document !== document
    || window !== window.top || location.origin !== 'https://chatgpt.com') return;
  // Track only previously observed semantic controls. Mounting a popup, updating
  // its visibility, or setting the same selected value cannot invalidate it.
  // Old values preserve an observable switch-and-restore in one mutation batch.
  for (const record of records) {
    if (record.type !== 'attributes') continue;
    const expected = pin.controls.get(record.target);
    if (!expected || record.attributeName !== expected.attribute) continue;
    const value = record.target.getAttribute(expected.attribute);
    if (value !== expected.value || record.oldValue != null && record.oldValue !== expected.value) {
      websiteChatInvalidatePin(pin, 'semantic_mutation', {
        attribute: record.attributeName, nodeConnected: record.target.isConnected === true,
        attributePresent: value !== null, currentMatches: value === expected.value,
        oldMatches: record.oldValue === null || record.oldValue === expected.value,
      }, 'semantic_observer');
      return;
    }
  }
}
const websiteChatPickerBoundary = '[data-message-author-role], [data-markdown-text-style], [data-turn], [data-user-message-bubble], [role="tooltip"]';
// The ChatGPT editor can lose its legacy ID and change its accessible
// name when entering Temporary chat. The name identifies an editor only;
// mode and model proof are still required independently before input.
const websiteChatTemporaryEditorLabel = 'Ask ChatGPT, Temporary chat';
function websiteChatTemporaryEditorRequested() {
  const proof = globalThis.__computaChatProductMode;
  return proof?.temporaryRequested === true && !proof.invalidated
    && proof.document === document && proof.owner === globalThis.__computaModelOwner;
}
function websiteChatEditorSelectors() {
  const selectors = ['#prompt-textarea[contenteditable="true"]', 'textarea#prompt-textarea',
    '#prompt-textarea [contenteditable="true"]', '[contenteditable="true"][aria-label="Ask ChatGPT"]',
    'textarea[data-testid="prompt-textarea"]'];
  if (websiteChatTemporaryEditorRequested())
    selectors.push(`[contenteditable="true"][aria-label="${websiteChatTemporaryEditorLabel}"]`);
  return selectors;
}
function websiteChatPickerState() {
  const physical = node => !!node && node.isConnected && node.getClientRects().length > 0
    && getComputedStyle(node).visibility !== 'hidden';
  const visible = node => physical(node) && !node.closest('[inert], [aria-hidden="true"]');
  const outside = node => !!node && !node.closest(websiteChatPickerBoundary);
  const enabled = node => visible(node) && !node.disabled && node.getAttribute('disabled') === null
    && node.getAttribute('aria-disabled') !== 'true';
  const nodes = selector => [...document.querySelectorAll(selector)].slice(0, 256);
  const triggerCandidates = nodes('button[aria-label], [role="button"][aria-label]')
    .filter(node => physical(node) && outside(node) && /^Select ChatGPT model(?:$|[ ,])/.test(websiteModelNormalize(node.getAttribute('aria-label'))));
  const triggers = triggerCandidates.filter(node => node.getAttribute('aria-label') === 'Select ChatGPT model'
    && node.getAttribute('aria-haspopup') === 'menu');
  const trigger = triggers.length === 1 ? triggers[0] : null;
  const physicalMenus = nodes('[role="menu"], [role="listbox"], [role="dialog"]').filter(node => physical(node) && outside(node));
  const allMenus = physicalMenus.filter(visible);
  const controlledID = trigger?.getAttribute('aria-controls');
  const associated = allMenus.filter(menu => menu.getAttribute('role') === 'menu'
    && typeof controlledID === 'string' && controlledID.length > 0 && controlledID.length <= 256
    && !/\s/.test(controlledID) && menu.getAttribute('id') === controlledID);
  const topMenu = associated.length === 1 ? associated[0] : null;
  const family = node => {
    if (!node || !physical(node) || !outside(node)) return null;
    const raw = node.innerText || node.textContent || '';
    if (raw.length > 512) return null;
    const lines = raw.split('\n').map(websiteModelNormalize).filter(Boolean);
    if (lines.length < 1 || lines.length > 2 || lines.length === 2
      && !/^Leaving on [A-Z][a-z]+ [0-9]{1,2}$/.test(lines[1])) return null;
    const label = lines[0];
    // The website offers Latest alongside numbered families. It is a real
    // radio row, but never a verified version or an offered concrete model.
    if (label === 'Latest' && lines.length === 1) return { key: label, label };
    if (label.length > 128 || !/^GPT-[0-9]+(?:\.[0-9]+)*(?: [A-Za-z][A-Za-z0-9-]*)?$/.test(label)) return null;
    return { key: label, label };
  };
  const familyRows = topMenu ? [...topMenu.querySelectorAll('[role="menuitemradio"]')].slice(0, 128)
    .filter(node => enabled(node) && outside(node) && node.closest('[role="menu"]') === topMenu) : [];
  const familyControls = familyRows.map(node => ({ node, choice: family(node) }));
  const familyChoices = familyControls.map(control => control.choice).filter(Boolean);
  const checked = familyControls.filter(control => control.node.getAttribute('aria-checked') === 'true');
  const plain = familyChoices.filter(choice => websiteChatFamilyVersion(choice.label));
  const newest = websiteChatNewestFamily(plain.map(choice => choice.label));
  const physicalPowerItems = topMenu ? [...topMenu.querySelectorAll('[role="menuitem"][aria-label="Power"]')].slice(0, 3)
    .filter(node => physical(node) && outside(node) && node.closest('[role="menu"]') === topMenu) : [];
  const powerItems = physicalPowerItems.filter(visible);
  const powerItem = powerItems.length === 1 ? powerItems[0] : null;
  const physicalPowerItem = physicalPowerItems.length === 1 ? physicalPowerItems[0] : null;
  const physicalSliders = physicalPowerItems.length === 1 ? [...physicalPowerItems[0].querySelectorAll('[role="slider"]')].slice(0, 3)
    .filter(node => physical(node) && outside(node) && node.closest('[role="menu"]') === topMenu) : [];
  const sliders = powerItem ? physicalSliders : [];
  const physicalSlider = physicalSliders.length === 1 ? physicalSliders[0] : null;
  const slider = sliders.length === 1 ? sliders[0] : null;
  // Physically rendered metadata can be accessibility-hidden anywhere below
  // Power. Only its visible, enabled menuitem owns input; suppression at that
  // item or above remains forbidden by visible(), independently of the thumb.
  const metadataScoped = node => physical(node) && !!powerItem && powerItem.contains(node)
    && node.closest('[role="menuitem"][aria-label="Power"]') === powerItem
    && node.closest('[role="menu"]') === topMenu;
  const metadataSuppressedWithinPower = selector => {
    const suppressed = physicalSlider?.closest(selector);
    return !!suppressed && !!physicalPowerItem && suppressed !== physicalPowerItem
      && physicalPowerItem.contains(suppressed);
  };
  const metadataDisabled = node => !!node && (node.disabled || node.getAttribute('disabled') !== null
    || !!node.closest('[disabled], [aria-disabled="true"]'));
  const rawValue = physicalSlider?.getAttribute('aria-valuenow');
  const rawMax = physicalSlider?.getAttribute('aria-valuemax');
  const maxPower = /^[0-4]$/.test(rawMax || '') ? Number(rawMax) : null;
  const shapePowerIndex = physicalSlider && physicalSlider.tagName.toLowerCase() === 'span'
    && physicalSlider.getAttribute('aria-valuemin') === '0' && maxPower !== null && Number(rawValue) <= maxPower
    && physicalSlider.getAttribute('aria-orientation') === 'horizontal' && /^[0-4]$/.test(rawValue || '')
    ? Number(rawValue) : null;
  const recognizedPowerIndex = metadataScoped(slider) ? shapePowerIndex : null;
  const powerUnavailable = recognizedPowerIndex !== null && (!enabled(powerItem) || metadataDisabled(slider));
  const powerIndex = powerUnavailable ? null : recognizedPowerIndex;
  const secondaries = topMenu ? [...topMenu.querySelectorAll('button, [role="menuitem"]')].slice(0, 128)
    .filter(node => enabled(node) && outside(node) && node.closest('[role="menu"]') === topMenu
      && websiteModelNormalize(node.getAttribute('aria-label') || node.innerText || node.textContent) === 'Select model') : [];
  const secondary = secondaries.length === 1 ? secondaries[0] : null;
  const duplicate = familyChoices.some((choice, index) => familyChoices.some((other, otherIndex) => index !== otherIndex && choice.key === other.key))
    || plain.length > 0 && !newest;
  const indicatorInvalid = familyControls.some(control => !control.choice
    || !['true', 'false'].includes(control.node.getAttribute('aria-checked'))
    || /^GPT-[0-9]+(?:\.[0-9]+)*$/.test(control.choice.label) && !websiteChatFamilyVersion(control.choice.label))
    || sliders.length > 1 || powerItems.length > 1 || !!slider && recognizedPowerIndex === null;
  const caption = enabled(trigger) ? websiteChatHeaderPresentation(trigger.innerText) : null;
  const headerPower = caption?.power ?? null;
  const closedPresentation = enabled(trigger) && !topMenu && allMenus.length === 0
    && [null, 'false'].includes(trigger.getAttribute('aria-expanded'))
    && [null, 'closed'].includes(trigger.getAttribute('data-state'));
  const headerPresentation = websiteModelNormalize(trigger?.innerText) === 'Thinking effort';
  const semanticSlider = shapePowerIndex !== null && physicalPowerItem
    && physicalSlider.closest('[role="menuitem"][aria-label="Power"]') === physicalPowerItem
    && physicalSlider.closest('[role="menu"]') === topMenu ? physicalSlider : null;
  return { provider: 'chatgpt', trigger, triggerCount: triggers.length, triggerCandidates, topMenu, secondary,
    headerPower, headerFamily: caption?.family ?? null, headerPresentation, closedPresentation, semanticSlider,
    nestedMenu: familyRows.length ? topMenu : null, menus: topMenu ? [topMenu] : [], allMenus, physicalMenus,
    controls: familyControls.filter(control => control.choice), choices: [], selected: null, evidence: null,
    familyControls, offered: plain.map(choice => choice.label), newest,
    checkedFamily: checked.length === 1 && websiteChatFamilyValid(checked[0].choice) ? checked[0].choice : null,
    powerItem, slider, powerIndex, maxPower, powerUnavailable, power: powerIndex === null ? null : websiteChatPowers[powerIndex],
    powerDiagnostic: {
      physicalItemCount: physicalPowerItems.length, physicalSliderCount: physicalSliders.length,
      itemVisible: !!powerItem, itemEnabled: enabled(powerItem), sliderPhysical: physical(physicalSlider),
      sliderInertSelf: !!physicalSlider && physicalSlider.getAttribute('inert') !== null,
      sliderInertAncestor: !!physicalSlider?.parentElement?.closest('[inert]'),
      sliderAriaHidden: !!physicalSlider?.closest('[aria-hidden="true"]'), sliderDisabled: metadataDisabled(physicalSlider),
      metadataWithinPower: metadataScoped(physicalSlider),
      metadataInertWithinPower: metadataSuppressedWithinPower('[inert]'),
      metadataAriaHiddenWithinPower: metadataSuppressedWithinPower('[aria-hidden="true"]'),
      powerInertAtOrAbove: !!physicalPowerItem?.closest('[inert]'),
      powerAriaHiddenAtOrAbove: !!physicalPowerItem?.closest('[aria-hidden="true"]'),
      shapeRecognized: shapePowerIndex !== null, ordinal: recognizedPowerIndex },
    mode: familyRows.length ? 'family' : powerIndex !== null && secondary ? 'power' : topMenu ? 'unknown' : 'closed',
    duplicate, conflicting: familyRows.length > 0 && !!slider, indicatorInvalid, selectionAmbiguous: checked.length > 1,
    navigationAmbiguous: associated.length > 1 || secondaries.length > 1,
    physical, visible, enabled, family };
}
// Capture only the ancestor identities of a menu while its family/power controls
// are actually verified. Later recovery can observe a mount at one of these exact
// hosts only while its original path to the same document body remains intact.
function websiteChatPopupPath(menu) {
  const path = [];
  if (!menu?.isConnected || menu.closest(websiteChatPickerBoundary)) return path;
  for (let host = menu.parentElement; host && path.length < 16; host = host.parentElement) {
    path.push(host);
    if (host === document.body) return path;
  }
  return [];
}
function websiteChatKnownPopupHost(trace, host) {
  if (trace.body?.isConnected !== true) return false;
  if (host === trace.body) return true;
  const path = trace.portalPath;
  const index = path.indexOf(host);
  return index >= 0 && path.at(-1) === trace.body && host.isConnected && !host.closest(websiteChatPickerBoundary)
    && path.slice(index, -1).every((node, offset) => node.parentElement === path[index + offset + 1]);
}
function websiteChatRejectPopup(trace, reason) {
  trace.rejection ||= reason;
  return false;
}
// React can assemble the menu off-document, mount its outer host, then
// remove the menu from the host before removing the host itself. Mutation
// records retain the physical nodes, but addedNodes reflects their later,
// already-empty contents. Pair the two exact child-list edges in that case.
function websiteChatCompletePopupMount(trace, opening) {
  if (!opening.outerHost) return websiteChatKnownPopupHost(trace, opening.host);
  const host = opening.outerHost;
  const edges = trace.edges.get(host);
  return websiteChatKnownPopupHost(trace, opening.host) && host.isConnected === false
    && !host.closest(websiteChatPickerBoundary) && !trace.identityChanges.has(host)
    && edges.length === 2 && edges[1].added === false && edges[1].host === opening.host
    && edges[1].index > trace.removal && trace.edges.get(opening.node).length === 1
    && (opening.node === opening.menu || !trace.edges.has(opening.menu));
}
function websiteChatRecordReadinessPopup(trace, records) {
  const menuRoles = ['menu', 'listbox', 'dialog'];
  for (const record of records) {
    const index = trace.recordCount++;
    if (record.type === 'attributes') {
      const { target, attributeName, oldValue } = record;
      if (target === trace.trigger && attributeName === 'aria-expanded') trace.expandedChanges.push({ index, oldValue });
      if (target === trace.trigger && attributeName === 'aria-controls') trace.controlsChanges.push({ index, oldValue });
      if (attributeName === 'id') {
        trace.changedIDs.add(oldValue);
        trace.changedIDs.add(target.getAttribute('id'));
      }
      if (attributeName === 'role' && (menuRoles.includes(oldValue) || menuRoles.includes(target.getAttribute('role')))) return websiteChatRejectPopup(trace, 'menu_role_changed');
      if (['id', 'role', 'aria-labelledby', 'data-message-author-role', 'data-markdown-text-style',
        'data-turn', 'data-user-message-bubble'].includes(attributeName)) trace.identityChanges.add(target);
      if (target === trace.send && ['disabled', 'aria-disabled'].includes(attributeName)) return websiteChatRejectPopup(trace, 'send_changed');
      continue;
    }
    if (record.type !== 'childList' || record.addedNodes.length + record.removedNodes.length > 64) return websiteChatRejectPopup(trace, 'record_shape');
    for (const [nodes, added] of [[record.removedNodes, false], [record.addedNodes, true]]) {
      for (const node of nodes) {
        if (++trace.edgeCount > 256) return websiteChatRejectPopup(trace, 'child_limit');
        const edges = trace.edges.get(node) || [];
        edges.push({ host: record.target, index, added });
        trace.edges.set(node, edges);
        if ([trace.trigger, trace.composer, trace.send, trace.body, ...trace.portalPath].some(pin => node === pin || node.contains?.(pin)))
          return websiteChatRejectPopup(trace, 'pinned_node_changed');
        const descendants = node.querySelectorAll?.('[role="menu"], [role="listbox"], [role="dialog"]') ?? [];
        const menus = menuRoles.includes(node.getAttribute?.('role')) ? [node, ...descendants] : descendants;
        if (menus.length === 0) continue;
        const menu = menus[0];
        if (menus.length !== 1 || menu.getAttribute('role') !== 'menu' || menu.closest(websiteChatPickerBoundary))
          return websiteChatRejectPopup(trace, 'portal_shape');
        const id = menu.getAttribute('id');
        if (menu.getAttribute('aria-labelledby') !== trace.triggerID) return websiteChatRejectPopup(trace, 'menu_label');
        if (!websiteChatKnownPopupHost(trace, record.target)) {
          const outerHost = record.target;
          const mounts = trace.edges.get(outerHost);
          // An observed removal is proof of prior membership only when no
          // insertion/reparenting touched the child during this observation.
          if (added || trace.opening || edges.length !== 1 || mounts?.length !== 1
            || !mounts[0].added || mounts[0].index >= index || !websiteChatKnownPopupHost(trace, mounts[0].host)
            || !outerHost.closest || outerHost.closest(websiteChatPickerBoundary))
            return websiteChatRejectPopup(trace, 'portal_parent');
          trace.opening = { index: mounts[0].index, menu, node, id, host: mounts[0].host, outerHost };
          trace.removal = index;
          continue;
        }
        if (added) {
          if (trace.opening) return websiteChatRejectPopup(trace, 'multiple_opens');
          trace.opening = { index, menu, node, id, host: record.target };
        } else {
          const opening = trace.opening;
          if (!opening || trace.removal !== null || record.target !== opening.host || menu !== opening.menu || node !== opening.node || id !== opening.id) return websiteChatRejectPopup(trace, 'removed_node');
          trace.removal = index;
        }
      }
    }
  }
  return true;
}
function websiteChatReadinessPopupDetached(trace) {
  // Allow generated Unicode IDs but reject characters that could escape the
  // quoted CSS attribute selectors below.
  const validID = value => typeof value === 'string' && /^[^\s"\\\u0000-\u001F\u007F]{1,256}$/.test(value);
  const { trigger, opening, removal, expandedChanges, controlsChanges, identityChanges } = trace;
  if (trace.overflow || trace.invalid || !validID(trace.triggerID) || trigger.getAttribute('id') !== trace.triggerID
    || trace.body !== document.body || trace.body.isConnected !== true || identityChanges.has(trace.body)
    || trigger.getAttribute('aria-expanded') !== trace.expanded
    || trigger.getAttribute('aria-controls') !== trace.controls) return websiteChatRejectPopup(trace, 'trigger_state');
  if (!opening || removal === null) return websiteChatRejectPopup(trace, 'incomplete_mount');
  if (!websiteChatCompletePopupMount(trace, opening) || opening.menu.isConnected !== false || opening.node.isConnected !== false
    || !opening.node.contains(opening.menu) || identityChanges.has(trigger)
    || [...identityChanges].some(node => node === opening.menu || node.contains?.(opening.menu))
    || opening.menu.getAttribute('role') !== 'menu' || opening.menu.getAttribute('id') !== opening.id
    || opening.menu.getAttribute('aria-labelledby') !== trace.triggerID
    || expandedChanges.length !== 2 || expandedChanges[0].oldValue !== trace.expanded
    || expandedChanges[1].oldValue !== 'true') return websiteChatRejectPopup(trace, 'menu_state');
  const menuID = opening.id;
  if (!validID(menuID) || trace.changedIDs.has(menuID) || trace.changedIDs.has(trace.triggerID)) return websiteChatRejectPopup(trace, 'menu_id');
  const triggerIDs = document.querySelectorAll(`[id="${trace.triggerID}"]`);
  if (triggerIDs.length !== 1 || triggerIDs[0] !== trigger
    || document.querySelector(`[id="${menuID}"]`)) return websiteChatRejectPopup(trace, 'duplicate_id');
  let linkedFrom = -1, linkedUntil = trace.recordCount;
  if (trace.controls === null) {
    if (controlsChanges.length !== 2 || controlsChanges[0].oldValue !== null || controlsChanges[1].oldValue !== menuID) return websiteChatRejectPopup(trace, 'controls_sequence');
    linkedFrom = controlsChanges[0].index;
    linkedUntil = controlsChanges[1].index;
  } else if (trace.controls !== menuID || controlsChanges.length !== 0) return websiteChatRejectPopup(trace, 'controls_id');
  // The three intervals must overlap. This proves only the original popup's
  // structural lifecycle, never the model or even the popup's visibility.
  return Math.max(opening.index, expandedChanges[0].index, linkedFrom) < Math.min(removal, expandedChanges[1].index, linkedUntil)
    || websiteChatRejectPopup(trace, 'disjoint_intervals');
}
function websiteChatVisibleSendControls(visible) {
  return [...new Set(document.querySelectorAll(
    'button[data-testid="send-button"], button[aria-label="Send prompt"], button[aria-label="Send message"], button[aria-label="Send"]'))]
    .filter(visible);
}
function websiteChatSameVisibleSend(send, visible, enabled) {
  const controls = websiteChatVisibleSendControls(visible);
  return controls.length === 1 && controls[0] === send && enabled(send);
}
async function websiteChatObserveSelection(request, expected, freshGuard = null, attempt = null, context = null) {
  const owner = globalThis.__computaModelOwner, url = document.URL, originalDocument = document;
  const mutable = typeof freshGuard === 'function';
  let until = Date.now() + 1_800;
  // Only the private first-insert final guard may carry time already spent on
  // editor readiness. Other reads retain their original independent budget.
  const cappedFirstInsert = !mutable && request.action === 'insert' && request.submissionSequence === 1
    && request.expectedModelChoice?.key === 'chat/latest/instant' && context?.action === 'insert'
    && context.scope === 'action_final_guard' && context.firstInsertDeadline !== undefined;
  if (cappedFirstInsert) {
    if (!Number.isSafeInteger(context.firstInsertDeadline) || context.firstInsertDeadline < 0)
      return { error: 'model_unverified' };
    until = Math.min(until, context.firstInsertDeadline);
    if (Date.now() >= until) return { error: 'model_unverified' };
  }
  const owned = () => window === window.top && location.origin === 'https://chatgpt.com'
    && document === originalDocument && document.URL === url && globalThis.__computaModelOwner === owner
    && owner === request.ownerToken && websiteChatInvocationLease != null
    && globalThis.__computaChatActiveInvocation === websiteChatInvocationLease
    && (!mutable || freshGuard(false) === true);
  let trigger = null, selectionChanged = false, dismissedPopup = null, readStage = 'initial_observation';
  let primaryOpened = false, secondaryOpened = false, closeAttempted = false, observedProof = false;
  let verifiedFamily = null, headerExpected = null, proofLocked = false, headerObserved = false, finalPowerState = null;
  let remount = null, remountClaimed = false;
  let prepareOpening = null, insertOpening = null, genericPowerRecheck = false;
  let firstVerificationOpeningDiagnostic = null;
  let preparedReadinessOpeningDiagnostic = null;
  let preparedSubmitOpeningDiagnostic = null;
  let preparedVerificationOpeningDiagnostic = null;
  let readinessPopupObserver = null, readinessPopupTrace = null, readinessPopupLifecycle = null;
  let detachedSubmitSend = null;
  const recordReadinessPopup = records => {
    if (readinessPopupTrace.recordCount + records.length > 64) readinessPopupTrace.overflow = true;
    if (!readinessPopupTrace.overflow && !readinessPopupTrace.invalid)
      readinessPopupTrace.invalid = !websiteChatRecordReadinessPopup(readinessPopupTrace, records);
  };
  const openingCondition = (reason, value, capture = false, rejects = false) => {
    if (capture && (rejects ? value : !value) && firstVerificationOpeningDiagnostic?.reason === null)
      firstVerificationOpeningDiagnostic.reason = reason;
    return value;
  };
  let verifyObserver = null, verifyAcknowledged = false, passiveFirstVerification = null;
  // Diagnostic-only identities at the original short-circuit operands. Never
  // inspect a second node/attribute to explain an acknowledgement or grant proof.
  const acknowledgementSources = { triggerAriaExpanded:false, triggerDataState:false, menuRoot:false, menuDescendant:false };
  const openingAcknowledgement = (source, value) => {
    if (value) acknowledgementSources[source] = true;
    return value;
  };
  let draftObserver = null, draftChanged = false, firstVerificationEditor = null, initialReadinessObserver = null;
  let draftChangeReason = null;
  const invalidateDraft = reason => { draftChanged = true; draftChangeReason ||= typeof reason === 'string' ? reason : 'input_event'; };
  const recordDraftChanges = records => {
    const composer = insertOpening?.composer || firstVerificationEditor;
    if (!composer || !records.length) return;
    if (records.length > 64) { invalidateDraft('record_overflow'); return; }
    for (const r of records) {
      if (r.target === composer || composer.contains(r.target)) invalidateDraft('editor_mutation');
      if (r.type !== 'childList') continue;
      if (r.addedNodes.length + r.removedNodes.length > 64) { invalidateDraft('child_overflow'); return; }
      for (const node of [...r.addedNodes, ...r.removedNodes]) {
        if (node === composer || node.contains?.(composer) || node === trigger || node.contains?.(trigger)) invalidateDraft('identity_changed');
        if (insertOpening && (openingAcknowledgement('menuRoot', ['menu','listbox'].includes(node.getAttribute?.('role'))) ||
          openingAcknowledgement('menuDescendant', node.querySelector?.('[role="menu"],[role="listbox"]')))) verifyAcknowledged = true;
      }
    }
  };
  const recordInitialReadinessRemovals = records => {
    const pinned = initialReadinessBinding?.nodes;
    if (!pinned) return;
    // Observe only the fixed ancestor child lists. Unrelated hydration cannot
    // consume the composer's relevant-record bound or change these pins.
    for (const record of records) if (record.type === 'childList'
      && [...record.addedNodes, ...record.removedNodes].some(node => pinned.has(node))) draftChanged = true;
  };
  const recordVerifyOpening = records => {
    if (records.some(record => record.target === trigger && (openingAcknowledgement('triggerAriaExpanded', record.attributeName === 'aria-expanded' && record.oldValue === 'true')
      || openingAcknowledgement('triggerDataState', record.attributeName === 'data-state' && record.oldValue === 'open')))) verifyAcknowledged = true;
  };
  let headerReadiness = null, changingPowerHeader = null, changingPowerSlider = null, initialReadinessBinding = null;
  let initialReadinessFacts = null;
  const powerTransition = mutable && expected ? { from: null, requested: expected.key, observed: null, header: null } : null;
  const tracked = new Map();
  const observeHeader = records => {
    const diagnostic = {};
    if (websiteChatHeaderMutationMismatch(records, trigger, headerExpected, diagnostic, changingPowerHeader, verifiedFamily || globalThis.__computaChatPresetPin?.selection?.family?.key)) {
      selectionChanged = true;
      if (remount && owned()) websiteChatInvalidatePin(remount.pin, 'header_mutation', Object.freeze(diagnostic), 'remount_header');
    }
  };
  const headerObserver = new MutationObserver(observeHeader);
  const observeControls = records => {
    if (changingPowerSlider && records.some(record => record.type === 'attributes'
      && record.target === changingPowerSlider.node && record.attributeName === 'aria-valuenow'
      && (record.target.getAttribute('aria-valuenow') !== changingPowerSlider.value
        || record.oldValue != null && record.oldValue !== changingPowerSlider.value))) selectionChanged = true;
    if (mutable && !proofLocked) return;
    if (records.some(record => {
      if (record.type !== 'attributes' || !tracked.has(record.target)
        || !['aria-valuenow', 'aria-checked', 'aria-selected'].includes(record.attributeName)) return false;
      const expected = tracked.get(record.target)[record.attributeName];
      return record.target.getAttribute(record.attributeName) !== expected
        || record.oldValue != null && record.oldValue !== expected;
    })) selectionChanged = true;
    if (remount) websiteChatObservePinnedMutations(records, remount.pin);
  };
  const observer = new MutationObserver(observeControls);
  observer.observe(document.documentElement || document, { subtree: true, attributes: true, attributeOldValue: true,
    attributeFilter: ['aria-valuenow', 'aria-checked', 'aria-selected'] });
  const failure = code => {
    const current = websiteChatPickerState(), selection = globalThis.__computaModelSelection;
    return { error: code, modelDiagnostic: websiteModelDiagnostic(current, { readStage, headerReadiness, initialReadinessFacts, powerTransition,
      readContext: {
        scope: ['action_precheck', 'action_final_guard', 'completed_selection', 'post_selection'].includes(context?.scope)
          ? context.scope : 'unknown',
        action: ['inspect', 'enableTemporary', 'prepare', 'insert', 'sendReady', 'submit', 'stop', 'discoverModels',
          'selectModel', 'modelDiagnostic', 'verifyModel'].includes(context?.action) ? context.action : 'unknown',
        selectionAttemptPresent: !!selection && typeof selection === 'object',
        selectionClicked: selection?.familyClicked === true || Number.isInteger(selection?.powerEvents) && selection.powerEvents > 0,
        selectionSettled: selection?.completed === true, selectionCompleted: selection?.completed === true,
        recoveryEligible: prepareOpening !== null || insertOpening !== null,
        firstVerificationOpening: firstVerificationOpeningDiagnostic,
        ...(preparedVerificationOpeningDiagnostic ? { preparedVerificationOpening: {
          ...preparedVerificationOpeningDiagnostic, draftChanged, draftChangeReason,
          observedAcknowledgement: verifyAcknowledged, acknowledgementSources: { ...acknowledgementSources },
          recoveryClaimed: insertOpening?.recoveryClaimed === true, readinessPopupLifecycle } } : {}),
        ...(preparedSubmitOpeningDiagnostic ? { preparedSubmitOpening: {
          ...preparedSubmitOpeningDiagnostic, draftChanged, draftChangeReason,
          observedAcknowledgement: verifyAcknowledged, acknowledgementSources: { ...acknowledgementSources },
          recoveryClaimed: insertOpening?.recoveryClaimed === true, readinessPopupLifecycle } } : {}),
        ...(preparedReadinessOpeningDiagnostic ? { preparedReadinessOpening: {
          ...preparedReadinessOpeningDiagnostic, observedAcknowledgement: verifyAcknowledged,
          acknowledgementSources: { ...acknowledgementSources },
          recoveryClaimed: insertOpening?.recoveryClaimed === true }, readinessPopupLifecycle } : {}) },
      readAttempt: { primaryOpened, secondaryOpened, closeAttempted, observedProof,
        sameTrigger: !trigger || current.trigger === trigger, popupStillAssociated: !!current.topMenu } }) };
  };
  const state = () => {
    if (!owned()) throw failure('document_changed');
    const pin = globalThis.__computaChatPresetPin;
    if (remount && (pin !== remount.pin || pin.headerTrigger !== remount.previous
      || !websiteChatResolvedSelectionEqual(pin.selection, remount.selection))) throw failure('model_mismatch');
    if (remount) websiteChatDrainPinnedMutations(pin);
    if (selectionChanged || pin?.owner === owner && pin.document === document && pin.invalidated === true)
      throw failure('model_mismatch');
    const current = websiteChatPickerState();
    recordInitialReadinessRemovals(initialReadinessObserver?.takeRecords?.() || []);
    if (initialReadinessBinding && (trigger.parentElement !== initialReadinessBinding.parent
      || !websiteModelChoiceEqual(attempt?.choice, expected)
      || !passiveEditorIntact(initialReadinessBinding, current))) throw failure('model_unverified');
    let remountFailure = null;
    const rejectRemount = (rule, value) => { if (value && remountFailure == null) remountFailure = rule; return value; };
    if (remount && (rejectRemount('previous_connected', remount.previous.isConnected !== false)
      || rejectRemount('trigger_identity', current.trigger !== remount.replacement))) {
      websiteChatInvalidatePin(pin, 'header_replaced', { stage: 'remount_context', rule: remountFailure }, 'remount_context');
      throw failure('model_mismatch');
    }
    if (current.triggerCount !== 1 || !current.trigger || trigger && current.trigger !== trigger
      || current.duplicate || current.conflicting || current.indicatorInvalid || current.selectionAmbiguous
      || current.navigationAmbiguous || current.allMenus.some(menu => menu !== current.topMenu)) throw failure('model_unverified');
    if (current.powerUnavailable) throw failure(mutable ? 'model_unavailable' : 'model_unverified');
    trigger = trigger || current.trigger;
    if (!headerObserved) {
      headerObserved = true;
      headerObserver.observe(trigger, { subtree: true, childList: true, characterData: true, characterDataOldValue: true });
    }
    const expectedFamily = verifiedFamily || pin?.selection?.family?.key;
    if (expectedFamily && current.headerFamily && current.headerFamily !== expectedFamily) throw failure('model_mismatch');
    if (headerExpected && current.headerPower && current.headerPower.key !== headerExpected.key
      && current.headerPower.key !== changingPowerHeader?.key) throw failure('model_mismatch');
    if (headerExpected && current.closedPresentation && !current.headerPower && !current.headerPresentation)
      throw failure('model_unverified');
    if (pin) {
      if (!remount && pin.headerTrigger && pin.headerTrigger !== trigger) {
        websiteChatDrainPinnedMutations(pin);
        // SPA route creation can remount the header without changing the model.
        // Only a fresh readonly proof may provisionally observe its replacement;
        // the original selection and every negative observation remain pinned.
        if (!mutable && !remountClaimed && pin.invalidated !== true && pin.owner === owner && pin.document === document
          && pin.headerTrigger.isConnected === false && current.closedPresentation && current.enabled(trigger)
          && websiteChatFamilyValid(pin.selection?.family) && websiteChatPowerValid(pin.selection?.power)
          && (current.headerPower?.key === pin.selection.power.key || current.headerPresentation)
          && websiteChatPresetIntentValid(expected)
          && expected.key === 'chat/latest/' + pin.selection.power.key) {
          remount = { pin, previous: pin.headerTrigger, replacement: trigger,
            selection: { family: { ...pin.selection.family }, power: { ...pin.selection.power } } };
          remountClaimed = true;
          headerExpected = pin.selection.power;
        } else websiteChatTrackPinnedHeader(pin, trigger);
      } else if (!remount) websiteChatTrackPinnedHeader(pin, trigger);
      if (pin.invalidated === true) throw failure('model_mismatch');
      if (current.semanticSlider && current.semanticSlider.getAttribute('aria-valuenow')
        !== String(websiteChatPowers.findIndex(power => power.key === pin.selection.power.key))) throw failure('model_mismatch');
    }
    websiteModelTrackReadUI(current);
    for (const node of [current.slider || current.semanticSlider, ...current.familyControls.map(control => control.node)].filter(Boolean))
      if (!tracked.has(node)) tracked.set(node, { 'aria-valuenow': node.getAttribute('aria-valuenow'),
        'aria-checked': node.getAttribute('aria-checked'), 'aria-selected': node.getAttribute('aria-selected') });
    websiteChatTrackPinnedControls(pin, current);
    return current;
  };
  const wait = async condition => {
    const changed = await websiteModelWaitForChange(until, () => !owned() || selectionChanged || condition());
    if (!owned()) throw failure('document_changed');
    if (!changed) throw failure('model_unverified');
    return state();
  };
  const pickerClosed = current => current.trigger === trigger && current.enabled(trigger)
    && !current.topMenu && current.allMenus.length === 0
    && [null, 'false'].includes(trigger.getAttribute('aria-expanded'))
    && [null, 'closed'].includes(trigger.getAttribute('data-state')) && (!!current.headerPower || current.headerPresentation);
  const acknowledgeFamilyClose = current => {
    if (!mutable || attempt.familyClicked !== true || attempt.familyCloseAcknowledged === true) return;
    if (!pickerClosed(current) || current.trigger !== attempt.selectionTrigger || freshGuard() !== true)
      throw failure('model_unverified');
    attempt.familyCloseAcknowledged = true;
  };
  const readonlyOpeningSelectionIntact = (saved, current, spent = false, capture = false) => {
    const pin = globalThis.__computaChatPresetPin;
    const choice = saved && websiteChatPresetChoice(saved.resolved.family, saved.resolved.power);
    return openingCondition('fresh_context', saved != null && !mutable && owned() && !selectionChanged && Date.now() < until, capture)
      && openingCondition('route', document.URL === request.expectedURL && location.pathname === '/', capture)
      && openingCondition('selection_attempt', saved.owner === owner && saved.document === originalDocument
        && globalThis.__computaModelSelection === saved.attempt && saved.attempt.started === true
        && saved.attempt.completed === true && (spent ? saved.recoveryClaimed === true : saved.recoveryClaimed !== true), capture)
      && openingCondition('selection_choice', websiteModelChoiceEqual(saved.attempt.choice, expected), capture)
      && openingCondition('pin_context', pin === saved.pin && pin?.owner === owner && pin.document === originalDocument
        && pin.invalidated !== true && !pin.provisionalHeader, capture)
      && openingCondition('pin_selection', pin.selection === saved.selection
        && websiteChatResolvedSelectionEqual(pin.selection, saved.resolved), capture)
      && openingCondition('choice', websiteChatPresetIntentValid(expected) && choice && expected.key === choice.key
        && (expected.label === choice.label || saved.resolved.power.key === 'pro' && expected.label === 'Pro'), capture)
      && openingCondition('header', pin.headerTrigger === trigger && trigger === saved.header && trigger.isConnected === true, capture)
      && openingCondition('popup', pickerClosed(current) && websiteChatClosedHeaderMatches(current, saved.resolved.power, pin), capture)
      && openingCondition('user_context', Array.isArray(request.expectedUserCounts) && request.expectedUserCounts.length === 1
        && request.expectedUserCounts[0] === 0 && request.expectedFirstUserFingerprint == null && request.expectedConversation == null, capture)
      && openingCondition('submission', globalThis.__computaModelFirstSubmitted !== true && !globalThis.__computaModelFirstProof, capture)
      && openingCondition('message_roots', chatGPTMessageRoots('user').length === 0 && chatGPTMessageRoots('assistant').length === 0, capture)
      && openingCondition('mode', !!chatGPTProductModeProof() && chatGPTTemporaryVerified(), capture);
  };
  const emptyOpeningSubmissionIntact = opening => {
    const state = globalThis.__computaChatSubmissionState;
    if (!opening?.beforeInsert) return state == null;
    const record = opening.record;
    return request.action === 'insert' && request.prepareFirstInstantInInsert === true
      && state === opening.state && chatGPTSubmissionContext(state) && state.lastVerified == null && state.pending === record
      && record?.document === originalDocument && record.owner === owner && record.phase === 'prepared'
      && record.sequence === 1 && request.submissionSequence === 1 && record.marker === request.submissionMarker
      && record.marker === request.expectedFirstUserMarker && record.root === null && record.body === null
      && record.expansionAttempted === false && record.canonical === opening.canonical
      && record.fingerprint === opening.fingerprint && request.prompt === opening.prompt
      && chatGPTSubmissionCanonical(request.prompt) === record.canonical
      && Array.isArray(request.expectedSubmissionProofs) && request.expectedSubmissionProofs.length === 0;
  };
  const prepareOpeningIntact = (current, opening = prepareOpening, allowAcknowledged = false, spent = false, capture = false) => {
    const beforeInsert = request.action === 'insert' && request.prepareFirstInstantInInsert === true
      && expected.key === 'chat/latest/instant' && request.submissionSequence === 1
      && request.submissionMarker === request.expectedFirstUserMarker
      && Array.isArray(request.expectedSubmissionProofs) && request.expectedSubmissionProofs.length === 0;
    if (!readonlyOpeningSelectionIntact(opening, current, spent, capture)
      || openingCondition('context', context?.action !== request.action, capture, true)
      || openingCondition('context', context.scope !== (beforeInsert ? 'action_precheck' : 'action_final_guard'), capture, true)
      || openingCondition('context', !emptyOpeningSubmissionIntact(opening), capture, true)) return false;
    if (request.action === 'prepare') return globalThis.__computaChatFirstPrepareOpening === opening;
    const composer = opening.composer;
    recordVerifyOpening(verifyObserver?.takeRecords?.() || []);
    recordDraftChanges(draftObserver?.takeRecords?.() || []);
    return openingCondition('editor_changed', !draftChanged, capture)
      && openingCondition('verification_context', (beforeInsert
        ? opening.attempt.firstInsertPrecheckOpening === opening
        : request.action === 'verifyModel' && request.allowFirstChatVerificationOpening === true
          && opening.attempt.firstVerificationOpening === opening) && (allowAcknowledged || !verifyAcknowledged), capture)
      && openingCondition('editor_unavailable', composer && composer.isConnected && insertComposer(current) === composer, capture)
      && openingCondition('editor_not_empty', firstVerificationComposerEmpty(composer), capture);
  };
  const passiveEditorIntact = (opening, current) => {
    recordDraftChanges(draftObserver?.takeRecords?.() || []);
    return !draftChanged && opening?.composer?.isConnected === true && firstVerificationComposerEmpty(opening.composer)
      && emptyOpeningSubmissionIntact(opening) && ![...document.querySelectorAll('button[data-testid="stop-button"],'
        + 'button[aria-label="Stop streaming"],button[aria-label="Stop generating"],button[aria-label="Stop"]')].some(current.visible);
  };
  const insertComposer = (current, facts = null) => {
    const candidates = [...new Set(document.querySelectorAll(websiteChatEditorSelectors().join(', ')))];
    const enabled = candidates.filter(node => current.enabled(node));
    if (facts) {
      // Counts only, from this original candidate read. Three means three or
      // more; diagnostic reads cannot change the selected composer or refusal.
      try {
        facts.candidateCount = Math.min(candidates.length, 3);
        facts.enabledCount = Math.min(enabled.length, 3);
        facts.physicalCount = Math.min(candidates.filter(current.physical).length, 3);
        facts.visibleCount = Math.min(candidates.filter(current.visible).length, 3);
      } catch { }
    }
    return enabled.length === 1 ? enabled[0] : null;
  };
  const insertComposerValue = composer => composer instanceof HTMLTextAreaElement ? composer.value : composer?.innerText;
  const firstVerificationComposerEmpty = composer => {
    const value = insertComposerValue(composer);
    if (value === '') return composer instanceof HTMLTextAreaElement || composer.textContent === '' && !composer.childNodes.length;
    // WebKit renders ProseMirror's sole empty-paragraph caret sentinel as one LF.
    // Neither trimming a draft nor ignoring a second element proves emptiness.
    if (value !== '\n' || composer instanceof HTMLTextAreaElement || composer.textContent !== ''
      || composer.getAttribute('contenteditable') !== 'true' || !composer.classList.contains('ProseMirror')
      || composer.childNodes.length !== 1) return false;
    const paragraph = composer.childNodes[0], br = paragraph.childNodes?.[0];
    return paragraph.tagName === 'P' && paragraph.childNodes.length === 1 && br?.tagName === 'BR'
      && br.classList.contains('ProseMirror-trailingBreak') && !br.childNodes.length;
  };
  const exactVisibleSend = (current, send) => websiteChatSameVisibleSend(send, current.visible, current.enabled);
  const insertOpeningIntact = (current, spent = false, allowAcknowledged = false) => {
    const saved = insertOpening, state = saved?.state, record = saved?.record, prior = saved?.insertProof;
    const composer = saved?.composer, value = insertComposerValue(composer);
    const grant = request.preparedInstantVerificationOpening;
    const firstSubmit = request.action === 'submit', firstReadiness = request.action === 'sendReady';
    if (prior) {
      recordVerifyOpening(verifyObserver?.takeRecords?.() || []);
      recordDraftChanges(draftObserver?.takeRecords?.() || []);
      if (draftChanged || !spent && verifyAcknowledged && !allowAcknowledged
        || record.firstInsertOpening !== prior || prior.proved !== true) return false;
      if (firstSubmit) {
        if (record.firstSubmitOpening !== saved || record.readyForSubmitOpening !== prior || request.submissionSequence !== 1
          || request.submissionMarker !== record.marker || request.prompt !== saved.prompt
          || !prior.exactSubmitDraft || !chatGPTExactSubmitDraft(composer, value, request.prompt)
          || globalThis.__computaModelLastSubmissionCount !== undefined
          || detachedSubmitSend && !exactVisibleSend(current, detachedSubmitSend)) return false;
      } else if (firstReadiness) {
        const readinessGrant = request.preparedChatReadinessOpening;
        const snapshot = typeof chatGPTFirstChatReadinessSnapshot === 'undefined' ? null : chatGPTFirstChatReadinessSnapshot;
        if (request.firstChatReadinessFinalGuardOnly !== true
          || typeof chatGPTFirstChatReadinessFinalGuard !== 'function' || !chatGPTFirstChatReadinessFinalGuard(request)
          || !readinessGrant || typeof readinessGrant !== 'object' || Array.isArray(readinessGrant)
          || Object.keys(readinessGrant).sort().join(',') !== 'fingerprint,marker,sequence' || readinessGrant.sequence !== 1
          || readinessGrant.marker !== record.marker || !/^[a-f0-9]{64}$/.test(readinessGrant.fingerprint)
          || readinessGrant.fingerprint !== record.fingerprint || record.firstReadinessOpening !== saved
          || record.readyForSubmitOpening !== prior || !prior.exactSubmitDraft || prior.prompt !== request.prompt
          || !chatGPTExactSubmitDraft(composer, value, request.prompt)
          || !snapshot || snapshot.document !== originalDocument || snapshot.state !== state || snapshot.record !== record
          || snapshot.composer !== composer || snapshot.value !== value || snapshot.ready !== true
          || !current.enabled(snapshot.send)) return false;
        if (!exactVisibleSend(current, snapshot.send)) return false;
      } else if (request.action !== 'verifyModel' || expected.key !== 'chat/latest/instant'
        || !grant || typeof grant !== 'object' || Array.isArray(grant) || Object.keys(grant).sort().join(',') !== 'fingerprint,marker,sequence' || grant.sequence !== 1
        || grant.marker !== record.marker || !/^[a-f0-9]{64}$/.test(grant.fingerprint) || grant.fingerprint !== record.fingerprint
        || record.firstPreparedVerificationOpening !== saved) return false;
    } else if (request.action !== 'insert' || record?.firstInsertOpening !== saved || request.submissionSequence !== 1
      || record.marker !== request.submissionMarker || typeof request.prompt !== 'string' || request.prompt !== saved.prompt) return false;
    return readonlyOpeningSelectionIntact(saved, current, spent)
      && context?.action === request.action && context.scope === (firstSubmit ? 'action_precheck' : 'action_final_guard')
      && chatGPTSubmissionContext(state) && state.pending === record && state.lastVerified == null
      && record.document === originalDocument && record.owner === owner && record.sequence === 1 && record.phase === 'prepared'
      && record.marker === request.expectedFirstUserMarker && record.root === null && record.body === null && record.expansionAttempted === false
      && Array.isArray(request.expectedSubmissionProofs) && (firstSubmit
        ? request.expectedSubmissionProofs.length === 1 && chatGPTSubmissionPins(record) : request.expectedSubmissionProofs.length === 0)
      && record.canonical === saved.canonical && record.fingerprint === saved.fingerprint
      && chatGPTSubmissionCanonical(saved.prompt) === record.canonical && globalThis.__computaModelFirstPrompt === saved.prompt
      && composer?.isConnected === true && insertComposer(current) === composer && current.enabled(composer)
      && value === saved.editorValue && chatGPTSubmissionCanonical(value) === record.canonical;
  };
  const drainOpeningEvidence = () => {
    observeHeader(headerObserver.takeRecords?.() || []);
    observeControls(observer.takeRecords?.() || []);
    websiteChatDrainPinnedMutations(globalThis.__computaChatPresetPin);
    return state();
  };
  const close = async () => {
    const current = state();
    if (!current.topMenu) {
      if (pickerClosed(current)) { acknowledgeFamilyClose(current); return; }
      if (Date.now() >= until) throw failure('model_unverified');
      readStage = 'close_settlement_pending';
      const after = await wait(() => pickerClosed(websiteChatPickerState()));
      acknowledgeFamilyClose(after);
      readStage = 'close_acknowledged';
      return;
    }
    // A lost Escape acknowledgement is not permission to dispatch it again.
    if (dismissedPopup === current.topMenu) throw failure('model_unverified');
    dismissedPopup = current.topMenu;
    if (mutable && attempt.familyClicked === true && attempt.familyCloseAcknowledged !== true)
      attempt.selectionCloseAttempted = true;
    closeAttempted = true; readStage = 'close_requested';
    if (!websiteModelDismissOwnedPicker('chatgpt', trigger, current.topMenu)) throw failure('model_unverified');
    readStage = 'close_unconfirmed';
    if (Date.now() >= until && !pickerClosed(websiteChatPickerState())) throw failure('model_unverified');
    const after = await wait(() => pickerClosed(websiteChatPickerState()));
    acknowledgeFamilyClose(after);
    readStage = 'close_acknowledged';
  };
  const openPicker = async () => {
    let current = state();
    if (current.mode === 'power' || current.mode === 'family') return current;
    if (!mutable && ['prepare', 'insert'].includes(request.action) && context?.scope === 'action_final_guard' && primaryOpened && !genericPowerRecheck)
      throw failure('model_unverified');
    if (current.topMenu) { await close(); current = state(); }
    if (!current.enabled(trigger)) throw failure('model_unverified');
    const recoveryEligible = !genericPowerRecheck && mutable && attempt.familyCloseAcknowledged === true
      && attempt.postFamilyOpeningClaimed !== true;
    if (recoveryEligible) attempt.postFamilyOpeningClaimed = true;
    const completed = globalThis.__computaModelSelection;
    const firstVerify = request.action === 'verifyModel' && request.allowFirstChatVerificationOpening === true;
    const beforeInsert = request.action === 'insert' && request.prepareFirstInstantInInsert === true
      && context?.scope === 'action_precheck';
    const emptyEditorOpening = firstVerify || beforeInsert;
    // Negative-only facts from this original decision. No guard is reread and
    // these fields never establish an opening slot, model proof or readiness.
    if ((request.action === 'verifyModel' || beforeInsert) && firstVerificationOpeningDiagnostic === null)
      firstVerificationOpeningDiagnostic = { nativeGrant: emptyEditorOpening, slot: 'not_claimed', reason: null };
    const captureOpening = firstVerificationOpeningDiagnostic !== null && firstVerificationOpeningDiagnostic.slot === 'not_claimed';
    if (openingCondition('generic_recheck', !genericPowerRecheck, captureOpening)
      && openingCondition('mutable_read', !mutable, captureOpening)
      && openingCondition('context', context?.action === request.action
        && context.scope === (beforeInsert ? 'action_precheck' : 'action_final_guard'), captureOpening)
      && openingCondition('selection_incomplete', completed?.completed === true, captureOpening)
      && (request.action === 'prepare' && globalThis.__computaChatFirstPrepareOpening == null
        || openingCondition('native_grant_absent', emptyEditorOpening, captureOpening)
          && openingCondition('slot_existing', (beforeInsert ? completed.firstInsertPrecheckOpening : completed.firstVerificationOpening) == null, captureOpening))) {
      // Claim only the first opening of this phase, including an acknowledged opening.
      const pin = globalThis.__computaChatPresetPin;
      prepareOpening = { owner, document: originalDocument, attempt: completed, pin, selection: pin?.selection, header: trigger,
        recoveryClaimed: false,
        resolved: { family: { ...pin?.selection?.family }, power: { ...pin?.selection?.power } } };
      if (beforeInsert) {
        const state = globalThis.__computaChatSubmissionState, record = state?.pending;
        Object.assign(prepareOpening, { beforeInsert: true, state, record, canonical: record?.canonical,
          fingerprint: record?.fingerprint, prompt: request.prompt });
      }
      if (emptyEditorOpening) {
        if (beforeInsert) completed.firstInsertPrecheckOpening = prepareOpening;
        else completed.firstVerificationOpening = prepareOpening;
        prepareOpening.composer = insertComposer(current);
      } else globalThis.__computaChatFirstPrepareOpening = prepareOpening;
      current = drainOpeningEvidence();
      if (!prepareOpeningIntact(current, prepareOpening, false, false, emptyEditorOpening)) {
        if (emptyEditorOpening) firstVerificationOpeningDiagnostic.slot = 'ineligible';
        prepareOpening = null;
      } else if (emptyEditorOpening) {
        firstVerificationOpeningDiagnostic.slot = 'established';
        // Retain the first opening's acknowledgment and editor history. Any bounded
        // recovery below shares this phase's single recovery claim and deadline.
        firstVerificationEditor = prepareOpening.composer;
        draftObserver = new MutationObserver(recordDraftChanges);
        draftObserver.observe(document.documentElement || document, {subtree:true,childList:true});
        draftObserver.observe(firstVerificationEditor, {subtree:true,childList:true,characterData:true});
        firstVerificationEditor.addEventListener?.('input', invalidateDraft, true);
        verifyObserver = new MutationObserver(recordVerifyOpening);
        verifyObserver.observe(trigger, { attributes: true, attributeOldValue: true, attributeFilter: ['aria-expanded', 'data-state'] });
      }
    }
    if (firstVerificationOpeningDiagnostic?.reason === 'slot_existing')
      firstVerificationOpeningDiagnostic.slot = 'existing';
    const submission = globalThis.__computaChatSubmissionState, prepared = submission?.pending;
    if (!genericPowerRecheck && !mutable && request.action === 'insert' && context?.scope === 'action_final_guard'
      && completed?.completed === true && prepared?.phase === 'prepared' && prepared.firstInsertOpening == null) {
      // The prepared record spends its first post-insert observation even when
      // that opening succeeds. This never repeats editor input or Send.
      const pin = globalThis.__computaChatPresetPin;
      const composer = insertComposer(current);
      insertOpening = { owner, document: originalDocument, attempt: completed, pin, selection: pin?.selection, header: trigger,
        recoveryClaimed: false, state: submission, record: prepared, composer, editorValue: insertComposerValue(composer), prompt: request.prompt,
        canonical: prepared.canonical, fingerprint: prepared.fingerprint,
        resolved: { family: { ...pin?.selection?.family }, power: { ...pin?.selection?.power } } };
      insertOpening.exactSubmitDraft = chatGPTExactSubmitDraft(composer, insertOpening.editorValue, request.prompt);
      prepared.firstInsertOpening = insertOpening;
      current = drainOpeningEvidence();
      if (!insertOpeningIntact(current)) insertOpening = null;
    }
    const firstSubmit = request.action === 'submit' && context?.action === 'submit' && context.scope === 'action_precheck'
      && prepared?.readyForSubmitOpening === prepared?.firstInsertOpening && prepared?.firstSubmitOpening == null;
    if (firstSubmit && preparedSubmitOpeningDiagnostic == null)
      preparedSubmitOpeningDiagnostic = { clockRejected: false, clockUnconfirmed: false };
    const preparedVerify = !firstVerify && request.action === 'verifyModel' && request.preparedInstantVerificationOpening
      && context?.action === 'verifyModel' && context.scope === 'action_final_guard' && prepared?.firstPreparedVerificationOpening == null;
    if (preparedVerify && preparedVerificationOpeningDiagnostic == null)
      preparedVerificationOpeningDiagnostic = { clockRejected: false, clockUnconfirmed: false };
    const readinessScope = request.action === 'sendReady' && request.firstChatReadinessFinalGuardOnly === true
      && context?.action === 'sendReady' && context.scope === 'action_final_guard';
    const readinessGrant = request.preparedChatReadinessOpening;
    const readinessGranted = readinessScope && readinessGrant && typeof readinessGrant === 'object' && !Array.isArray(readinessGrant)
      && Object.keys(readinessGrant).sort().join(',') === 'fingerprint,marker,sequence' && readinessGrant.sequence === 1
      && readinessGrant.marker === prepared?.marker && /^[a-f0-9]{64}$/.test(readinessGrant.fingerprint)
      && readinessGrant.fingerprint === prepared?.fingerprint;
    const noPriorReadinessEffect = !primaryOpened && !secondaryOpened && !closeAttempted && !observedProof;
    const firstReadiness = readinessGranted && noPriorReadinessEffect && prepared?.firstReadinessOpening == null;
    if (readinessScope && preparedReadinessOpeningDiagnostic === null)
      preparedReadinessOpeningDiagnostic = { nativeGrant: readinessGranted === true,
        slot: prepared?.firstReadinessOpening != null ? 'existing' : !noPriorReadinessEffect ? 'prior_effect'
          : readinessGranted ? 'not_claimed' : 'grant_refused',
        clockRejected: false, clockUnconfirmed: false };
    if (!genericPowerRecheck && !mutable && (firstSubmit || preparedVerify || firstReadiness) && prepared?.firstInsertOpening?.proved === true) {
      // The just-proved insertion already identifies the physical editor, header,
      // selected pair and exact draft. Consume the verification slot before the
      // first opening, even when it succeeds, and never reconstruct those pins.
      const prior = prepared.firstInsertOpening;
      insertOpening = { ...prior, insertProof:prior, recoveryClaimed:false };
      if (firstSubmit) prepared.firstSubmitOpening = insertOpening;
      else if (firstReadiness) prepared.firstReadinessOpening = insertOpening;
      else prepared.firstPreparedVerificationOpening = insertOpening;
      current = drainOpeningEvidence();
      if (!insertOpeningIntact(current)) {
        if (firstReadiness) preparedReadinessOpeningDiagnostic.slot = 'ineligible';
        insertOpening = null;
      } else {
        if (firstReadiness) preparedReadinessOpeningDiagnostic.slot = 'established';
        verifyObserver = new MutationObserver(recordVerifyOpening);
        verifyObserver.observe(trigger, { attributes:true, attributeOldValue:true, attributeFilter:['aria-expanded','data-state'] });
        draftObserver = new MutationObserver(recordDraftChanges);
        draftObserver.observe(document.documentElement || document, {subtree:true,childList:true,characterData:true});
        insertOpening.composer.addEventListener?.('input', invalidateDraft, true);
        const submitControls = (preparedVerify || firstSubmit && typeof context?.recordRecoveredSubmitSend === 'function')
          ? websiteChatVisibleSendControls(current.visible) : [];
        const popupSend = firstReadiness ? chatGPTFirstChatReadinessSnapshot.send
          : submitControls.length === 1 && current.enabled(submitControls[0]) ? submitControls[0] : null;
        if (popupSend) {
          // Require a fresh model read after a proved detachment and bind
          // the currently visible Send control across that recovery.
          readinessPopupTrace = { trigger, composer: insertOpening.composer, send: popupSend,
            body: document.body, portalPath: prior.portalPath || [], edges: new Map(), edgeCount: 0,
            triggerID: trigger.getAttribute('id'), controls: trigger.getAttribute('aria-controls'),
            expanded: trigger.getAttribute('aria-expanded'), expandedChanges: [], controlsChanges: [],
            identityChanges: new Set(), changedIDs: new Set(), recordCount: 0, opening: null, removal: null, overflow: false, invalid: false };
          readinessPopupObserver = new MutationObserver(recordReadinessPopup);
          readinessPopupObserver.observe(document.documentElement || document, { subtree: true, childList: true,
            attributes: true, attributeOldValue: true,
            attributeFilter: ['aria-expanded', 'aria-controls', 'id', 'role', 'aria-labelledby', 'disabled', 'aria-disabled',
              'data-message-author-role', 'data-markdown-text-style', 'data-turn', 'data-user-message-bubble'] });
        }
      }
    }
    if (cappedFirstInsert && Date.now() >= until) throw failure('model_unverified');
    primaryOpened = true; readStage = 'primary_open_requested';
    trigger.click();
    const powerAcknowledged = (observed = websiteChatPickerState()) =>
      observed.mode === 'power' || observed.mode === 'family' || observed.powerUnavailable;
    if (!genericPowerRecheck && (prepareOpening !== null || insertOpening !== null)) {
      const acknowledgementDeadline = Math.min(until, Date.now() + 900);
      let clockRejected = false;
      const acknowledged = await websiteModelWaitForChange(acknowledgementDeadline,
        () => !owned() || selectionChanged || powerAcknowledged(), 'model_wait', () => {
          clockRejected = true; if (firstReadiness) preparedReadinessOpeningDiagnostic.clockRejected = true;
          if (firstSubmit) preparedSubmitOpeningDiagnostic.clockRejected = true;
          if (preparedVerify) preparedVerificationOpeningDiagnostic.clockRejected = true;
        });
      current = drainOpeningEvidence();
      // A delayed acknowledgement wins; never toggle an already opened menu.
      if (!acknowledged && !powerAcknowledged()) {
        if (clockRejected || Date.now() < acknowledgementDeadline) {
          if (firstReadiness) preparedReadinessOpeningDiagnostic.clockUnconfirmed = true;
          if (firstSubmit) preparedSubmitOpeningDiagnostic.clockUnconfirmed = true;
          if (preparedVerify) preparedVerificationOpeningDiagnostic.clockUnconfirmed = true;
          if (emptyEditorOpening) readStage = 'first_verification_clock_unconfirmed';
          throw failure('model_unverified');
        }
        if (emptyEditorOpening || firstReadiness || firstSubmit || preparedVerify) recordVerifyOpening(verifyObserver?.takeRecords?.() || []);
        let detachedReadinessPopup = false;
        if ((firstReadiness || firstSubmit || preparedVerify) && readinessPopupObserver) {
          recordReadinessPopup(readinessPopupObserver.takeRecords?.() || []);
          readinessPopupObserver.disconnect?.();
          detachedReadinessPopup = verifyAcknowledged && current.physicalMenus.length === 0
            && websiteChatReadinessPopupDetached(readinessPopupTrace)
            && (!(firstSubmit || preparedVerify) || exactVisibleSend(current, readinessPopupTrace.send));
          if (firstSubmit && detachedReadinessPopup) detachedSubmitSend = readinessPopupTrace.send;
          readinessPopupLifecycle = readinessPopupTrace.overflow ? 'overflow'
            : detachedReadinessPopup ? 'detached_associated' : readinessPopupTrace.rejection || 'unproved';
        }
        if (emptyEditorOpening && verifyAcknowledged) {
          // An acknowledged opening is now positively closed. Only this untouched
          // first-verification slot may spend its existing one recovery on a fresh
          // opening; an open/ambiguous picker or a changed pin/editor still refuses.
          readStage = 'first_verification_acknowledged_closed';
          if (!prepareOpeningIntact(current, prepareOpening, true) || !passiveEditorIntact(prepareOpening, current))
            throw failure('model_unverified');
          passiveFirstVerification = prepareOpening;
          prepareOpening.recoveryClaimed = true; // Claim before the reversible chrome action.
          readStage = 'primary_open_recovery_requested';
          trigger.click();
          let drifted = false;
          current = await wait(() => {
            const observed = websiteChatPickerState();
            if (!passiveEditorIntact(passiveFirstVerification, observed)
              || !observed.topMenu && !prepareOpeningIntact(observed, passiveFirstVerification, true, true)) drifted = true;
            return drifted || powerAcknowledged(observed);
          });
          if (drifted || Date.now() >= until) throw failure('model_unverified');
        } else {
          if (!(prepareOpening !== null ? prepareOpeningIntact(current) : insertOpeningIntact(current, false, detachedReadinessPopup))) {
            if (emptyEditorOpening) readStage = 'first_verification_recovery_guard_changed';
            throw failure('model_unverified');
          }
          (prepareOpening || insertOpening).recoveryClaimed = true;
          readStage = emptyEditorOpening || insertOpening?.insertProof ? 'primary_open_recovery_requested' : prepareOpening !== null ? 'prepare_open_recovery_requested' : 'insert_open_recovery_requested';
          trigger.click();
          current = await wait(powerAcknowledged);
        }
      }
    } else if (recoveryEligible) {
      // Preserve the existing fresh post-family allowance within the original
      // deadline. A consumed opening grants only one new chrome action, never
      // selection proof, a family/power retry, or an established-read replay.
      let clockRejected = false;
      const acknowledged = await websiteModelWaitForChange(Math.min(until, Date.now() + 900),
        () => !owned() || powerAcknowledged(), 'model_wait', () => { clockRejected = true; });
      if (!owned()) throw failure('document_changed');
      current = state();
      if (!acknowledged) {
        if (clockRejected || Date.now() >= until || attempt.openingRecoveryAttempted === true || freshGuard() !== true
          || current.trigger !== attempt.selectionTrigger || !current.enabled(trigger) || current.topMenu
          || current.allMenus.length || ![null, 'false'].includes(trigger.getAttribute('aria-expanded'))
          || ![null, 'closed'].includes(trigger.getAttribute('data-state'))) throw failure('model_unverified');
        attempt.openingRecoveryAttempted = true;
        readStage = 'primary_open_recovery_requested';
        trigger.click();
        current = await wait(powerAcknowledged);
      }
    } else current = await wait(powerAcknowledged);
    dismissedPopup = null;
    return current;
  };
  const familyView = async () => {
    let current = state();
    if (current.mode === 'family') return current;
    current = await openPicker();
    if (current.mode === 'family') return current;
    if (!current.secondary || !current.enabled(trigger)) throw failure('model_unverified');
    secondaryOpened = true; readStage = 'secondary_open_requested';
    current.secondary.click();
    return wait(() => websiteChatPickerState().mode === 'family');
  };
  const changePower = async target => {
    let current = await openPicker();
    if (current.mode !== 'power') throw failure('model_unverified');
    while (current.powerIndex !== target) {
      if (!mutable || Date.now() >= until || typeof window.KeyboardEvent !== 'function') throw failure('model_mismatch');
      const before = current.powerIndex, direction = target > before ? 1 : -1;
      const previousHeader = current.headerPower;
      if (attempt.powerEvents >= 4) throw failure('model_unverified');
      const powerItem = current.powerItem, slider = current.slider;
      powerItem.focus?.({ preventScroll: true });
      current = state();
      if (current.powerItem !== powerItem || current.slider !== slider || current.powerIndex !== before
        || !current.enabled(trigger) || !current.enabled(powerItem)) throw failure('model_unverified');
      attempt.powerEvents++;
      const key = direction === 1 ? 'ArrowRight' : 'ArrowLeft';
      powerItem.dispatchEvent(new window.KeyboardEvent('keydown', { key, code: key, bubbles: true, cancelable: true }));
      current = await wait(() => websiteChatPickerState().powerIndex !== before);
      if (current.powerIndex !== before + direction) throw failure('model_unverified');
      const nextPower = websiteChatPowers[current.powerIndex];
      if (powerTransition) powerTransition.observed = current.powerIndex;
      if (current.headerPower && current.headerPower.key !== nextPower.key) {
        // React can acknowledge the slider before committing the header text.
        // Only this fresh, exact keyboard step may wait for its old header to
        // catch up. Retain every owner, product, structure and drift guard;
        // spend the original deadline without another key or picker action.
        if (Date.now() >= until) throw failure('model_unverified');
        if (!previousHeader || previousHeader.key !== websiteChatPowers[before].key
          || current.headerPower.key !== previousHeader.key || globalThis.__computaChatPresetPin || freshGuard() !== true)
          throw failure('model_mismatch');
        const popup = current.topMenu;
        // The acknowledged arrow's pending record precedes this read-only wait.
        // Every subsequent ordinal change, including a restored one, is drift.
        observer.takeRecords?.();
        changingPowerSlider = { node: slider, value: String(before + direction) };
        headerExpected = nextPower; changingPowerHeader = previousHeader;
        readStage = 'power_header_settlement_pending';
        try {
          current = await wait(() => {
            const observed = websiteChatPickerState();
            return observed.headerPower?.key !== previousHeader.key || observed.trigger !== trigger
              || observed.topMenu !== popup || observed.powerItem !== powerItem || observed.slider !== slider
              || observed.mode !== 'power' || observed.powerIndex !== before + direction
              || !observed.enabled(trigger) || !observed.enabled(powerItem);
          });
          observeHeader(headerObserver.takeRecords?.() || []);
          observeControls(observer.takeRecords?.() || []);
        } finally { changingPowerHeader = null; changingPowerSlider = null; }
        if (Date.now() >= until) throw failure('model_unverified');
        current = state();
        // The open picker can replace its old effort label with “Thinking effort”.
        // It supplies no power proof. Keep the exact acknowledged slider below,
        // then require the checked family and independent closed-header or Power proof.
        if (powerTransition) powerTransition.header = websiteChatHeaderPresentation(current.trigger.innerText).kind;
        if ((!current.headerPresentation && current.headerPower?.key !== nextPower.key) || current.topMenu !== popup
          || current.powerItem !== powerItem || current.slider !== slider || current.mode !== 'power'
          || current.powerIndex !== before + direction || freshGuard() !== true) throw failure('model_mismatch');
        headerExpected = null; // The next owned step has its own observed predecessor.
        readStage = 'power_header_settled';
      }
    }
    return current;
  };
  try {
    let initial = state();
    if (initial.topMenu) { await close(); initial = state(); }
    // Temporary-page hydration can leave the exact visible model trigger
    // disabled while a recognized placeholder power label is rendered. Wait only
    // in this first, effect-free mutable selection and spend its original clock.
    // Enabling authorizes a fresh full picker read, never model proof by itself.
    const disabled = node => !!node && (node.disabled === true || node.getAttribute('disabled') !== null
      || node.getAttribute('aria-disabled') === 'true');
    const closedShape = current => !current.topMenu && current.allMenus.length === 0
      && [null, 'false'].includes(current.trigger?.getAttribute('aria-expanded'))
      && [null, 'closed'].includes(current.trigger?.getAttribute('data-state'));
    const disabledHeaderRecognized = websiteChatHeaderPresentation(initial.trigger?.innerText).power !== null;
    const initialEligibility = (reason, passed) => {
      if (!passed) {
        headerReadiness = { startedDisabled: true, outcome: 'rejected', reason };
        readStage = 'initial_trigger_disabled_rejected';
      }
      return passed;
    };
    if (mutable && request.action === 'selectModel' && context?.scope === 'post_selection'
      && initial.visible(trigger) && disabled(trigger) && closedShape(initial) && disabledHeaderRecognized
      && initialEligibility('fresh_context', freshGuard() === true)
      && initialEligibility('prior_pin', !globalThis.__computaChatPresetPin)
      && initialEligibility('attempt_identity', globalThis.__computaModelSelection === attempt)
      && initialEligibility('attempt_state', attempt?.started === true && attempt.completed === false
        && attempt.powerEvents === 0 && attempt.familyClicked === false)
      && initialEligibility('prior_effect', !primaryOpened && !secondaryOpened && !closeAttempted && !observedProof)) {
      const form = trigger.closest('form');
      const nativeDeadline = request.initialModelReadinessDeadlineEpochMilliseconds;
      initialReadinessFacts = { nativeDeadline: nativeDeadline === undefined ? 'absent' : 'unchecked' };
      const rejectInitialReadiness = (reason, composer = null) => {
        headerReadiness = { startedDisabled: true, outcome: 'rejected', reason };
        readStage = 'initial_trigger_disabled_rejected';
        // A bounded structural snapshot after the original guard rejected.
        // No text, attributes, IDs or coordinates leave this diagnostic.
        if (composer) try {
          const children = composer.childNodes, first = children.length === 1 ? children[0] : null;
          const paragraph = first?.tagName === 'P' ? first : null;
          const leaf = paragraph?.childNodes.length === 1 ? paragraph.childNodes[0] : null;
          const kind = node => node?.nodeType === 3 ? 'text'
            : ['P', 'BR', 'SPAN', 'DIV'].includes(node?.tagName) ? node.tagName.toLowerCase() : 'other';
          const childTags = [];
          for (let index = 0; index < Math.min(children.length, 3); index++) childTags.push(kind(children[index]));
          const value = insertComposerValue(composer);
          initialReadinessFacts.composer = {
            kind: composer instanceof HTMLTextAreaElement ? 'textarea'
              : composer.getAttribute('contenteditable') === 'true' ? 'contenteditable' : 'other',
            rendered: value === '' ? 'empty' : value === '\n' ? 'line_feed' : typeof value === 'string' ? 'other' : 'unavailable',
            literalEmpty: composer.textContent === '', prosemirror: composer.classList.contains('ProseMirror'),
            childCount: Math.min(children.length, 3), childTags,
            soleParagraph: !!paragraph, paragraphChildCount: paragraph ? Math.min(paragraph.childNodes.length, 3) : null,
            paragraphAttributeCount: paragraph ? Math.min(paragraph.attributes.length, 3) : null,
            paragraphDir: !paragraph || paragraph.getAttribute('dir') === null ? 'absent'
              : paragraph.getAttribute('dir') === 'auto' ? 'auto' : 'other',
            soleBR: leaf?.tagName === 'BR', trailingBreak: leaf?.tagName === 'BR' && leaf.classList.contains('ProseMirror-trailingBreak')
          };
        } catch { }
        return failure('model_unverified');
      };
      let readinessUntil = until, readinessComposer = null, readinessParent = null;
      if (nativeDeadline !== undefined) {
        // Native supplies only the remainder of this existing selection call,
        // already capped by the original preparation deadline. No retry budget.
        const now = Date.now();
        initialReadinessFacts.nativeDeadline = !Number.isSafeInteger(nativeDeadline) ? 'invalid'
          : nativeDeadline <= now ? 'expired' : nativeDeadline - now > 10_000 ? 'over_budget' : 'within_budget';
        if (!Number.isSafeInteger(nativeDeadline) || nativeDeadline <= now || nativeDeadline - now > 10_000)
          return rejectInitialReadiness('native_deadline');
        readinessUntil = nativeDeadline;
        readinessComposer = insertComposer(initial, initialReadinessFacts); readinessParent = trigger.parentElement;
        if (!readinessComposer) return rejectInitialReadiness('composer_unavailable');
        if (!readinessParent) return rejectInitialReadiness('trigger_parent_missing', readinessComposer);
        if (!firstVerificationComposerEmpty(readinessComposer)) return rejectInitialReadiness('composer_not_empty', readinessComposer);
        if (!passiveEditorIntact({ composer: readinessComposer }, initial)) return rejectInitialReadiness('passive_editor_changed', readinessComposer);
        firstVerificationEditor = readinessComposer;
        const nodes = new Set(), parents = new Set();
        for (const held of [trigger, readinessComposer]) for (let node = held; node; node = node.parentElement) {
          if (nodes.has(node)) break;
          // Track every ancestor in both paths, including deeply nested layouts.
          // Reject if their complete union exceeds this bound.
          if (nodes.size >= 256) return rejectInitialReadiness('ancestor_limit', readinessComposer);
          nodes.add(node); if (node.parentElement) parents.add(node.parentElement);
          // documentElement has no parentElement. Observe its actual parent as
          // well so removing and restoring the same root cannot erase history.
          if (node === document.documentElement) parents.add(document);
        }
        initialReadinessBinding = { composer: readinessComposer, parent: readinessParent, nodes };
        draftObserver = new MutationObserver(records => recordDraftChanges(records.filter(record =>
          record.target === readinessComposer || readinessComposer.contains(record.target))));
        draftObserver.observe(readinessComposer, { subtree: true, childList: true, characterData: true });
        initialReadinessObserver = new MutationObserver(recordInitialReadinessRemovals);
        for (const parent of parents) initialReadinessObserver.observe(parent, { childList: true });
        readinessComposer.addEventListener?.('input', invalidateDraft, true);
      }
      // No selection has been observed yet. Hydration may replace this
      // canonical placeholder with another canonical remembered preset;
      // neither disabled value can pin or authorize a model selection.
      headerReadiness = { startedDisabled: true, outcome: 'waiting', reason: null };
      readStage = 'initial_trigger_disabled_wait';
      let rejected = null;
      const reject = reason => { rejected = reason; return true; };
      const ready = () => {
        if (rejected) return true;
        if (!owned()) return reject('ownership_changed');
        if (freshGuard() !== true || globalThis.__computaChatPresetPin || globalThis.__computaModelSelection !== attempt
          || attempt.completed !== false || attempt.powerEvents !== 0 || attempt.familyClicked !== false
          || primaryOpened || secondaryOpened || closeAttempted || observedProof) return reject('state_changed');
        let current;
        try { current = state(); } catch { return reject('state_changed'); }
        if (current.trigger !== trigger || !current.visible(trigger) || !closedShape(current)
          || trigger.closest('form') !== form || form && !current.physical(form)) return reject('state_changed');
        if (readinessComposer && (trigger.parentElement !== readinessParent || insertComposer(current) !== readinessComposer
          || !websiteModelChoiceEqual(attempt.choice, expected)
          || !passiveEditorIntact({ composer: readinessComposer }, current))) return reject('state_changed');
        const power = websiteChatHeaderPresentation(trigger.innerText).power;
        if (!power) return reject('unknown_header');
        if (current.enabled(trigger)) return true;
        if (!disabled(trigger)) return reject('state_changed');
        return false;
      };
      // Leave native-bound expiry time to return the negative diagnostic. The
      // original readiness/model proof deadline and standalone clock stay intact.
      const waitUntil = nativeDeadline === undefined ? readinessUntil : readinessUntil - 150;
      const waitPhase = nativeDeadline === undefined ? 'model_wait' : 'model_wait_initial_disabled';
      const changed = await websiteModelWaitForChange(waitUntil, ready, waitPhase, () => { rejected = 'clock_failed'; });
      if (!ready() && changed) rejected ||= 'state_changed';
      if (!changed || Date.now() >= readinessUntil || rejected) {
        headerReadiness.outcome = 'rejected'; headerReadiness.reason = rejected || 'deadline';
        readStage = 'initial_trigger_disabled_rejected';
        return failure(rejected === 'ownership_changed' ? 'document_changed' : 'model_unverified');
      }
      // The full picker keeps its ordinary 1.8-second proof budget and cannot
      // outlive the original native call. Enabling supplies no model evidence.
      if (nativeDeadline !== undefined) until = Math.min(readinessUntil, Date.now() + 1_800);
      initial = state();
      // The newly enabled current header starts the ordinary full picker proof.
      // Its associated Power and checked family still must independently agree.
      headerReadiness.outcome = 'recognized'; readStage = 'initial_trigger_ready';
    }
    // Only the first mutable selection may observe an empty, still-hydrating
    // label. Waiting spends the same proof deadline and dispatches no input.
    const initialText = websiteChatHeaderTextShape(initial.trigger?.innerText);
    if (mutable && request.action === 'selectModel' && context?.scope === 'post_selection'
      && initial.closedPresentation && initialText.present && initialText.empty && !initialText.over128
      && !globalThis.__computaChatPresetPin && globalThis.__computaModelSelection === attempt
      && attempt?.started === true && attempt.completed === false && attempt.powerEvents === 0 && attempt.familyClicked === false
      && !primaryOpened && !secondaryOpened && !closeAttempted && !observedProof) {
      headerReadiness = { startedEmpty: true, outcome: 'waiting', reason: null };
      readStage = 'initial_header_empty_wait';
      let rejected = null;
      const reject = reason => { rejected = reason; return true; };
      const ready = () => {
        if (rejected) return true;
        if (!owned()) return reject('ownership_changed');
        if (globalThis.__computaChatPresetPin || globalThis.__computaModelSelection !== attempt
          || attempt.completed !== false || attempt.powerEvents !== 0 || attempt.familyClicked !== false
          || primaryOpened || secondaryOpened || closeAttempted || observedProof) return reject('state_changed');
        let current;
        try { current = state(); } catch { return reject('state_changed'); }
        if (!current.closedPresentation || current.trigger !== trigger) return reject('state_changed');
        const text = websiteChatHeaderTextShape(current.trigger.innerText);
        if (current.headerPower || current.headerPresentation) return true;
        if (!text.present || !text.empty || text.over128) return reject('unknown_header');
        return false;
      };
      const changed = await websiteModelWaitForChange(until, ready, 'model_wait', () => { rejected = 'clock_failed'; });
      ready();
      if (!changed || Date.now() >= until || rejected) {
        headerReadiness.outcome = 'rejected';
        headerReadiness.reason = rejected || 'deadline';
        readStage = 'initial_header_empty_rejected';
        return failure(rejected === 'ownership_changed' ? 'document_changed' : 'model_unverified');
      }
      initial = state();
      headerReadiness.outcome = 'recognized';
      readStage = 'initial_header_hydrated';
    }
    // A fresh Chat page may show a family instead of the current effort.
    // This caption only allows inspection. Require an associated Power
    // panel below, then independently verify both effort and checked family.
    const label = initial.trigger?.innerText;
    const familyOnly = mutable && context?.scope === 'post_selection'
      && (request.action === 'selectModel' && globalThis.__computaModelSelection === attempt
        || request.action === 'discoverModels' && globalThis.__computaModelDiscovery === attempt)
      && !globalThis.__computaChatPresetPin && !primaryOpened && !secondaryOpened && !closeAttempted && !observedProof
      && attempt?.started === true && attempt.completed === false && attempt.powerEvents === 0 && attempt.familyClicked === false
      && typeof label === 'string' && label.length <= 128 && label.endsWith(' Astra')
      && websiteChatFamilyVersion(label.slice(0, -6)) !== null && freshGuard() === true;
    if (!initial.closedPresentation || !initial.headerPower && !initial.headerPresentation && !familyOnly)
      return failure('model_unverified');
    const genericHeader = !initial.headerPower;
    const headerIndex = initial.headerPower ? websiteChatPowers.findIndex(power => power.key === initial.headerPower.key) : null;
    const expectedIndex = expected ? websiteChatPowers.findIndex(power => 'chat/latest/' + power.key === expected.key) : null;
    if (expectedIndex !== null && (expectedIndex < 0 || expectedIndex > 4)) return failure('model_unverified');
    if (!mutable && headerIndex !== null && expectedIndex !== null && headerIndex !== expectedIndex) return failure('model_mismatch');
    if (!mutable && expectedIndex !== null) headerExpected = websiteChatPowers[expectedIndex];
    const selectNewestFamily = familyState => {
      const candidates = familyState.familyControls.filter(control => control.choice?.key === familyState.newest.key);
      if (candidates.length !== 1 || attempt.familyClicked || !familyState.enabled(trigger)) throw failure('model_unverified');
      attempt.familyClicked = true;
      attempt.selectionTrigger = trigger;
      candidates[0].node.click();
    };
    let powerState = await openPicker();
    // When Astra is the initial model the associated menu can start on
    // an unchecked list of families. Pick the same eligible numbered row
    // as the Power-first flow, once. Never click an access or Latest row.
    if (familyOnly && powerState.mode === 'family' && trigger.innerText === label
      && powerState.newest && powerState.familyControls.every(({ node }) => node.getAttribute('aria-checked') === 'false')
      && !powerState.semanticSlider && !powerState.secondary && Date.now() < until && freshGuard() === true) {
      verifiedFamily = powerState.newest.key;
      selectNewestFamily(powerState);
      powerState = await wait(() => {
        const current = websiteChatPickerState();
        return current.mode === 'power' || current.powerUnavailable || pickerClosed(current);
      });
      if (pickerClosed(powerState)) {
        acknowledgeFamilyClose(powerState);
        powerState = await openPicker();
      }
    }
    // A remembered Family panel without fresh Power remains unverified.
    if (genericHeader && powerState.mode !== 'power') return failure('model_unverified');
    const startingPower = headerIndex ?? powerState.powerIndex;
    const desiredPower = expectedIndex ?? startingPower;
    if (powerTransition) powerTransition.from = powerState.powerIndex;
    if (!Number.isInteger(startingPower) || !Number.isInteger(desiredPower)) return failure('model_unverified');
    if (powerState.mode === 'power' && powerState.powerIndex !== startingPower) return failure(mutable ? 'model_unverified' : 'model_mismatch');
    if (!mutable && startingPower !== desiredPower) return failure('model_mismatch');
    if (mutable) {
      if (powerState.mode !== 'power') return failure('model_unverified');
      if (desiredPower > powerState.maxPower) return failure('model_unavailable');
      powerState = await changePower(desiredPower);
      headerExpected = websiteChatPowers[desiredPower];
    }
    let familyState = await familyView();
    if (!familyState.newest) return failure('model_unverified');
    if (mutable && familyState.checkedFamily?.key !== familyState.newest.key) {
      selectNewestFamily(familyState);
      await wait(() => {
        const now = websiteChatPickerState();
        return now.mode !== 'family' || now.checkedFamily?.key === now.newest?.key;
      });
      const afterSelection = state();
      if (afterSelection.mode !== 'family') await close();
      familyState = await familyView();
      if (familyState.semanticSlider && familyState.semanticSlider.getAttribute('aria-valuenow') !== String(desiredPower))
        return failure('model_mismatch');
    }
    if (!familyState.checkedFamily || familyState.checkedFamily.key !== familyState.newest.key
      || verifiedFamily && familyState.checkedFamily.key !== verifiedFamily) return failure('model_mismatch');
    const family = familyState.checkedFamily, offered = familyState.offered;
    verifiedFamily = family.key;
    const portalPath = websiteChatPopupPath(familyState.topMenu);
    if (genericHeader && mutable) { observer.takeRecords?.(); tracked.clear(); }
    proofLocked = true;
    for (const node of [familyState.semanticSlider, ...familyState.familyControls.map(control => control.node)].filter(Boolean))
      tracked.set(node, { 'aria-valuenow': node.getAttribute('aria-valuenow'),
        'aria-checked': node.getAttribute('aria-checked'), 'aria-selected': node.getAttribute('aria-selected') });
    const modelDiagnostic = websiteModelDiagnostic(familyState, { headerReadiness, powerTransition });
    observedProof = true; readStage = 'family_proof_observed';
    await close();
    let final = state();
    let finalPower = final.headerPower;
    if (final.headerPresentation && !finalPower) {
      // Family selection can reset power. Reopen once for fresh associated
      // Power proof; never repair a mismatch or invent a Back/navigation action.
      genericPowerRecheck = true;
      prepareOpening = null; insertOpening = null;
      const checkedPower = await openPicker();
      if (checkedPower.mode !== 'power' || !checkedPower.power) return failure('model_unverified');
      if (checkedPower.powerIndex !== desiredPower) return failure('model_mismatch');
      finalPower = checkedPower.power;
      finalPowerState = checkedPower;
      await close();
      observeHeader(headerObserver.takeRecords?.() || []);
      observeControls(observer.takeRecords?.() || []);
      final = state();
    }
    if (!final.closedPresentation || !final.headerPower && !final.headerPresentation || !finalPower) return failure('model_unverified');
    if (finalPower.key !== websiteChatPowers[desiredPower].key
      || final.headerPower && final.headerPower.key !== finalPower.key) return failure('model_mismatch');
    const evidence = websiteChatSelectionEvidence(family, finalPower, offered, expected);
    if (!evidence || expected && !websiteModelChoiceEqual(expected, evidence.selected)) return failure('model_mismatch');
    if (!owned() || selectionChanged || mutable && freshGuard() !== true) return failure('model_unverified');
    const pin = globalThis.__computaChatPresetPin;
    if (pin && (pin.owner !== owner || pin.document !== document || pin.invalidated === true
      || !websiteChatResolvedSelectionEqual(pin.selection, evidence.chatSelection))) return failure('model_mismatch');
    if (remount) {
      // Drain undelivered negative evidence before the synchronous reference
      // transfer. No await or website action may intervene in this commit.
      observeHeader(headerObserver.takeRecords?.() || []);
      observeControls(observer.takeRecords?.() || []);
      websiteChatDrainPinnedMutations(pin);
      const commit = state();
      if (Date.now() >= until || !owned() || selectionChanged || pin.invalidated === true
        || !pickerClosed(commit) || commit.headerPower && commit.headerPower.key !== remount.selection.power.key
        || !commit.headerPower && (!commit.headerPresentation || finalPower.key !== remount.selection.power.key)
        || !websiteChatResolvedSelectionEqual(remount.selection, evidence.chatSelection)) return failure('model_mismatch');
      pin.headerObserver?.disconnect?.();
      pin.headerObserver = null;
      pin.headerTrigger = trigger;
      websiteChatTrackPinnedHeader(pin, trigger);
      remount = null;
    }
    if (expected && !pin) {
      if (!mutable) return failure('model_unverified');
      globalThis.__computaChatPresetPin = { owner, document, selection: evidence.chatSelection };
      websiteChatTrackPinnedControls(globalThis.__computaChatPresetPin, familyState);
      if (finalPowerState) websiteChatTrackPinnedControls(globalThis.__computaChatPresetPin, finalPowerState);
      websiteChatTrackPinnedHeader(globalThis.__computaChatPresetPin, trigger);
    }
    if (passiveFirstVerification && (!passiveEditorIntact(passiveFirstVerification, final)
      || !prepareOpeningIntact(final, passiveFirstVerification, true, true))) return failure('model_unverified');
    if (cappedFirstInsert && Date.now() >= until) return failure('model_unverified');
    if (insertOpening?.insertProof && insertOpening.recoveryClaimed && !insertOpeningIntact(final, true))
      return failure('model_unverified');
    if (insertOpening && request.action === 'insert') {
      insertOpening.proved = true;
      insertOpening.portalPath = portalPath;
    }
    const provedPin = globalThis.__computaChatPresetPin;
    if (provedPin?.owner === owner && provedPin.document === originalDocument
      && provedPin.headerTrigger === trigger && provedPin.invalidated !== true
      && websiteChatResolvedSelectionEqual(provedPin.selection, evidence.chatSelection))
      provedPin.genericHeaderVerified = final.headerPresentation && !final.headerPower ? trigger : null;
    if (detachedSubmitSend) context.recordRecoveredSubmitSend(detachedSubmitSend);
    // A family panel can be remembered across openings. Only the enabled
    // associated Power control establishes a range for this account. Without
    // that range the checked family and closed header attest one preset.
    const range = finalPowerState || powerState;
    const powers = range.mode === 'power' && Number.isInteger(range.maxPower)
      ? websiteChatPowers.slice(0, range.maxPower + 1) : [finalPower];
    return { modelEvidence: evidence, modelChoices: powers.map(power => websiteChatPresetChoice(family, power)), modelDiagnostic };
  } catch (error) {
    return error?.error ? error : failure('model_unverified');
  } finally {
    readinessPopupObserver?.disconnect?.();
    verifyObserver?.disconnect?.();
    draftObserver?.disconnect?.();
    initialReadinessObserver?.disconnect?.();
    if (draftObserver) (insertOpening?.composer || firstVerificationEditor)?.removeEventListener?.('input', invalidateDraft, true);
    observer.disconnect?.();
    headerObserver.disconnect?.();
    if (owned() && (primaryOpened || secondaryOpened || closeAttempted)) {
      try { await close(); } catch { }
    }
  }
}
async function websiteChatPickerAction(request, fresh, freshGuard) {
  if (request.action === 'modelDiagnostic') return { modelDiagnostic: websiteModelDiagnostic(websiteChatPickerState()) };
  if (!fresh || typeof freshGuard !== 'function') return { error: 'not_fresh' };
  const discovery = request.action === 'discoverModels', choice = request.modelChoice;
  if (!discovery && !websiteChatPresetIntentValid(choice))
    return { error: 'model_unverified' };
  const slot = discovery ? '__computaModelDiscovery' : '__computaModelSelection';
  const previous = globalThis[slot];
  if (previous?.completed) {
    if (discovery) return { modelChoices: previous.choices };
    if (!websiteModelChoiceEqual(previous.choice, choice)) return { error: 'model_mismatch' };
    const result = await websiteChatObserveSelection(request, choice, null, null,
      { scope: 'completed_selection', action: request.action });
    return result.error ? result : { selected: true, modelEvidence: result.modelEvidence };
  }
  if (previous?.started) return { error: 'model_unverified' };
  const current = websiteChatPickerState();
  if (!current.trigger && current.triggerCount === 0 && current.triggerCandidates.length === 0)
    return { pending: true, modelDiagnostic: websiteModelDiagnostic(current) };
  // Temporary chat can mount a disabled placeholder before the actual
  // menu button exists. As with a missing picker, wait on native DOM
  // changes within the original deadline. Never use the stub as proof or
  // claim an attempt until the real control can be checked from scratch.
  const placeholder = current.triggerCandidates.length === 1 ? current.triggerCandidates[0] : null;
  if (current.triggerCount === 0 && placeholder?.tagName === 'BUTTON'
    && placeholder.disabled === true && current.visible(placeholder)
    && placeholder.getAttribute('aria-label') === 'Select ChatGPT model'
    && ['aria-haspopup', 'aria-expanded', 'aria-controls', 'data-state', 'role'].every(name => placeholder.getAttribute(name) === null)
    && current.physicalMenus.length === 0 && !globalThis.__computaChatPresetPin
    && !previous && freshGuard() === true)
    return { pending: true, modelDiagnostic: websiteModelDiagnostic(current) };
  // A fresh discovery page can expose its closed model trigger before it
  // enables it. Let the native preparation deadline and DOM wakeups bound this
  // read-only wait; do not spend a selection attempt or click a disabled row.
  if (discovery && current.triggerCount === 1 && current.triggerCandidates.length === 1
    && current.visible(current.trigger) && (current.trigger.disabled || current.trigger.getAttribute('aria-disabled') === 'true')
    && !current.topMenu && current.allMenus.length === 0 && current.physicalMenus.length === 0
    && [null, 'false'].includes(current.trigger.getAttribute('aria-expanded'))
    && [null, 'closed'].includes(current.trigger.getAttribute('data-state'))
    && !current.duplicate && !current.conflicting && !current.indicatorInvalid
    && !current.selectionAmbiguous && !current.navigationAmbiguous && freshGuard() === true)
    return { pending: true, modelDiagnostic: websiteModelDiagnostic(current) };
  const attempt = globalThis[slot] = { choice, started: true, completed: false, powerEvents: 0, familyClicked: false };
  const result = await websiteChatObserveSelection(request, discovery ? null : choice, freshGuard, attempt,
    { scope: 'post_selection', action: request.action });
  if (result.error) return result;
  attempt.completed = true;
  attempt.choices = result.modelChoices;
  return discovery ? result : { selected: true, modelEvidence: result.modelEvidence, modelDiagnostic: result.modelDiagnostic };
}
function websiteModelReadonlyChoiceValid(request) {
  return websiteModelChoiceValid(request.expectedModelChoice)
    || request.provider === 'chatgpt' && request.action === 'verifyProductMode'
      && typeof chatGPTProductModeProof === 'function'
      && chatGPTProductModeProof()?.temporaryTransition === 'acknowledged';
}
function websiteModelAcknowledgedUserAppend(request, capturedCount, currentCount, lineage = null, temporary = false) {
  const expected = request.expectedUserCounts;
  if (!['inspect', 'verifyModel', 'verifyProductMode'].includes(request.action) || !websiteModelReadonlyChoiceValid(request)
    || !Number.isInteger(capturedCount) || capturedCount < 0 || capturedCount >= 1_000
    || !Array.isArray(expected) || expected.length !== 2 || expected[0] !== capturedCount || expected[1] !== capturedCount + 1
    || currentCount !== capturedCount + 1 || globalThis.__computaModelLastSubmissionCount !== capturedCount
    || window !== window.top || document.URL !== request.expectedURL || globalThis.__computaModelOwner !== request.ownerToken
    || location.origin !== ({ chatgpt: 'https://chatgpt.com', gemini: 'https://gemini.google.com', claude: 'https://claude.ai' })[request.provider]
    || globalThis.__computaModelFirstSubmitted !== true || globalThis.__computaModelFirstMarker !== request.expectedFirstUserMarker
    || typeof request.expectedFirstUserMarker !== 'string' || !/^[a-f0-9-]{36}$/i.test(request.expectedFirstUserMarker)
    || temporary !== true) return null;
  if (capturedCount > 0) {
    const pinned = globalThis.__computaModelFirstProof;
    if (request.allowFirstUserBinding !== false || lineage?.snapshotIntact !== true
      || typeof lineage.fingerprint !== 'string' || !/^[a-f0-9]{64}$/.test(lineage.fingerprint)
      || pinned?.marker !== request.expectedFirstUserMarker || pinned.fingerprint !== lineage.fingerprint
      || request.expectedFirstUserFingerprint !== lineage.fingerprint
      || request.provider !== 'chatgpt' && pinned.identity !== lineage.identity) return null;
  } else if (request.expectedFirstUserFingerprint != null || globalThis.__computaModelFirstProof) return null;
  // Discard this observation only. It grants no lineage, response or mutation
  // authority; native must take one fresh full inspect before using any result.
  return { error: 'acknowledged_user_append', detail: 'readonly_model_observation' };
}
let websiteModelReplacementObservationAttempted = false;
async function websiteModelReplacementObservation(request, capturedCount, snapshot, access) {
  const expected = request.expectedUserCounts, pinned = globalThis.__computaModelFirstProof;
  const origin = ({ chatgpt: 'https://chatgpt.com', gemini: 'https://gemini.google.com', claude: 'https://claude.ai' })[request.provider];
  const marker = request.expectedFirstUserMarker, fingerprint = request.expectedFirstUserFingerprint;
  if (!['inspect', 'verifyModel', 'verifyProductMode'].includes(request.action) || !websiteModelReadonlyChoiceValid(request)
    || !snapshot || !Number.isInteger(capturedCount) || capturedCount < 1 || capturedCount > 1_000
    || !Array.isArray(expected) || expected.length < 1 || expected.length > 2 || !expected.includes(capturedCount)
    || expected.some(count => !Number.isInteger(count) || count < 0 || count > 1_000)
    || expected.length === 2 && expected[1] !== expected[0] + 1 || request.allowFirstUserBinding !== false
    || typeof marker !== 'string' || !/^[a-f0-9-]{36}$/i.test(marker)
    || typeof fingerprint !== 'string' || !/^[a-f0-9]{64}$/.test(fingerprint)
    || pinned?.marker !== marker || pinned.fingerprint !== fingerprint || typeof snapshot.text !== 'string'
    || snapshot.text.length > 180_200 || snapshot.root.isConnected || snapshot.body.isConnected) return null;
  const physical = node => !!node && node.isConnected && node.getClientRects().length > 0
    && getComputedStyle(node).visibility !== 'hidden' && !node.closest('[inert], [aria-hidden="true"]');
  const owned = () => window === window.top && location.origin === origin && document.URL === request.expectedURL
    && globalThis.__computaModelOwner === request.ownerToken && globalThis.__computaModelFirstSubmitted === true
    && globalThis.__computaModelFirstMarker === marker && globalThis.__computaModelFirstProof?.marker === marker
    && globalThis.__computaModelFirstProof?.fingerprint === fingerprint && access.temporary() === true;
  const roots = access.roots(), root = roots[0], body = root && access.body(root);
  const text = body ? access.text(body) : '', identity = root ? access.identity(root) : null;
  const identityMatches = () => request.provider === 'chatgpt'
    || identity === snapshot.identity && globalThis.__computaModelFirstProof?.identity === snapshot.identity;
  const markerLine = `Computa session marker: ${marker}`, lines = text.split('\n');
  if (!owned() || roots.length !== capturedCount || root === snapshot.root || body === snapshot.body || !physical(root)
    || !physical(body) || text !== snapshot.text || lines.at(-1) !== markerLine
    || lines.filter(line => line === markerLine).length !== 1 || !lines.slice(0, -1).join('\n').trim()
    || !identityMatches()) return null;
  if (websiteModelReplacementObservationAttempted) return null;
  websiteModelReplacementObservationAttempted = true;
  websiteModelDiagnosticPhase('first_user_hash');
  const digest = await crypto.subtle.digest('SHA-256', new TextEncoder().encode(text));
  const replacementFingerprint = [...new Uint8Array(digest)].map(byte => byte.toString(16).padStart(2, '0')).join('');
  const current = access.roots();
  if (!owned() || current.length !== capturedCount || current[0] !== root || access.body(root) !== body || !physical(root)
    || !physical(body) || access.text(body) !== text || access.identity(root) !== identity || !identityMatches()
    || replacementFingerprint !== fingerprint) return null;
  // Exact bytes still match both established pins, but object identity changed
  // during this read. Discard it; only a fresh full native inspect may admit.
  return { error: 'first_user_observation_replaced', detail: 'readonly_model_observation' };
}
function websiteModelFamilyLabel(provider, value) {
  const label = websiteModelNormalize(value);
  if (!label || label.length > 120 || /[\u0000-\u001F\u007F]/.test(label)) return null;
  const pattern = provider === 'chatgpt' ? /^(?:Latest|GPT-[0-9]+(?:\.[0-9]+)?(?: [A-Za-z][A-Za-z0-9-]*)?)$/
    : provider === 'gemini' ? /^[0-9]+(?:\.[0-9]+)? (?:Flash-Lite|Flash|Pro|Argon|Hydrogen|Carbon)$/
      : /^(?:Sonnet|Haiku|Opus|Fable) [0-9]+(?:\.[0-9]+)?$/;
  return pattern.test(label) ? label : null;
}
function websiteModelSafeTriggerLabel(value) {
  const label = websiteModelNormalize(value);
  if (!label || label.length > 160 || /[\u0000-\u001F\u007F]/.test(label)) return null;
  if (label === 'Select ChatGPT model' || label === 'Open mode picker, currently Auto') return label;
  if (/^Open mode picker, currently (?:Gemini )?(?:(?:[0-9]+(?:\.[0-9]+)? )?(?:Pro|Flash|Flash-Lite|Argon|Hydrogen|Carbon))$/.test(label)) return label;
  if (/^Model: (?:Sonnet|Haiku|Opus|Fable) [0-9]+(?:\.[0-9]+)?(?: (?:Low|Medium|High|Extra|Extended|Max))?$/.test(label)) return label;
  return null;
}
function websiteModelPickerState(provider) {
  if (provider === 'chatgpt') return websiteChatPickerState();
  const boundary = '[data-message-author-role], [data-markdown-text-style], [data-turn], [data-user-message-bubble], [data-testid="assistant-message"], [data-testid="user-message"], model-response, user-query, [role="tooltip"]';
  const physical = node => !!node && node.isConnected && node.getClientRects().length > 0
    && getComputedStyle(node).visibility !== 'hidden';
  const visible = node => physical(node) && !node.closest('[inert], [aria-hidden="true"]');
  const outside = node => !node.closest(boundary);
  const enabled = node => visible(node) && !node.disabled && node.getAttribute('aria-disabled') !== 'true';
  const nodes = selector => [...document.querySelectorAll(selector)].slice(0, 256);
  const isTrigger = node => {
    const label = websiteModelSafeTriggerLabel(node.getAttribute('aria-label')) || '';
    return provider === 'chatgpt' ? label === 'Select ChatGPT model'
      : provider === 'gemini' ? label.startsWith('Open mode picker, currently ')
        : /^Model: (?:Sonnet|Haiku|Opus|Fable) [0-9]+(?:\.[0-9]+)?(?: (?:Low|Medium|High|Extra|Extended|Max))?$/.test(label);
  };
  const triggerScan = nodes('button[aria-label], [role="button"][aria-label]');
  const triggers = triggerScan.filter(node => physical(node) && outside(node) && isTrigger(node));
  const triggerCandidates = nodes('button[aria-label], [role="button"][aria-label]').filter(node => physical(node) && outside(node)
    && /^(?:Select ChatGPT model(?:$|[ ,])|Open mode picker(?:$|[ ,])|Model: )/.test(websiteModelNormalize(node.getAttribute('aria-label'))));
  const trigger = triggers.length === 1 ? triggers[0] : null;
  const physicalMenus = nodes('[role="menu"], [role="listbox"], [role="dialog"]').filter(node => physical(node) && outside(node));
  const allMenus = physicalMenus.filter(visible);
  const associated = owner => allMenus.filter(menu => {
    const control = owner?.getAttribute('aria-controls'), ownerID = owner?.getAttribute('id');
    return !!owner && (control && control.length <= 256 && !/\s/.test(control) && menu.getAttribute('id') === control
      || ownerID && ownerID.length <= 256 && !/\s/.test(ownerID) && menu.getAttribute('aria-labelledby') === ownerID);
  });
  const topMenus = trigger ? associated(trigger) : [];
  const topMenu = topMenus.length === 1 ? topMenus[0] : null;
  const geminiAuto = provider === 'gemini' && trigger?.getAttribute('aria-label') === 'Open mode picker, currently Auto';
  const named = (node, value) => {
    if (provider === 'chatgpt') return websiteModelNormalize(node.getAttribute('aria-label') || node.innerText || node.textContent) === value;
    const aria = websiteModelNormalize(node.getAttribute('aria-label'));
    if (aria) return aria === value;
    const leaves = [node, ...node.querySelectorAll('span, div, p')].slice(0, 128)
      .filter(leaf => leaf.childElementCount === 0 && visible(leaf) && outside(leaf)
        && websiteModelNormalize(leaf.textContent) === value);
    return leaves.length === 1;
  };
  const secondaries = topMenu && provider !== 'gemini' ? [...topMenu.querySelectorAll('button, [role="menuitem"]')].slice(0, 256)
    .filter(node => enabled(node) && outside(node) && (provider === 'chatgpt' || node.getAttribute('aria-haspopup') === 'menu')
      && node.closest('[role="menu"], [role="listbox"], [role="dialog"]') === topMenu
      && named(node, provider === 'chatgpt' ? 'Select model' : 'More models')) : [];
  const secondary = secondaries.length === 1 ? secondaries[0] : null;
  const nestedMenus = secondary ? associated(secondary) : [];
  const nestedMenu = nestedMenus.length === 1 ? nestedMenus[0] : null;
  const menus = [topMenu, nestedMenu].filter(Boolean);
  const family = node => {
    if (!physical(node) || !outside(node)) return null;
    // The primary family leaf is distinct from descriptions, departure badges
    // and effort controls. Never infer a model from the option's combined text.
    const leaves = [node, ...node.querySelectorAll('span, div, p')].slice(0, 256)
      .filter(leaf => leaf.childElementCount === 0 && visible(leaf) && outside(leaf));
    const labels = [...new Set(leaves.map(leaf => websiteModelFamilyLabel(provider, leaf.textContent)).filter(Boolean))];
    const aria = websiteModelFamilyLabel(provider, node.getAttribute('aria-label'));
    if (aria) labels.push(aria);
    const unique = [...new Set(labels)];
    return unique.length === 1 ? { key: unique[0], label: unique[0] } : null;
  };
  const choices = [], controls = [];
  let indicatorInvalid = false, indicatorScope = false;
  for (const menu of menus) {
    const selector = '[role="menuitemradio"], [role="radio"], [role="option"]'
      + (provider === 'gemini' ? ', [role="menuitem"]' : '');
    const options = [...menu.querySelectorAll(selector)].slice(0, 128);
    for (const option of options) {
      if (!enabled(option) || !outside(option) || option.closest('[role="menu"], [role="listbox"], [role="dialog"]') !== menu) continue;
      // An enabled menu action can advertise a model name without being a
      // selectable model. Claude rows must expose an actual checked/selected state.
      if (provider === 'claude') {
        const state = option.getAttribute(option.getAttribute('role') === 'option' ? 'aria-selected' : 'aria-checked');
        if (state !== 'true' && state !== 'false') continue;
      }
      const upgrades = [option, ...option.querySelectorAll('span, div, button, a')].slice(0, 128)
        .some(node => physical(node) && /^(?:Upgrade|Upgrade to .+|Locked|Unavailable)$/.test(websiteModelNormalize(node.getAttribute('aria-label') || node.textContent)));
      // Purchase labels may use any element tag. Text must come from
      // visible descendants of this exact row/menu; ancestor innerText can
      // include aria-hidden/inert labels or a nested foreign option.
      const purchaseScope = node => visible(node) && outside(node)
        && node.closest(selector) === option
        && node.closest('[role="menu"], [role="listbox"], [role="dialog"]') === menu;
      const purchaseLabel = node => {
        if (!purchaseScope(node)) return false;
        const aria = node.getAttribute('aria-label');
        if (aria && /^Buy credits$/.test(websiteModelNormalize(aria))) return true;
        let remaining = 128, text = '', complete = true;
        const visit = (current, depth) => {
          if (!complete) return;
          if (--remaining < 0 || depth > 32) { complete = false; return; }
          if (current.nodeType === 3) {
            text += current.textContent || '';
            if (text.length > 256) complete = false;
          } else if (current.nodeType === 1 && purchaseScope(current)) {
            if (current.tagName === 'BR') text += '\n';
            for (const child of current.childNodes) visit(child, depth + 1);
          }
        };
        visit(node, 0);
        return complete && /^Buy credits$/.test(websiteModelNormalize(text));
      };
      const creditsRequired = provider === 'claude'
        && [option, ...option.querySelectorAll('*')].slice(0, 128).some(purchaseLabel);
      if (upgrades || creditsRequired) continue;
      const choice = family(option);
      // Gemini also selects a separate thinking-effort row in this menu.
      // Its indicator neither proves nor invalidates the model selection.
      // Keep unknown selected rows subject to the ambiguity checks below.
      if (provider === 'gemini' && !choice && option.getAttribute('role') === 'menuitem'
          && ['Low', 'High'].some(label => named(option, label))) continue;
      // Auto opens the family picker but never proves an explicit model. Any named
      // selection reported while the trigger still says Auto is contradictory.
      if (geminiAuto && !choice && option.getAttribute('role') === 'menuitem' && named(option, 'Auto')) continue;
      let indicatorSelected = false;
      if (provider === 'gemini' && option.getAttribute('role') === 'menuitem') {
        const markers = [...option.querySelectorAll('[aria-label="Selected"]')].slice(0, 128)
          .filter(marker => marker.closest('[role="menuitem"], [role="menuitemradio"], [role="radio"], [role="option"]') === option);
        const selectedClass = option.classList.contains('selected');
        indicatorScope ||= !!choice || selectedClass || markers.length > 0;
        indicatorSelected = !!choice && selectedClass && markers.length === 1 && visible(markers[0]) && outside(markers[0])
          && option.getAttribute('aria-checked') === null && option.getAttribute('aria-selected') === null;
        if ((selectedClass || markers.length > 0) && !indicatorSelected) indicatorInvalid = true;
      }
      if (choice) { choices.push(choice); controls.push({ choice, node: option, indicatorSelected }); }
    }
  }
  const duplicate = choices.some((choice, index) => choices.some((other, otherIndex) => otherIndex !== index && other.key === choice.key));
  const checked = controls.filter(control => control.node.getAttribute('role') === 'menuitem'
    ? control.indicatorSelected : control.node.getAttribute('role') === 'option'
      ? control.node.getAttribute('aria-selected') === 'true' : control.node.getAttribute('aria-checked') === 'true');
  const header = trigger && visible(trigger) ? family(trigger) : null;
  const menuSelected = checked.length === 1 ? checked[0].choice : null;
  const conflicting = geminiAuto ? !!header || !!menuSelected : !!header && !!menuSelected && !websiteModelChoiceEqual(header, menuSelected);
  const selectionAmbiguous = checked.length > 1;
  const selected = !duplicate && !conflicting && !indicatorInvalid && !selectionAmbiguous
    ? menuSelected || (!indicatorScope ? header : null) : null;
  const evidence = selected ? { selected, verification: 'website_selection', source: menuSelected
    ? checked[0].indicatorSelected ? 'selected_model_indicator' : 'checked_model_option' : 'model_picker_label' } : null;
  return { provider, trigger, triggerCount: triggers.length, triggerCandidates, topMenu, secondary, nestedMenu, menus, allMenus, physicalMenus, choices: duplicate ? [] : choices,
    controls: duplicate ? [] : controls, selected, evidence, duplicate, conflicting, indicatorInvalid, selectionAmbiguous,
    navigationAmbiguous: secondaries.length > 1, physical, visible, enabled, family, triggerScan, outside };
}
// Gemini can open a periodic-table picker from the same model button. Its
// element tiles do not establish a versioned model. Switch only its scoped
// view control, then require the ordinary associated menu and checked row.
function websiteGeminiCompactControl(state) {
  if (state.provider !== 'gemini') return null;
  const grids = [...document.querySelectorAll('compact-periodic-picker')].filter(state.visible);
  if (grids.length !== 1 || !state.outside(grids[0])) return null;
  const grid = grids[0], popover = grid.closest('.periodic-compact'), pane = grid.closest('.cdk-overlay-pane');
  if (!pane || !popover || !pane.contains(popover) || !popover.classList.contains('popover-menu')
    || popover.getAttribute('data-test-id') === null) return null;
  const buttons = [...grid.querySelectorAll('button')].filter(node => node.classList.contains('list-view-btn'));
  return buttons.length === 1 && state.enabled(buttons[0]) && state.outside(buttons[0]) ? buttons[0] : null;
}
function websiteClaudeRememberModelTrigger(provider, trigger, owner, url) {
  if (provider !== 'claude') return;
  try {
    if (!trigger || typeof owner !== 'string' || !/^[a-f0-9-]{36}$/i.test(owner)
      || globalThis.__computaModelOwner !== owner || document.URL !== url) return;
    // Reference written only after an existing positive proof, for diagnostics
    // and detached-node wait eligibility. Never selection, response, action,
    // or cleanup authority: a replacement still requires fresh current proof.
    globalThis.__computaClaudeLastModelTrigger = { node: trigger, owner, document, url };
  } catch { /* Diagnostics cannot change the already evaluated proof. */ }
}
function websiteClaudeModelTriggerDiagnostic(state) {
  const empty = scope => ({ kind: 'claude_last_model_trigger_v1', scope,
    connected: null, physical: null, visible: null, nodeKind: null, labelKind: null,
    authored: null, inTriggerScan: null, triggerScanAtLimit: null });
  try {
    const record = globalThis.__computaClaudeLastModelTrigger;
    if (!record) return empty('missing');
    if (typeof record.owner !== 'string' || !/^[a-f0-9-]{36}$/i.test(record.owner)
      || record.owner !== globalThis.__computaModelOwner || record.document !== document || record.url !== document.URL)
      return empty('different_context');
    const node = record.node;
    if (!node || typeof node.getAttribute !== 'function' || typeof node.closest !== 'function') return empty('unavailable');
    const raw = node.getAttribute('aria-label');
    const label = typeof raw === 'string' && raw.length <= 512 ? websiteModelNormalize(raw) : null;
    const labelKind = raw == null || label === '' ? 'missing'
      : label?.startsWith('Model: ') && websiteModelSafeTriggerLabel(label) ? 'recognized'
      : label?.startsWith('Model: ') ? 'known_prefix_unrecognized' : 'other';
    return { kind: 'claude_last_model_trigger_v1', scope: 'same_context',
      connected: node.isConnected === true, physical: state.physical(node), visible: state.visible(node),
      nodeKind: node.tagName === 'BUTTON' ? 'button' : node.getAttribute('role') === 'button' ? 'role_button' : 'other',
      labelKind, authored: !state.outside(node),
      inTriggerScan: state.triggerScan.includes(node), triggerScanAtLimit: state.triggerScan.length === 256 };
  } catch { return empty('unavailable'); }
}
// Failure-only structural inventory. These sampled DOM facts are not ownership,
// model, completion or cleanup evidence. Never read text, arbitrary classes or
// attribute values into the result; a failed read preserves the original error.
function websiteClaudeRemountSurfaceDiagnostic(guard) {
  try {
    if (typeof guard !== 'function' || guard() !== true) return null;
    const limit = 64;
    const physical = node => !!node && node.isConnected === true && node.getClientRects().length > 0
      && !['hidden', 'collapse'].includes(getComputedStyle(node).visibility);
    const visible = node => physical(node) && !node.closest('[hidden], [inert], [aria-hidden="true"]');
    const enabled = node => visible(node) && !node.disabled && node.getAttribute('aria-disabled') !== 'true';
    // Only fixed selector queries; do not enumerate the whole document or its text.
    const scan = (selector, scope = document) => {
      const matches = scope.querySelectorAll(selector), nodes = [];
      for (let index = 0; index < Math.min(matches.length, limit); index++) nodes.push(matches[index]);
      return { nodes, truncated: matches.length > limit };
    };
    const counts = sample => ({ sampled: sample.nodes.length, truncated: sample.truncated,
      physical: sample.nodes.filter(physical).length, visible: sample.nodes.filter(visible).length,
      enabled: sample.nodes.filter(enabled).length });
    const number = (value, min = 0) => typeof value === 'number' && Number.isFinite(value)
      ? { value: Math.max(min, Math.min(100_000, Math.trunc(value))), saturated: value < min || value > 100_000 }
      : { value: null, saturated: false };
    const enumValue = (value, allowed) => value == null ? 'unavailable' : allowed.includes(value) ? value : 'other';
    // CharacterData.length supplies UTF-16 occupancy without concatenating or
    // reading page text. Both traversal and sum are capped, including deep trees.
    const textNodes = root => {
      const stack = [{ node: root, index: 0 }];
      let utf16Units = 0, saturated = false, nodesVisited = 0, truncated = false;
      while (stack.length) {
        const frame = stack.at(-1), children = frame.node.childNodes;
        if (frame.index >= children.length) { stack.pop(); continue; }
        if (nodesVisited === limit) { truncated = true; break; }
        const child = children[frame.index++]; nodesVisited++;
        if (child.nodeType === 3) {
          const length = child.length;
          if (!Number.isSafeInteger(length) || length < 0) throw new Error('text_length_unavailable');
          saturated = saturated || utf16Units + length > 180_201;
          utf16Units = Math.min(180_201, utf16Units + length);
        } else if (child.nodeType === 1) stack.push({ node: child, index: 0 });
      }
      return { utf16Units, saturated, nodesVisited, truncated };
    };
    const shape = node => {
      const tag = node.tagName?.toLowerCase(), role = node.getAttribute('role'), testID = node.getAttribute('data-testid');
      return { tag: ['div', 'span', 'p', 'section', 'article', 'main', 'form', 'button', 'pre', 'code', 'h2', 'svg'].includes(tag) ? tag : 'other',
        role: role === null ? 'absent' : ['article', 'group', 'main', 'log', 'feed', 'region', 'presentation', 'status', 'button', 'textbox'].includes(role) ? role : 'other',
        testID: testID === null ? 'absent' : ['assistant-message', 'user-message', 'message-actions', 'action-bar-copy',
          'response-status-announcer', 'chat-input', 'chat-input-send'].includes(testID) ? testID : 'other',
        replyText: node.getAttribute('data-perf-reply-text') !== null,
        physical: physical(node), visible: visible(node), textNodes: textNodes(node) };
    };
    const labeled = scan('button[aria-label], [role="button"][aria-label]');
    const prefix = [], kinds = { recognized: 0, known_prefix_unrecognized: 0, other: 0 };
    for (const node of labeled.nodes) {
      const raw = node.getAttribute('aria-label');
      // Limit normalization work; oversized labels can establish only a literal
      // known prefix, never a recognized model. No label bytes leave this scope.
      const label = typeof raw === 'string' && raw.length <= 512 ? websiteModelNormalize(raw) : null;
      const knownPrefix = label?.startsWith('Model: ') || typeof raw === 'string' && raw.startsWith('Model: ');
      const kind = knownPrefix ? label && websiteModelSafeTriggerLabel(label) ? 'recognized' : 'known_prefix_unrecognized' : 'other';
      kinds[kind]++;
      if (knownPrefix) prefix.push(node);
    }
    const roots = scan('[data-testid="assistant-message"]');
    const rootSamples = roots.nodes.slice(0, 2).map(node => {
      const children = node.children, samples = [];
      for (let index = 0; index < Math.min(children.length, 6); index++) samples.push(shape(children[index]));
      return { ...shape(node), childrenSampled: samples.length, childrenTruncated: children.length > 6, children: samples };
    });
    const result = { kind: 'claude_remount_surface_v1', scanLimit: limit,
      document: { hidden: typeof document.hidden === 'boolean' ? document.hidden : null,
        visibility: enumValue(document.visibilityState, ['visible', 'hidden', 'prerender']),
        ready: enumValue(document.readyState, ['loading', 'interactive', 'complete']),
        width: number(window.innerWidth), height: number(window.innerHeight),
        scrollX: number(window.scrollX, -100_000), scrollY: number(window.scrollY, -100_000) },
      composers: counts(scan('[data-testid="chat-input"][contenteditable="true"][role="textbox"]')),
      stopButtons: counts(scan('button[aria-label="Stop response"]')),
      sendButtons: counts(scan('button[aria-label="Send message"]')),
      modelControls: { labeledScan: counts(labeled), labelKinds: kinds, prefix: counts({ nodes: prefix, truncated: labeled.truncated }) },
      responseRoots: { ...counts(roots), shapesTruncated: roots.truncated || roots.nodes.length > 2, shapes: rootSamples },
      renderedReplies: counts(scan('[data-testid="assistant-message"] [data-perf-reply-text]')),
      replyTextNodes: counts(scan('[data-perf-reply-text]')) };
    return guard() === true ? result : null;
  } catch { return null; }
}
function websiteModelDiagnostic(state, readObservation = null) {
  const allowedTags = ['button', 'div', 'span', 'p', 'ul', 'li', 'dialog', 'section', 'svg', 'path', 'mat-icon'];
  const allowedRoles = ['button', 'menu', 'menuitem', 'menuitemradio', 'radio', 'listbox', 'option', 'dialog'];
  const shape = node => ({ tag: allowedTags.includes(node.tagName.toLowerCase()) ? node.tagName.toLowerCase() : 'other',
    role: allowedRoles.includes(node.getAttribute('role')) ? node.getAttribute('role') : null,
    visible: state.visible(node), enabled: state.enabled(node),
    attributeNames: [...node.attributes].map(attribute => attribute.name)
      .filter(name => /^(?:aria-(?:controls|label|labelledby|describedby|checked|selected|expanded|disabled|haspopup|hidden)|data-(?:testid|test-id|model-id|model-slug|model|state)|id|role|class)$/.test(name)).slice(0, 16),
    classes: [...node.classList].filter(name => /^[A-Za-z0-9_-]{1,48}$/.test(name)).slice(0, 6),
    popupRole: ['menu', 'listbox', 'dialog', 'true'].includes(node.getAttribute('aria-haspopup')) ? node.getAttribute('aria-haspopup') : null,
    controlsAssociated: !!node.getAttribute('aria-controls') && state.allMenus.some(menu => menu.getAttribute('id') === node.getAttribute('aria-controls')),
    checked: node.getAttribute('aria-checked') === 'true', selected: node.getAttribute('aria-selected') === 'true',
    checkedAttribute: ['true', 'false', 'mixed'].includes(node.getAttribute('aria-checked')) ? node.getAttribute('aria-checked') : null,
    dataState: ['checked', 'unchecked', 'open', 'closed'].includes(node.getAttribute('data-state')) ? node.getAttribute('data-state') : null,
    primaryFamily: state.family(node)?.label || null });
  const navigationCandidates = state.menus.flatMap(menu => [...menu.querySelectorAll('button, [role="menuitem"], [aria-haspopup]')].slice(0, 64))
    .map(node => ({ node, labels: [node, ...node.querySelectorAll('span, div')].slice(0, 64)
      .filter(leaf => leaf.childElementCount === 0).map(leaf => websiteModelNormalize(leaf.textContent))
      .filter(label => ['Select model', 'More models'].includes(label)) }))
    .filter(candidate => candidate.labels.length);
  const rawOptions = state.menus.flatMap(menu => [...menu.querySelectorAll('[role="menuitem"], [role="menuitemradio"], [role="radio"], [role="option"]')].slice(0, 128)
    .filter(node => node.closest('[role="menu"], [role="listbox"], [role="dialog"]') === menu));
  const rawOptionShape = node => {
    const contents = [node, ...node.querySelectorAll('span, div, p')].slice(0, 128);
    const contentShape = child => {
      const result = shape(child);
      return { tag: result.tag, role: result.role, attributeNames: result.attributeNames.slice(0, 6), classes: result.classes.slice(0, 3) };
    };
    const recognizedContainers = contents.filter(child => state.physical(child)
      && websiteModelFamilyLabel(state.provider, child.textContent)).slice(0, 4)
      .map(child => ({ ...contentShape(child), family: websiteModelFamilyLabel(state.provider, child.textContent),
        childElementCount: Math.min(child.childElementCount, 16) }));
    const selectedMarkers = [node, ...node.querySelectorAll('span, div, svg, mat-icon, [aria-label]')].slice(0, 128)
      .filter(child => child.getAttribute('aria-label') === 'Selected'
        || child.childElementCount === 0 && websiteModelNormalize(child.textContent) === 'Selected')
      .slice(0, 3).map(child => ({ ...contentShape(child), kind: 'selected_label' }));
    return { ...shape(node), recognizedContainers, selectedMarkers };
  };
  const rawFamilySummary = rawOptions.slice(0, 16).map(node => {
    const result = rawOptionShape(node);
    return { role: result.role, visible: result.visible, enabled: result.enabled, checkedAttribute: result.checkedAttribute,
      primaryFamily: result.primaryFamily, recognizedFamily: result.recognizedContainers[0]?.family || null,
      selectedMarkerCount: result.selectedMarkers.length, dataState: result.dataState };
  });
  const diagnostic = { kind: 'model_picker_structure', provider: state.provider, triggerCount: state.triggerCount,
    trigger: state.trigger ? shape(state.trigger) : null,
    triggerCandidates: state.triggerCandidates.slice(0, 4).map(node => ({ ...shape(node),
      labelKind: websiteModelNormalize(node.getAttribute('aria-label')).startsWith('Open mode picker') ? 'gemini_mode_picker'
        : websiteModelNormalize(node.getAttribute('aria-label')).startsWith('Model: ') ? 'claude_model_picker' : 'chatgpt_model_picker',
      safeLabel: websiteModelSafeTriggerLabel(node.getAttribute('aria-label')),
      labelLength: Math.min(websiteModelNormalize(node.getAttribute('aria-label')).length, 256) })),
    associatedMenus: state.menus.map(shape), duplicate: state.duplicate, conflicting: state.conflicting,
    indicatorInvalid: state.indicatorInvalid, selectionAmbiguous: state.selectionAmbiguous, navigationAmbiguous: state.navigationAmbiguous,
    rawOptionCount: rawOptions.length, rawFamilySummary, rawOptions: rawOptions.slice(0, 12).map(rawOptionShape),
    navigationCandidates: navigationCandidates.slice(0, 4).map(candidate => ({ ...shape(candidate.node), navigationLabel: candidate.labels[0] })),
    unassociatedMenus: state.trigger ? state.allMenus.filter(menu => !state.menus.includes(menu)).slice(0, 4)
      .map(menu => ({ ...shape(menu), primaryFamily: null,
        descendants: [...menu.querySelectorAll('button, [role="menuitem"], [role="menuitemradio"], [role="radio"], [role="option"]')].slice(0, 8)
          .map(node => ({ ...shape(node), primaryFamily: null })) })) : [],
    candidates: state.controls.slice(0, 16).map(control => shape(control.node)) };
  if (readObservation) {
    diagnostic.readStage = readObservation.readStage;
    diagnostic.readAttempt = readObservation.readAttempt;
    diagnostic.readContext = readObservation.readContext;
    if (state.provider === 'claude' && readObservation.remountObservation)
      diagnostic.remountObservation = readObservation.remountObservation;
  }
  if (state.provider === 'claude') diagnostic.lastModelTrigger = websiteClaudeModelTriggerDiagnostic(state);
  if (state.provider === 'chatgpt') {
    diagnostic.chatPower = state.powerDiagnostic;
    if (readObservation?.powerTransition) diagnostic.powerTransition = { ...readObservation.powerTransition };
    const pin = globalThis.__computaChatPresetPin;
    diagnostic.chatPin = {
      present: !!pin, invalidated: pin?.invalidated === true,
      invalidationReason: ['header_replaced', 'header_mutation', 'semantic_mutation'].includes(pin?.invalidationReason)
        ? pin.invalidationReason : null,
      sameHeader: !!pin?.headerTrigger && pin.headerTrigger === state.trigger,
      headerConnected: pin?.headerTrigger?.isConnected === true,
      semantic: pin?.invalidationReason === 'semantic_mutation'
        && ['aria-valuenow', 'aria-checked'].includes(pin?.invalidationFacts?.attribute)
        && ['nodeConnected', 'attributePresent', 'currentMatches', 'oldMatches']
          .every(key => typeof pin.invalidationFacts[key] === 'boolean')
        ? { attribute: pin.invalidationFacts.attribute,
          nodeConnected: pin.invalidationFacts.nodeConnected, attributePresent: pin.invalidationFacts.attributePresent,
          currentMatches: pin.invalidationFacts.currentMatches, oldMatches: pin.invalidationFacts.oldMatches } : null,
    };
    diagnostic.chatHeader = { canonicalRecognized: !!state.headerPower, closed: state.closedPresentation,
      openPresentationRecognized: state.headerPresentation,
      presentation: websiteChatHeaderPresentation(state.trigger?.innerText).kind,
      ordinal: state.headerPower ? websiteChatPowers.findIndex(power => power.key === state.headerPower.key) : null,
      menuMode: ['power', 'family', 'unknown', 'closed'].includes(state.mode) ? state.mode : 'unknown' };
    const header = state.trigger;
    const headerChildren = [];
    for (let index = 0; index < Math.min(header?.childNodes?.length || 0, 4); index++)
      headerChildren.push(header.childNodes[index]);
    diagnostic.chatHeader.textShape = {
      innerText: websiteChatHeaderTextShape(header?.innerText), textContent: websiteChatHeaderTextShape(header?.textContent),
      childCount: Math.min(header?.childNodes?.length || 0, 33),
      children: headerChildren.map(node => ({
        kind: node.nodeType === 1 ? 'element' : node.nodeType === 3 ? 'text' : 'other',
        tag: ['span', 'div', 'svg', 'path'].includes(node.tagName?.toLowerCase()) ? node.tagName.toLowerCase() : 'other',
        visible: node.nodeType === 1 ? state.visible(node) : null,
        text: websiteChatHeaderTextShape(node.textContent) })) };
    const readiness = readObservation?.headerReadiness;
    if ((readiness?.startedEmpty === true || readiness?.startedDisabled === true)
      && ['waiting', 'recognized', 'rejected'].includes(readiness.outcome))
      diagnostic.chatHeader.readiness = { ...(readiness.startedDisabled === true ? { startedDisabled: true } : { startedEmpty: true }), outcome: readiness.outcome,
        reason: ['ownership_changed', 'state_changed', 'unknown_header', 'deadline', 'clock_failed', 'native_deadline',
          'fresh_context', 'prior_pin', 'attempt_identity', 'attempt_state', 'prior_effect',
          'composer_unavailable', 'trigger_parent_missing', 'composer_not_empty', 'passive_editor_changed', 'ancestor_limit'].includes(readiness.reason)
          ? readiness.reason : null };
    const facts = readObservation?.initialReadinessFacts;
    if (diagnostic.chatHeader.readiness && facts) {
      const safe = {};
      if (['absent', 'unchecked', 'invalid', 'expired', 'over_budget', 'within_budget'].includes(facts.nativeDeadline))
        safe.nativeDeadline = facts.nativeDeadline;
      for (const key of ['candidateCount', 'enabledCount', 'physicalCount', 'visibleCount'])
        if (Number.isInteger(facts[key]) && facts[key] >= 0 && facts[key] <= 3) safe[key] = facts[key];
      const c = facts.composer;
      if (c && ['textarea', 'contenteditable', 'other'].includes(c.kind)
        && ['empty', 'line_feed', 'other', 'unavailable'].includes(c.rendered)
        && ['absent', 'auto', 'other'].includes(c.paragraphDir)
        && ['literalEmpty', 'prosemirror', 'soleParagraph', 'soleBR', 'trailingBreak'].every(key => typeof c[key] === 'boolean')
        && Number.isInteger(c.childCount) && c.childCount >= 0 && c.childCount <= 3
        && ['paragraphChildCount', 'paragraphAttributeCount'].every(key => c[key] === null
          || Number.isInteger(c[key]) && c[key] >= 0 && c[key] <= 3)
        && Array.isArray(c.childTags) && c.childTags.length <= 3
        && c.childTags.every(tag => ['text', 'p', 'br', 'span', 'div', 'other'].includes(tag)))
        safe.composer = Object.fromEntries(['kind', 'rendered', 'literalEmpty', 'prosemirror', 'childCount', 'childTags',
          'soleParagraph', 'paragraphChildCount', 'paragraphAttributeCount', 'paragraphDir', 'soleBR', 'trailingBreak'].map(key => [key, c[key]]));
      diagnostic.chatHeader.initialReadiness = safe;
    }
  }
  const responseRoots = state.provider === 'chatgpt' ? chatGPTMessageRoots('assistant')
    : [...document.querySelectorAll(state.provider === 'claude' ? '[data-testid="assistant-message"]' : 'model-response')];
  const root = responseRoots.filter(node => state.physical(node)).at(-1);
  diagnostic.responseMetadata = root ? {
    present: true, tag: /^[A-Za-z][A-Za-z0-9-]{0,31}$/.test(root.tagName) ? root.tagName.toLowerCase() : 'other',
    modelAttributes: [...root.attributes].filter(attribute => /^[A-Za-z][A-Za-z0-9_:.-]{0,63}$/.test(attribute.name) && /model/i.test(attribute.name))
      .slice(0, 8).map(attribute => ({ name: attribute.name,
        recognizedFamily: websiteModelFamilyLabel(state.provider, attribute.value),
        valueLength: Math.min((attribute.value || '').length, 512) }))
  } : { present: false, modelAttributes: [] };
  while (JSON.stringify(diagnostic).length > 8_192) {
    const last = diagnostic.unassociatedMenus.at(-1);
    if (last?.descendants.length) last.descendants.pop();
    else if (diagnostic.unassociatedMenus.length) diagnostic.unassociatedMenus.pop();
    else if (diagnostic.candidates.length) diagnostic.candidates.pop();
    else if (diagnostic.rawOptions.length) diagnostic.rawOptions.pop();
    else if (diagnostic.associatedMenus.length) diagnostic.associatedMenus.pop();
    else if (diagnostic.navigationCandidates.length) diagnostic.navigationCandidates.pop();
    else if (diagnostic.triggerCandidates.length) diagnostic.triggerCandidates.pop();
    else if (diagnostic.rawFamilySummary.length) diagnostic.rawFamilySummary.pop();
    else break;
  }
  return diagnostic;
}
function websiteModelDismissOwnedPicker(provider, trigger, menu) {
  if (provider === 'chatgpt' || provider === 'claude') {
    if (typeof window.KeyboardEvent !== 'function' || !menu?.dispatchEvent) return false;
    // Selection may already be closing this popup. A trigger toggle could
    // reopen it; Escape only dismisses the exact associated popup. The caller
    // still requires observed physical closure and the same restored trigger.
    menu.dispatchEvent(new window.KeyboardEvent('keydown', { key: 'Escape', code: 'Escape', bubbles: true, cancelable: true }));
  } else trigger.click();
  return true;
}
function websiteModelGuard(state, expected) {
  if (expected == null) return null;
  if (!websiteModelChoiceValid(expected)) return { error: 'model_unverified' };
  if (!state.selected) return { error: 'model_unverified', modelDiagnostic: websiteModelDiagnostic(state) };
  if (!websiteModelChoiceEqual(state.selected, expected)) return { error: 'model_mismatch', modelEvidence: state.evidence };
  return null;
}
function websiteModelWaitForChange(until, condition, phase = 'model_wait', onClockFailure = null, observeEditorControls = false) {
  if (condition()) return Promise.resolve(true);
  websiteModelDiagnosticPhase(phase);
  return new Promise(resolve => {
    let finished = false, timer;
    const observer = new MutationObserver(() => { if (condition()) finish(true); });
    const finish = changed => {
      if (finished) return;
      finished = true;
      observer.disconnect?.();
      if (typeof clearTimeout === 'function') clearTimeout(timer);
      websiteModelDiagnosticPhase('model_wait_done');
      resolve(changed);
    };
    observer.observe(document.documentElement || document, { subtree: true, childList: true, characterData: true,
      attributes: true, attributeFilter: ['aria-expanded', 'aria-hidden', 'aria-controls', 'aria-labelledby', 'aria-checked',
        'aria-selected', 'aria-valuenow', 'aria-valuemin', 'aria-valuemax', 'aria-label', 'aria-disabled', 'disabled', 'data-state', 'role', 'class', 'style', 'hidden', 'inert',
        ...(observeEditorControls === true ? ['id', 'contenteditable', 'data-testid'] : [])] });
    const milliseconds = Math.max(1, Math.min(10_000, Math.ceil(until - Date.now())));
    const clock = window.webkit?.messageHandlers?.computaModelClock;
    if (clock && typeof input?.operationID === 'string') {
      try {
        // A native reply expires this wait only. All existing conditions and
        // model/owner guards must still supply their own positive proof.
        Promise.resolve(clock.postMessage({ ownerToken: input.ownerToken,
          operationID: input.operationID, milliseconds })).then(() => finish(false), () => {
            if (!finished) { onClockFailure?.(); finish(false); }
          });
      } catch { onClockFailure?.(); finish(false); }
    } else {
      // Standalone fixtures and nonnative adapters retain the bounded fallback.
      timer = setTimeout(() => finish(false), milliseconds);
    }
    if (condition()) finish(true); // A synchronous mount cannot fall between read and arm.
  });
}
async function websiteModelSettleSelection(provider, attempt, freshGuard, until) {
  let readStage = 'selection_close_requested';
  const current = () => websiteModelPickerState(provider);
  const unchanged = () => window === window.top && document.URL === attempt.selectionURL
    && location.origin === attempt.selectionOrigin && globalThis.__computaModelOwner === attempt.selectionOwner
    && typeof freshGuard === 'function' && freshGuard(false) === true;
  const closed = () => {
    const state = current();
    return unchanged() && freshGuard() === true && state.triggerCount === 1
      && state.trigger === attempt.selectionTrigger && state.enabled(state.trigger)
      && !state.topMenu && state.allMenus.length === 0
      && [null, 'false'].includes(state.trigger.getAttribute('aria-expanded'))
      && [null, 'closed'].includes(state.trigger.getAttribute('data-state'));
  };
  const failure = () => {
    const state = current();
    return { error: 'model_unverified', modelDiagnostic: websiteModelDiagnostic(state, { readStage,
      readAttempt: { primaryOpened: false, secondaryOpened: false, closeAttempted: attempt.selectionCloseAttempted === true, observedProof: false,
        sameTrigger: state.trigger === attempt.selectionTrigger, popupStillAssociated: !!state.topMenu } }) };
  };
  // A failed or interrupted commit observation cannot be replayed by another
  // pending-stage invocation. This state carries no selected-model evidence.
  if (attempt.settleAttempted) { readStage = 'selection_commit_unconfirmed'; return failure(); }
  attempt.settleAttempted = true;
  const state = current();
  if (!unchanged() || state.triggerCount !== 1 || state.trigger !== attempt.selectionTrigger || !state.physical(state.trigger)
    || state.trigger.disabled || state.trigger.getAttribute('aria-disabled') === 'true'
    || state.duplicate || state.conflicting || state.indicatorInvalid || state.selectionAmbiguous || state.navigationAmbiguous
    || state.allMenus.some(menu => !state.menus.includes(menu))) {
    readStage = 'selection_commit_unconfirmed'; return failure();
  }
  // ChatGPT can return from its family panel to the still-open power popup.
  // Dismiss only that exact associated parent, once, before the fresh read.
  if (state.topMenu) {
    if (attempt.selectionCloseAttempted) { readStage = 'selection_commit_unconfirmed'; return failure(); }
    attempt.selectionCloseAttempted = true;
    websiteModelTrackReadUI(state);
    if (!websiteModelDismissOwnedPicker(provider, state.trigger, state.nestedMenu || state.topMenu)) {
      readStage = 'selection_commit_unconfirmed'; return failure();
    }
  }
  const acknowledged = await websiteModelWaitForChange(until, () => !unchanged() || closed());
  if (!acknowledged || !closed()) { readStage = 'selection_commit_unconfirmed'; return failure(); }
  attempt.settled = true;
  return null;
}
function websiteModelTrackReadUI(state) {
  const previous = globalThis.__computaModelReadUI;
  const scope = previous?.until > Date.now() ? previous : { until: 0, roots: [], ids: [] };
  scope.until = Date.now() + 300;
  scope.provider = state.provider;
  for (const node of [state.trigger, state.secondary, ...state.menus].filter(Boolean)) {
    scope.roots = [...scope.roots.filter(previousNode => previousNode !== node), node].slice(-16);
    const controlled = node.getAttribute('aria-controls');
    if (controlled && controlled.length <= 256 && !/\s/.test(controlled))
      scope.ids = [...scope.ids.filter(previousID => previousID !== controlled), controlled].slice(-16);
  }
  globalThis.__computaModelReadUI = scope;
}
function websiteModelIgnoreOwnPickerMutation(record) {
  const scope = globalThis.__computaModelReadUI;
  if (!scope || scope.until < Date.now() || !record?.target) return false;
  const boundary = '[data-message-author-role], [data-markdown-text-style], [data-turn], [data-user-message-bubble], [data-testid="assistant-message"], [data-testid="user-message"], model-response, user-query';
  const target = record.target.nodeType === 1 ? record.target : record.target.parentElement;
  if (!target || target.closest?.(boundary)) return false;
  const belongs = node => !!node && scope.roots.some(root => root === node || root.contains(node));
  const controlledPortal = node => {
    const menu = node.closest?.('[role="menu"], [role="dialog"], [role="listbox"]');
    return !!menu && scope.ids.includes(menu.getAttribute('id'))
      && !menu.closest?.(boundary) && !menu.querySelector?.(boundary);
  };
  if (record.type === 'attributes') {
    // Real selection/fallback attributes and response content always wake the
    // native reader. Only this observation's menu visibility/chrome is omitted.
    if (!['aria-expanded', 'aria-hidden', 'aria-controls', 'aria-labelledby', 'class', 'style', 'hidden', 'inert', 'data-state'].includes(record.attributeName)) return false;
    const ownedChrome = belongs(target) || controlledPortal(target);
    if (scope.provider === 'gemini' && record.attributeName === 'class' && target.isConnected
      && target.getAttribute('role') === 'menuitem' && ownedChrome) {
      // Gemini's actual model rows use a selected token plus an aria-labelled
      // icon, not checked radios. Active/focus changes remain picker chrome.
      if (record.oldValue === undefined || /(?:^|\s)selected(?:\s|$)/.test(record.oldValue || '') !== target.classList.contains('selected')) return false;
    }
    // A newly mounted portal can deliver visibility records before the next
    // awaited read tracks its root. Its exact aria-controls ID owns only this
    // chrome; selected attributes and message boundaries still notify above.
    return ownedChrome || ['aria-hidden', 'inert', 'style'].includes(record.attributeName)
      && scope.roots.some(root => target.contains(root));
  }
  if (record.type !== 'childList') return false;
  const changed = [...(record.addedNodes || []), ...(record.removedNodes || [])];
  if (!changed.length) return false;
  const row = target.closest('[role="menuitem"]');
  if (scope.provider === 'gemini' && target.isConnected && row?.isConnected && belongs(row)
    && changed.some(node => node.nodeType === 1 && (node.getAttribute('aria-label') === 'Selected'
      || !!node.querySelector('[aria-label="Selected"]')))) return false;
  const portal = node => {
    if (node.nodeType !== 1 || node.closest?.(boundary) || node.querySelector?.(boundary)) return false;
    if (belongs(node)) return true;
    return [node, ...node.querySelectorAll('[role="menu"], [role="dialog"], [role="listbox"]')].slice(0, 64)
      .some(menu => scope.ids.includes(menu.getAttribute('id')));
  };
  return changed.every(node => portal(node) || belongs(target)
    && !(node.nodeType === 1 && (node.closest?.(boundary) || node.querySelector?.(boundary))));
}
function websiteModelHitTestTarget(node) {
  if (!node || typeof node.getBoundingClientRect !== 'function' || typeof document.elementFromPoint !== 'function') return false;
  try {
    const rect = node.getBoundingClientRect(), x = rect.left + rect.width / 2, y = rect.top + rect.height / 2;
    if (![rect.left, rect.top, rect.width, rect.height, x, y].every(Number.isFinite)
      || rect.width <= 0 || rect.height <= 0) return false;
    const hit = document.elementFromPoint(x, y);
    return !!hit && node.contains(hit);
  } catch { return false; }
}
async function websiteModelReadEvidence(provider, expected, openingRecovery = null, context = null) {
  websiteModelDiagnosticPhase('model_proof');
  if (provider === 'chatgpt') {
    if (!websiteChatPresetIntentValid(expected))
      return { error: 'model_unverified' };
    const result = await websiteChatObserveSelection(input, expected, null, null, context);
    return result.error ? result : { modelEvidence: result.modelEvidence };
  }
  if (!websiteModelChoiceValid(expected)) return { error: 'model_unverified' };
  const owner = globalThis.__computaModelOwner, url = document.URL;
  const recovery = provider === 'chatgpt' && openingRecovery?.attempt?.clicked === true
    && openingRecovery.attempt.settled === true && openingRecovery.attempt.completed !== true
    && typeof openingRecovery.guard === 'function' ? openingRecovery : null;
  const readDocument = document;
  let claudeRemountStarted = false, claudeRemountTrigger = null, remountObservation = null;
  const submittedReadIntact = () => {
    try { return context.claudeSubmittedReadGuard() === true; } catch { return false; }
  };
  const unchanged = () => window === window.top && document === readDocument && document.URL === url && globalThis.__computaModelOwner === owner
    && (!recovery || recovery.guard(false) === true) && (!claudeRemountStarted || submittedReadIntact());
  const detachedClaudeTrigger = () => {
    try {
      const record = globalThis.__computaClaudeLastModelTrigger;
      if (!record || typeof record !== 'object' || Object.keys(record).length !== 4
        || !['node', 'owner', 'document', 'url'].every(key => Object.getOwnPropertyDescriptor(record, key)?.value !== undefined)
        || record.owner !== owner || record.document !== readDocument || record.url !== url) return false;
      const node = record.node;
      return !!node && node.nodeType === 1 && typeof node.getAttribute === 'function'
        && typeof node.closest === 'function' && node.isConnected === false;
    } catch { return false; }
  };
  const remountProofError = current => {
    if (Date.now() >= until || !unchanged() || current.trigger !== claudeRemountTrigger
      || current.triggerScan.length >= 256 || current.triggerCount !== 1 || current.triggerCandidates.length !== 1 || current.triggerCandidates[0] !== current.trigger
      || current.duplicate || current.conflicting || current.indicatorInvalid || current.selectionAmbiguous || current.navigationAmbiguous
      || current.physicalMenus.length || current.allMenus.length || !current.enabled(current.trigger)
      || ![null, 'false'].includes(current.trigger.getAttribute('aria-expanded'))
      || ![null, 'closed'].includes(current.trigger.getAttribute('data-state')) || !current.evidence) return 'model_unverified';
    return websiteModelChoiceEqual(current.evidence.selected, expected) ? null : 'model_mismatch';
  };
  const until = recovery ? recovery.until : Date.now() + 1_800;
  let primaryOpened = false, secondaryOpened = false, closeAttempted = false, trigger = null, captured = null;
  const ownedMenus = new Set(), popupOwners = new Set(), ownedMenuIDs = new Set(), popupOwnerIDs = new Set();
  const rememberID = (set, value) => { if (value && value.length <= 256 && !/\s/.test(value)) set.add(value); };
  const trackOwnedMenus = current => {
    if (provider !== 'claude' || !current.trigger || current.triggerCount !== 1
      || trigger && current.trigger !== trigger) return;
    for (const menu of current.menus) { ownedMenus.add(menu); rememberID(ownedMenuIDs, menu.getAttribute('id')); }
    for (const owner of [current.trigger, current.secondary].filter(Boolean)) {
      popupOwners.add(owner);
      rememberID(popupOwnerIDs, owner.getAttribute('id'));
      rememberID(ownedMenuIDs, owner.getAttribute('aria-controls'));
    }
  };
  let readStage = 'initial_observation';
  let state = websiteModelPickerState(provider);
  const failure = error => {
    const current = websiteModelPickerState(provider);
    const selection = globalThis.__computaModelSelection;
    const selectionPresent = !!selection && typeof selection === 'object';
    return { error, modelDiagnostic: websiteModelDiagnostic(current, { readStage,
      readContext: {
        scope: ['action_precheck', 'action_final_guard', 'completed_selection', 'post_selection'].includes(context?.scope)
          ? context.scope : 'unknown',
        action: ['inspect', 'enableTemporary', 'prepare', 'insert', 'sendReady', 'submit', 'stop', 'discoverModels',
          'selectModel', 'modelDiagnostic', 'verifyModel'].includes(context?.action) ? context.action : 'unknown',
        selectionAttemptPresent: selectionPresent, selectionClicked: selectionPresent && selection.clicked === true,
        selectionSettled: selectionPresent && selection.settled === true, selectionCompleted: selectionPresent && selection.completed === true,
        recoveryEligible: !!recovery },
      ...(remountObservation ? { remountObservation } : {}),
      readAttempt: { primaryOpened, secondaryOpened, closeAttempted, observedProof: !!captured,
        sameTrigger: !trigger || current.trigger === trigger, popupStillAssociated: !!current.topMenu } }),
      ...(captured ? { modelEvidence: captured } : {}) };
  };
  const claudeComposerUnobstructed = current => {
    // Nonmodal ARIA alone cannot rule out an overlay. When another dialog
    // remains, require the actual composer to be exposed by a fresh hit-test.
    const composers = [...document.querySelectorAll('[data-testid="chat-input"][contenteditable="true"][role="textbox"]')].slice(0, 3)
      .filter(node => current.enabled(node) && !node.closest('[data-testid="assistant-message"], [data-testid="user-message"], [role="dialog"], dialog'));
    return composers.length === 1 && websiteModelHitTestTarget(composers[0]);
  };
  const pickerClosed = current => {
    // Claude may mount an unrelated nonmodal dialog while closing its picker.
    // Losing aria-controls is not closure: every exact popup observed in this
    // read must be physically hidden or disconnected before admitting proof.
    const popupsClosed = provider === 'claude' && ownedMenus.size > 0
      ? [...ownedMenus].every(menu => !current.physical(menu)) && !current.topMenu && !current.nestedMenu
        && current.physicalMenus.every(menu => {
          const labelledBy = menu.getAttribute('aria-labelledby') || '';
          const labels = labelledBy.trim() ? labelledBy.trim().split(/\s+/) : [];
          if (labelledBy.length > 1_024 || labels.length > 16 || labels.some(id => id.length > 256)) return false;
          return menu.getAttribute('role') === 'dialog' && menu.getAttribute('aria-modal') !== 'true'
            && !(menu.tagName.toLowerCase() === 'dialog' && menu.getAttribute('open') !== null)
            && !ownedMenuIDs.has(menu.getAttribute('id')) && !labels.some(id => popupOwnerIDs.has(id))
            && [...popupOwners].every(owner => {
              const controls = owner.getAttribute('aria-controls'), ownerID = owner.getAttribute('id');
              return !(controls && controls.length <= 256 && !/\s/.test(controls) && menu.getAttribute('id') === controls
                || ownerID && ownerID.length <= 256 && !/\s/.test(ownerID) && labels.includes(ownerID));
            });
        }) && (current.physicalMenus.length === 0 || claudeComposerUnobstructed(current))
      : current.allMenus.length === 0;
    return !!trigger && current.trigger === trigger && current.enabled(trigger) && popupsClosed
      && [null, 'false'].includes(trigger.getAttribute('aria-expanded'))
      && [null, 'closed'].includes(trigger.getAttribute('data-state'));
  };
  const waitForClosedPicker = async () => {
    const acknowledged = await websiteModelWaitForChange(until,
      () => !unchanged() || pickerClosed(websiteModelPickerState(provider)));
    const closed = acknowledged && unchanged() && pickerClosed(websiteModelPickerState(provider));
    readStage = closed ? 'close_acknowledged' : 'close_unconfirmed';
    return closed;
  };
  const closeOwned = async () => {
    const current = websiteModelPickerState(provider);
    if (!unchanged()) return false;
    // This new read-only branch must never dismiss or open a popup, even if
    // one appears after the replacement header was observed.
    if (claudeRemountStarted) return remountProofError(current) === null;
    if (!trigger || current.trigger !== trigger || !current.physical(trigger) || trigger.disabled
      || trigger.getAttribute('aria-disabled') === 'true') return false;
    if (!current.topMenu) {
      if (pickerClosed(current)) return true;
      readStage = 'close_settlement_pending';
      return waitForClosedPicker();
    }
    // This exact controlled picker may be aria-hidden while its modal portal is
    // open. Its previously verified association, not background text, owns close.
    if (closeAttempted) return false;
    closeAttempted = true; // A lost close acknowledgment cannot toggle this picker open again.
    readStage = 'close_requested';
    if (!websiteModelDismissOwnedPicker(provider, trigger, current.nestedMenu || current.topMenu)) return false;
    // Portal removal can precede the trigger's closing commit. Wait for both
    // observed states before another proof read may open this picker.
    return waitForClosedPicker();
  };
  try {
    // Claude can detach its model header after the acknowledged first Send.
    // A bounded, action-free DOM wait may observe its replacement, but never
    // promotes the remembered diagnostic node or a timer into model evidence.
    if (provider === 'claude' && context?.scope === 'action_precheck'
      && ['inspect', 'verifyModel'].includes(context.action) && typeof context.claudeSubmittedReadGuard === 'function'
      && !state.trigger && state.triggerCount === 0 && state.triggerCandidates.length === 0
      && state.triggerScan.length < 256 && detachedClaudeTrigger()) {
      claudeRemountStarted = true;
      readStage = 'trigger_remount_waiting';
      let rejection = null;
      // Losing absence eligibility is permanent for this read, but does not
      // reject a later exact header with ordinary fresh positive proof.
      let noOutputPendingEligible = input.allowClaudeModelObservationPending === true
        && context.action === 'inspect' && typeof context.claudeNoOutputPending === 'function';
      // Diagnostic rereads only. No extra observer, timer or action is installed,
      // and these snapshots never supply model, ownership or completion proof.
      const diagnosticStarted = Date.now();
      let observations = 0;
      const completionDiagnostic = () => {
        try { return context.claudeRemountCompletionDiagnostic?.() ?? null; } catch { return null; }
      };
      const entry = completionDiagnostic();
      const observeRemount = () => {
        observations = Math.min(observations + 1, 1_000);
        if (rejection) return true;
        if (!unchanged()) { rejection = 'model_unverified'; return true; }
        if (noOutputPendingEligible) {
          try {
            const absent = context.claudeNoOutputPending();
            if (!absent || typeof absent.busy !== 'boolean') noOutputPendingEligible = false;
          } catch { noOutputPendingEligible = false; }
        }
        const current = websiteModelPickerState(provider);
        if (current.triggerScan.length >= 256 || current.duplicate || current.conflicting || current.indicatorInvalid || current.selectionAmbiguous
          || current.navigationAmbiguous || current.physicalMenus.length || current.allMenus.length) {
          rejection = 'model_unverified'; return true;
        }
        if (!current.trigger && current.triggerCount === 0 && current.triggerCandidates.length === 0) return false;
        if (current.triggerCount !== 1 || current.triggerCandidates.length !== 1
          || current.triggerCandidates[0] !== current.trigger || !current.enabled(current.trigger)
          || ![null, 'false'].includes(current.trigger.getAttribute('aria-expanded'))
          || ![null, 'closed'].includes(current.trigger.getAttribute('data-state')) || !current.evidence) {
          rejection = 'model_unverified'; return true;
        }
        if (!websiteModelChoiceEqual(current.evidence.selected, expected)) {
          rejection = 'model_mismatch'; return true;
        }
        // Identity is pinned only after this current node provides exact proof;
        // the ordinary read below must independently observe it again.
        if (claudeRemountTrigger && claudeRemountTrigger !== current.trigger) {
          rejection = 'model_unverified'; return true;
        }
        claudeRemountTrigger = current.trigger;
        return true;
      };
      const changed = await websiteModelWaitForChange(until, observeRemount, 'model_wait',
        () => { rejection = 'model_unverified'; });
      if (!changed || Date.now() >= until || !observeRemount() || rejection) {
        // Only an expired absence observation may return no-output pending.
        // The native permission and fresh semantic callback cannot convert a
        // mismatch, clock error, popup or previously observed context loss.
        if (changed === false && !rejection && !claudeRemountTrigger && noOutputPendingEligible
          && input.allowClaudeModelObservationPending === true && context.scope === 'action_precheck'
          && context.action === 'inspect' && typeof context.claudeNoOutputPending === 'function'
          && unchanged() && detachedClaudeTrigger() && observeRemount() === false) {
          let pending = null;
          try { pending = context.claudeNoOutputPending(); } catch { /* Preserve failure. */ }
          if (pending && typeof pending.busy === 'boolean' && !rejection
            && unchanged() && detachedClaudeTrigger() && observeRemount() === false && !rejection && noOutputPendingEligible)
            return { claudeModelObservationPending: true };
        }
        readStage = rejection ? 'trigger_remount_rejected' : 'trigger_remount_timeout';
        try {
          const elapsed = Date.now() - diagnosticStarted;
          remountObservation = { kind: 'claude_remount_observation_v1',
            elapsedMs: Number.isFinite(elapsed) ? Math.max(0, Math.min(10_000, Math.floor(elapsed))) : null,
            observations, entry, terminal: completionDiagnostic(),
            surface: websiteClaudeRemountSurfaceDiagnostic(context.claudeSubmittedReadGuard) };
        } catch { /* Unavailable diagnostics cannot replace the original failure. */ }
        return failure(rejection || 'model_unverified');
      }
      readStage = 'trigger_remount_observed';
    }
    while (Date.now() < until) {
      if (!unchanged()) return recovery ? failure('model_unverified') : { error: 'document_changed', detail: 'owner_token' };
      state = websiteModelPickerState(provider);
      if (claudeRemountStarted) {
        const invalid = remountProofError(state);
        if (invalid) return failure(invalid);
      }
      trackOwnedMenus(state);
      websiteModelTrackReadUI(state);
      if (state.duplicate || state.conflicting || state.indicatorInvalid || state.selectionAmbiguous || state.navigationAmbiguous)
        return failure('model_unverified');
      if (state.evidence) {
        readStage = 'proof_observed';
        captured = state.evidence;
        trigger = trigger || state.trigger;
        if (!(await closeOwned()) || !unchanged() || recovery && recovery.guard() !== true) return failure('model_unverified');
        const after = websiteModelPickerState(provider);
        if (claudeRemountStarted) {
          const invalid = remountProofError(after);
          if (invalid) return failure(invalid);
        }
        if (after.selected && !websiteModelChoiceEqual(after.selected, captured.selected)) return failure('model_mismatch');
        if (websiteModelChoiceEqual(captured.selected, expected)) {
          websiteClaudeRememberModelTrigger(provider, trigger, owner, url);
          return { modelEvidence: captured };
        }
        return { error: 'model_mismatch', modelEvidence: captured };
      }
      if (!state.trigger || state.triggerCount !== 1) return failure('model_unverified');
      if (trigger && trigger !== state.trigger) return failure('model_unverified');
      trigger = state.trigger;
      if (!state.topMenu) {
        if (primaryOpened || !state.enabled(trigger) || state.allMenus.length || recovery && recovery.guard() !== true)
          return failure('model_unverified');
        primaryOpened = true;
        readStage = 'primary_open_requested';
        const mayOpenCompact = provider === 'gemini' && !document.querySelectorAll('compact-periodic-picker').length;
        trigger.click();
        const pickerMounted = () => {
          if (!unchanged()) return true;
          const current = websiteModelPickerState(provider);
          return !!current.topMenu || mayOpenCompact && !!websiteGeminiCompactControl(current);
        };
        let acknowledged = await websiteModelWaitForChange(recovery ? Math.min(until, Date.now() + 900) : until, pickerMounted);
        if (acknowledged && mayOpenCompact && unchanged()) {
          const current = websiteModelPickerState(provider), list = websiteGeminiCompactControl(current);
          if (list && !current.topMenu) {
            if (current.trigger !== trigger || current.triggerCount !== 1 || current.triggerCandidates.length !== 1
              || !current.enabled(trigger) || trigger.getAttribute('aria-expanded') !== 'true'
              || current.physicalMenus.length || current.duplicate || current.conflicting || current.indicatorInvalid)
              return failure('model_unverified');
            readStage = 'compact_list_requested';
            list.click();
            acknowledged = await websiteModelWaitForChange(until, () => !unchanged() || !!websiteModelPickerState(provider).topMenu);
          }
        }
        if (!acknowledged) {
          const current = websiteModelPickerState(provider);
          if (recovery && unchanged() && Date.now() < until && current.evidence) continue;
          // Only this fresh post-family read may recover a consumed chrome
          // opening. A timeout authorizes reinspection, never model proof.
          if (!recovery || !unchanged() || recovery.guard() !== true || Date.now() >= until || recovery.attempt.openingRecoveryAttempted
            || current.trigger !== trigger || trigger !== recovery.attempt.selectionTrigger || current.triggerCount !== 1
            || !current.enabled(trigger) || current.topMenu || current.allMenus.length
            || ![null, 'false'].includes(trigger.getAttribute('aria-expanded'))
            || ![null, 'closed'].includes(trigger.getAttribute('data-state'))
            || current.duplicate || current.conflicting || current.indicatorInvalid || current.selectionAmbiguous || current.navigationAmbiguous)
            return failure('model_unverified');
          recovery.attempt.openingRecoveryAttempted = true; // Claim once before the one extra chrome click.
          readStage = 'primary_open_recovery_requested';
          websiteModelTrackReadUI(current);
          trigger.click();
          if (!(await websiteModelWaitForChange(until, () => !unchanged() || !!websiteModelPickerState(provider).topMenu)))
            return failure('model_unverified');
        }
        if (!unchanged()) return failure('model_unverified');
        continue;
      }
      if (state.secondary && !state.nestedMenu) {
        if (secondaryOpened || !state.enabled(state.secondary)) return failure('model_unverified');
        secondaryOpened = true;
        readStage = 'secondary_open_requested';
        state.secondary.click();
        if (!(await websiteModelWaitForChange(until, () => {
          const current = websiteModelPickerState(provider);
          // The provider may replace the primary popup with its family menu.
          // Only the same association parser can supply actual checked proof.
          return !unchanged() || !!current.nestedMenu || !!current.evidence;
        })))
          return failure('model_unverified');
        continue;
      }
      return failure('model_unverified');
    }
    return failure('model_unverified');
  } finally {
    // Close only a popup associated with this observation's exact controlled
    // trigger. This never selects a family or replays a failed editor operation.
    if (!claudeRemountStarted && unchanged() && trigger && !closeAttempted) {
      const current = websiteModelPickerState(provider);
      if (current.topMenu && current.trigger === trigger && current.physical(trigger)
        && !trigger.disabled && trigger.getAttribute('aria-disabled') !== 'true') {
        closeAttempted = true;
        try { websiteModelDismissOwnedPicker(provider, trigger, current.nestedMenu || current.topMenu); } catch { }
      }
    }
  }
}
async function websiteClaudeCloseDiscoveryMenus(state, attempt, freshGuard) {
  if (attempt.closed) return false;
  attempt.closed = true; // Any uncertain dismissal stays claimed across later reads.
  const owner = globalThis.__computaModelOwner, url = document.URL;
  const trigger = state.trigger, top = state.topMenu, nested = state.nestedMenu, secondary = state.secondary;
  const selected = state.selected, owned = [top, nested].filter(Boolean);
  const until = Date.now() + 1_800; // One shared deadline, including both distinct popups.
  const current = () => websiteModelPickerState('claude');
  let invalidated = false, catalog = null;
  const controlsFor = (view, menu) => view.controls.filter(control =>
    control.node.closest('[role="menu"], [role="listbox"], [role="dialog"]') === menu);
  const eligibilityUnchanged = view => !catalog || catalog.every(snapshot => {
    // A verified child dismissal may also close its parent. Only menus still
    // physically present can contribute a later eligibility observation.
    if (!view.physical(snapshot.menu)) return true;
    if (!view.menus.includes(snapshot.menu)) return false;
    const controls = controlsFor(view, snapshot.menu);
    return controls.length === snapshot.controls.length && snapshot.controls.every(expected =>
      controls.some(current => current.node === expected.node && websiteModelChoiceEqual(current.choice, expected.choice)));
  });
  const unchanged = view => {
    const valid = window === window.top && document.URL === url
      && globalThis.__computaModelOwner === owner && globalThis.__computaModelFirstSubmitted !== true
      && (typeof freshGuard !== 'function' || freshGuard() === true)
      && document.querySelectorAll('[data-testid="user-message"], [data-testid="assistant-message"]').length === 0
      && view.trigger === trigger && view.triggerCount === 1 && view.enabled(trigger)
      && !view.duplicate && !view.conflicting && !view.indicatorInvalid && !view.selectionAmbiguous && !view.navigationAmbiguous
      && (selected ? websiteModelChoiceEqual(view.selected, selected) : view.selected == null)
      && view.physicalMenus.every(menu => owned.includes(menu)) && eligibilityUnchanged(view);
    // A wakeup can observe drift that is restored before the await resumes.
    // Its negative evidence remains decisive for this claimed close attempt.
    invalidated ||= !valid;
    return !invalidated;
  };
  try {
    const initial = current();
    if (Date.now() >= until || !unchanged(initial) || initial.topMenu !== top || initial.nestedMenu !== nested
      || initial.secondary !== secondary || owned.some(menu => !initial.menus.includes(menu) || !initial.visible(menu))) return false;
    // Earlier reads are provisional. Publish only this fresh, complete owned
    // picker snapshot, then keep each still-open menu's eligibility unchanged
    // throughout the existing guarded close. Never revive an accumulated row.
    catalog = owned.map(menu => ({ menu, controls: controlsFor(initial, menu)
      .map(control => ({ node: control.node, choice: { ...control.choice } })) }));
    const choices = catalog.flatMap(snapshot => snapshot.controls.map(control => control.choice));
    if (!choices.length || choices.length > 32 || choices.some((choice, index) =>
      choices.some((other, otherIndex) => otherIndex !== index && websiteModelChoiceEqual(choice, other)))) return false;
    // A nested menu can consume Escape without closing its parent. Dismiss
    // each exact observed popup once, child first, with physical closure and
    // fresh context checks before the separate parent's dismissal.
    for (const menu of [nested, top].filter(Boolean)) {
      const before = current();
      if (!unchanged(before) || Date.now() >= until) return false;
      if (!before.physical(menu)) continue;
      if (menu === nested ? before.nestedMenu !== nested || before.secondary !== secondary || before.topMenu !== top
        : before.topMenu !== top || before.nestedMenu != null) return false;
      if (!websiteModelDismissOwnedPicker('claude', trigger, menu)) return false;
      if (!(await websiteModelWaitForChange(until, () => {
        const view = current(); return !unchanged(view) || !view.physical(menu);
      }))) return false;
      const after = current();
      if (Date.now() >= until || !unchanged(after) || after.physical(menu)) return false;
    }
    const after = current();
    const closed = Date.now() < until && unchanged(after) && !after.topMenu && !after.nestedMenu
      && owned.every(menu => !after.physical(menu))
      && [null, 'false'].includes(trigger.getAttribute('aria-expanded'))
      && [null, 'closed'].includes(trigger.getAttribute('data-state'));
    if (closed) attempt.choices = choices;
    return closed;
  } catch { return false; }
}
async function websiteModelPickerAction(state, request, fresh, freshGuard = null) {
  if (state.provider === 'chatgpt') return websiteChatPickerAction(request, fresh, freshGuard);
  const diagnostic = () => ({ modelDiagnostic: websiteModelDiagnostic(state) });
  if (request.action === 'modelDiagnostic') return { ...diagnostic(), modelEvidence: state.evidence };
  if (!fresh) return { error: 'not_fresh', ...diagnostic() };
  const discovery = request.action === 'discoverModels';
  const choice = request.modelChoice;
  if (!discovery && !websiteModelChoiceValid(choice)) return { error: 'model_unverified', ...diagnostic() };
  const slot = discovery ? '__computaModelDiscovery' : '__computaModelSelection';
  let attempt = globalThis[slot];
  if (attempt && !discovery && !websiteModelChoiceEqual(attempt.choice, choice)) return { error: 'model_mismatch', ...diagnostic() };
  if (!attempt) attempt = globalThis[slot] = { choice, primaryOpened: false, secondaryOpened: false, clicked: false, closed: false, choices: [] };
  if (attempt.completed) {
    if (!discovery) {
      const proof = await websiteModelReadEvidence(state.provider, choice, null,
        { scope: 'completed_selection', action: request.action });
      if (proof.error) return proof;
      return { selected: true, ...proof };
    }
    return discovery ? { modelChoices: attempt.choices, modelEvidence: state.evidence, ...diagnostic() } : { selected: true, modelEvidence: state.evidence };
  }
  if (!discovery && attempt.clicked) {
    const until = Date.now() + 1_800;
    // A post-family read first acknowledges actual DOM closure. Its only
    // recovery is one guarded fresh opening when the closing commit consumed it.
    if (state.provider === 'chatgpt' && !attempt.settled) {
      const settling = await websiteModelSettleSelection(state.provider, attempt, freshGuard, until);
      if (settling) return settling;
    }
    if (state.provider === 'chatgpt') {
      if (attempt.verificationAttempted) return { error: 'model_unverified', ...diagnostic() };
      attempt.verificationAttempted = true;
    }
    const proof = await websiteModelReadEvidence(state.provider, choice, state.provider === 'chatgpt'
      ? { attempt, guard: freshGuard, until } : null, { scope: 'post_selection', action: request.action });
    if (proof.error) return proof;
    attempt.completed = true;
    return { selected: true, ...proof };
  }
  if (!discovery && websiteModelChoiceEqual(state.selected, choice)) {
    attempt.completed = true;
    return { selected: true, modelEvidence: state.evidence };
  }
  if (!state.trigger) return state.triggerCount === 0 && state.triggerCandidates.length === 0
    ? { pending: true, ...diagnostic() } : { error: 'model_unverified', ...diagnostic() };
  if (!state.topMenu) {
    if (state.allMenus.length && !attempt.primaryOpened) return { error: 'model_unverified', ...diagnostic() };
    if (attempt.primaryOpened || attempt.clicked) return { pending: true, modelEvidence: state.evidence, ...diagnostic() };
    if (!state.enabled(state.trigger)) return { error: 'model_unverified', ...diagnostic() };
    attempt.primaryOpened = true; // Claim before click: lost acknowledgments cannot toggle it back.
    state.trigger.click();
    return { pending: true, modelEvidence: state.evidence };
  }
  if (state.duplicate || state.conflicting || state.indicatorInvalid || state.selectionAmbiguous || state.navigationAmbiguous)
    return { error: 'model_unverified', ...diagnostic() };
  if (discovery) for (const found of state.choices)
    if (!attempt.choices.some(existing => websiteModelChoiceEqual(existing, found))) attempt.choices.push(found);
  if (state.secondary && !state.nestedMenu && !attempt.secondaryOpened) {
    attempt.secondaryOpened = true;
    state.secondary.click();
    return { pending: true, modelEvidence: state.evidence };
  }
  if (state.secondary && attempt.secondaryOpened && !state.nestedMenu) return { pending: true, ...diagnostic() };
  if (discovery) {
    if (!attempt.choices.length) return { error: 'model_unverified', ...diagnostic() };
    if (attempt.choices.length > 32) return { error: 'model_unverified', ...diagnostic() };
    const receipt = diagnostic();
    if (state.provider === 'claude') {
      if (!(await websiteClaudeCloseDiscoveryMenus(state, attempt, freshGuard)))
        return { error: 'model_unverified', modelDiagnostic: websiteModelDiagnostic(websiteModelPickerState(state.provider)) };
    } else if (!attempt.closed && state.enabled(state.trigger)) {
      attempt.closed = true;
      const url = document.URL, owner = globalThis.__computaModelOwner;
      if (!websiteModelDismissOwnedPicker(state.provider, state.trigger, state.nestedMenu || state.topMenu))
        return { error: 'model_unverified', ...diagnostic() };
      const closed = await websiteModelWaitForChange(Date.now() + 1_800, () => document.URL !== url
        || globalThis.__computaModelOwner !== owner || !websiteModelPickerState(state.provider).topMenu);
      if (!closed || document.URL !== url || globalThis.__computaModelOwner !== owner)
        return { error: 'model_unverified', modelDiagnostic: websiteModelDiagnostic(websiteModelPickerState(state.provider)) };
    } else if (state.topMenu) return { error: 'model_unverified', ...diagnostic() };
    attempt.completed = true;
    return { modelChoices: attempt.choices, modelEvidence: state.evidence, ...receipt };
  }
  if (attempt.clicked) return { pending: true, modelEvidence: state.evidence, ...diagnostic() };
  const matches = state.controls.filter(control => websiteModelChoiceEqual(control.choice, choice));
  if (matches.length !== 1) return { error: 'model_unavailable', ...diagnostic() };
  attempt.clicked = true;
  if (state.provider === 'chatgpt') {
    attempt.selectionTrigger = state.trigger;
    attempt.selectionOwner = globalThis.__computaModelOwner;
    attempt.selectionURL = document.URL;
    attempt.selectionOrigin = location.origin;
  }
  matches[0].node.click();
  return { pending: true, modelEvidence: state.evidence };
}
async function websiteModelFinalGuard(provider, request, observed, currentTemporary = null) {
  websiteModelDiagnosticPhase('final_model_guard');
  if (observed.error || request.action === 'stop' || request.expectedModelChoice == null
    || ['discoverModels', 'selectModel', 'modelDiagnostic'].includes(request.action)) return observed;
  const proof = await websiteModelReadEvidence(provider, request.expectedModelChoice, null,
    { scope: 'action_final_guard', action: request.action });
  if (proof.error) return proof;
  // The picker can hide the mode control while open. Reinspect its actual
  // restored temporary state only after this final owned-popup close.
  if (typeof currentTemporary !== 'function' || currentTemporary() !== true) return { error: 'temporary_mode_unverified' };
  return { ...observed, ...proof, ...(request.action === 'inspect' && observed.answerComplete && observed.responseCount > 0
    ? { modelDiagnostic: websiteModelDiagnostic(websiteModelPickerState(provider)) } : {}) };
}

// Some signed-in Chat accounts choose Thinking from the composer's tools. That
// layout does not identify a numbered model family. Keep its choices distinct
// from the family/effort picker and re-read the selected control for each turn.
const chatGPTComposerChat = Object.freeze({ key: 'chat/composer/chat', label: 'Chat' });
const chatGPTComposerThinking = Object.freeze({ key: 'chat/composer/thinking', label: 'Thinking' });
function chatGPTComposerChoice(choice) {
  return websiteModelChoiceEqual(choice, chatGPTComposerChat) || websiteModelChoiceEqual(choice, chatGPTComposerThinking);
}
function chatGPTComposerControls() {
  const mode = chatGPTProductModeState();
  if (!mode.composerTools || !mode.markerRecognized || mode.contradictory || mode.groups.length) return null;
  const form = mode.markedForm, tools = mode.composerTools;
  const visible = node => mode.visible(node) && mode.outside(node);
  const removals = [...form.querySelectorAll('button[aria-label^="Remove "]')].filter(visible);
  const toggles = [...form.querySelectorAll('button[type="button"][aria-pressed]')].filter(visible);
  const think = toggles.filter(node => websiteModelNormalize(node.innerText) === 'Think');
  if (removals.length > 1 || removals.some(node => node.getAttribute('aria-label') !== 'Remove Thinking')
    || think.length > 1 || think.some(node => !['true', 'false'].includes(node.getAttribute('aria-pressed')))
    || toggles.some(node => !think.includes(node) && node.getAttribute('aria-pressed') !== 'false')
    || removals.length && think.length) return null;
  const thinking = removals[0] || (think[0]?.getAttribute('aria-pressed') === 'true' ? think[0] : null);
  return { form, tools, toggle: think[0] || null, thinking, current: thinking ? chatGPTComposerThinking : chatGPTComposerChat };
}
function chatGPTComposerEvidence(expected) {
  const pin = globalThis.__computaChatComposerChoice, controls = chatGPTComposerControls();
  if (!pin || pin.invalidated || pin.document !== document || pin.owner !== globalThis.__computaModelOwner
    || window !== window.top || location.origin !== 'https://chatgpt.com' || !controls
    || !websiteModelChoiceEqual(expected, pin.choice) || !websiteModelChoiceEqual(controls.current, expected)
    || !chatGPTTemporaryVerified()) return { error: 'model_mismatch' };
  return { modelEvidence: { selected: expected, verification: 'website_selection', source: 'chat_composer_control' } };
}
async function chatGPTComposerPicker(request, freshGuard) {
  const initial = chatGPTComposerControls(), discovery = request.action === 'discoverModels';
  const fail = stage => ({ error: 'model_unverified', modelDiagnostic: { kind: 'chat_composer_picker', stage } });
  if (!initial || (!discovery && !chatGPTComposerChoice(request.modelChoice))) return { error: 'model_unavailable' };
  const owner = globalThis.__computaModelOwner, doc = document, url = document.URL;
  const same = () => window === window.top && location.origin === 'https://chatgpt.com' && doc === document
    && document.URL === url && owner === globalThis.__computaModelOwner && freshGuard() === true
    && initial.tools === chatGPTComposerControls()?.tools;
  const enabled = node => chatGPTControlExposed(node) && !node.disabled && !node.closest('[disabled],[aria-disabled="true"]');
  const visible = node => node.isConnected && node.getClientRects().length > 0 && getComputedStyle(node).visibility !== 'hidden'
    && !node.closest('[aria-hidden="true"],[inert]') && !node.closest(websiteChatPickerBoundary);
  const label = node => websiteModelNormalize(node.getAttribute('aria-label') || node.innerText);
  const menu = () => {
    if (initial.tools.getAttribute('aria-expanded') !== 'true') return null;
    const overlays = [...document.querySelectorAll('[data-composer-overlay-floating-ui]')].filter(visible);
    if (overlays.length !== 1) return null;
    const lists = [...overlays[0].querySelectorAll('[data-mention-list-scroll-area]')].filter(visible);
    if (lists.length !== 1) return null;
    const scope = lists[0], rows = [...scope.querySelectorAll('button[data-list-navigation-item]')].filter(visible);
    if (!rows.some(row => label(row) === 'Add photos & files Upload from computer')
      || !rows.some(row => label(row) === 'Web search Find real-time news and info')) return null;
    const thinking = rows.filter(row => label(row) === 'Thinking For detailed answers');
    if (thinking.length > 1) return null;
    return { scope, thinking: thinking[0] || null };
  };
  const deadline = Date.now() + 2500;
  const selected = async () => {
    await websiteModelWaitForChange(deadline, () => !same() || websiteModelChoiceEqual(chatGPTComposerControls()?.current, request.modelChoice));
    if (!same() || !websiteModelChoiceEqual(chatGPTComposerControls()?.current, request.modelChoice)) return fail('selected_choice');
    globalThis.__computaChatComposerChoice = { document: doc, owner, choice: request.modelChoice };
    return { selected: true, ...chatGPTComposerEvidence(request.modelChoice) };
  };
  // Once used, ChatGPT can move Thinking from the tools list to a persistent
  // Think toggle. Its pressed state also attests the selection when it is off.
  if (same() && initial.tools.getAttribute('aria-expanded') === 'false' && initial.toggle && enabled(initial.toggle)) {
    if (discovery) return { modelChoices: [chatGPTComposerChat, chatGPTComposerThinking] };
    if (!websiteModelChoiceEqual(initial.current, request.modelChoice)) initial.toggle.click();
    return selected();
  }
  if (!same() || initial.tools.getAttribute('aria-expanded') !== 'false') return fail('initial_context');
  if (!enabled(initial.tools)) {
    await websiteModelWaitForChange(deadline, () => !same() || enabled(initial.tools));
    if (!same() || initial.tools.getAttribute('aria-expanded') !== 'false' || !enabled(initial.tools)) return fail('tools_unavailable');
  }
  initial.tools.click();
  try {
    await websiteModelWaitForChange(deadline, () => !same() || !!menu());
    const panel = menu();
    if (!same() || !panel) return fail('menu_open');
    const available = [chatGPTComposerChat];
    if (panel.thinking && !panel.thinking.disabled && !panel.thinking.closest('[disabled],[aria-disabled="true"]')) available.push(chatGPTComposerThinking);
    if (!discovery && !available.some(choice => websiteModelChoiceEqual(choice, request.modelChoice))) return { error: 'model_unavailable' };
    if (!discovery && !websiteModelChoiceEqual(initial.current, request.modelChoice) && request.modelChoice.key === chatGPTComposerThinking.key) {
      panel.thinking.scrollIntoView({ block: 'nearest', inline: 'nearest' });
      if (!same() || menu()?.thinking !== panel.thinking || !enabled(panel.thinking)) return fail('thinking_control');
      panel.thinking.click();
    } else {
      initial.tools.click();
    }
    await websiteModelWaitForChange(deadline, () => !same() || initial.tools.getAttribute('aria-expanded') === 'false');
    if (!same() || initial.tools.getAttribute('aria-expanded') !== 'false') return fail('menu_close');
    if (discovery) return { modelChoices: available };
    if (request.modelChoice.key === chatGPTComposerChat.key && initial.thinking) {
      const chip = chatGPTComposerControls()?.thinking;
      if (chip !== initial.thinking || !enabled(chip)) return fail('chip_control');
      chip.click();
    }
    return await selected();
  } finally {
    if (same() && initial.tools.getAttribute('aria-expanded') === 'true' && menu() && enabled(initial.tools)) initial.tools.click();
  }
}

const paidChatPickerAction = websiteChatPickerAction;
websiteChatPickerAction = function(request, fresh, freshGuard) {
  if (request.action !== 'modelDiagnostic' && (chatGPTComposerChoice(request.modelChoice)
    || request.action === 'discoverModels' && chatGPTProductModeState().composerTools)) {
    if (!fresh || typeof freshGuard !== 'function') return { error: 'not_fresh' };
    return chatGPTComposerPicker(request, freshGuard);
  }
  return paidChatPickerAction(request, fresh, freshGuard);
};
const paidModelReadEvidence = websiteModelReadEvidence;
websiteModelReadEvidence = function(provider, expected, openingRecovery = null, context = null) {
  if (provider === 'chatgpt' && chatGPTComposerChoice(expected)) return chatGPTComposerEvidence(expected);
  return paidModelReadEvidence(provider, expected, openingRecovery, context);
};

// Provider-only private profiling leaves the audited shared model-control source
// byte-identical. Only an armed invocation wraps these local function bindings.
const chatGPTRendererWorkDiagnostic = chatGPTInstallRendererWorkDiagnostic(input);
function chatGPTProfileSynchronousWork(fn, index) {
  return function (...args) {
    const started = chatGPTSyncWorkStart();
    try { return Reflect.apply(fn, this, args); }
    finally { chatGPTSyncWorkEnd(index, started); }
  };
}
if (chatGPTRendererWorkDiagnostic) {
  websiteChatPickerState = chatGPTProfileSynchronousWork(websiteChatPickerState, 5);
  websiteChatObservePinnedMutations = chatGPTProfileSynchronousWork(websiteChatObservePinnedMutations, 10);
  const unprofiledWait = websiteModelWaitForChange;
  websiteModelWaitForChange = function (until, condition, ...rest) {
    return Reflect.apply(unprofiledWait, this, [until, chatGPTProfileSynchronousWork(condition, 11), ...rest]);
  };
}

// Optional first-preparation timings are diagnostic only. No timer grants page
// authority, schedules work, or changes an action's return/throw behavior.
const chatGPTPreparationTimingEnabled = input?.preparationTiming === true && input.provider === 'chatgpt'
  && ['prepare', 'insert', 'sendReady', 'submit', 'verifyModel', 'verifyProductMode'].includes(input.action)
  && Array.isArray(input.expectedUserCounts) && input.expectedUserCounts.length === 1 && input.expectedUserCounts[0] === 0;
function chatGPTPreparationNow() {
  if (!chatGPTPreparationTimingEnabled) return null;
  try {
    const value = typeof performance !== 'undefined' ? performance.now() : Date.now();
    return typeof value === 'number' && Number.isFinite(value) ? value : null;
  } catch { return null; }
}
const chatGPTPreparationTiming = { started: chatGPTPreparationNow(), beginSubmissionMs: null,
  beginSubmissionHashMs: null, modelPrecheckMs: null, finalGuardMs: null, editorFocusMs: null, editorMutationMs: null, inputDispatchMs: null,
  editorReadinessMs: null, editorReadyAtEntry: null,
  outerSetupMs: null, guardedSetupMs: null, providerEntryMs: null, providerSetupMs: null,
  insertPreFocusMs: null, insertPostFocusMs: null, providerReturnMs: null,
  guardedFinalizationMs: null, outerFinalizationMs: null };
// Successful fresh inserts partition the formerly unmeasured intervals around
// the existing awaits. These spans do not overlap beginSubmissionMs, model
// precheck/final guard, focus, literal mutation, input dispatch or readiness.
// beginSubmissionHashMs remains a child of beginSubmissionMs. The timestamp
// below is diagnostic only: it cannot grant proof, affect a wait or replay work.
let chatGPTProviderReturnStarted = null;
function chatGPTPreparationElapsed(started) {
  const ended = chatGPTPreparationNow();
  return started !== null && ended !== null && ended >= started && ended - started <= 45_000
    ? Math.round((ended - started) * 1_000) / 1_000 : null;
}
function chatGPTPreparationRecord(key, started) {
  if (chatGPTPreparationTimingEnabled) chatGPTPreparationTiming[key] = chatGPTPreparationElapsed(started);
}
// BEGIN COMPUTA RENDERER WORK DIAGNOSTIC V1
// Private, expiry-armed clocks only. Rows are inclusive synchronous elapsed time:
// nested rows must not be added together, and no measured scope crosses await.
// 0 observer binding, 1 extraction, 2 structure, 3 first body, 4 expansion candidate,
// 5 picker, 6 product state, 7 product proof, 8 temporary verification,
// 9 temporary outline, 10 pinned mutations, 11 wait condition, 12 deferred model.
function chatGPTInstallRendererWorkDiagnostic(request) {
  try {
    const expires = request?.rendererWorkDiagnosticExpiresAtUnixSeconds;
    if (typeof expires !== 'number' || !Number.isFinite(expires) || request.provider !== 'chatgpt'
      || typeof request.ownerToken !== 'string' || !/^[a-f0-9-]{36}$/i.test(request.ownerToken)
      || window !== window.top || location.origin !== 'https://chatgpt.com') return null;
    const wall = Date.now() / 1000;
    if (!Number.isFinite(wall) || expires <= wall || expires - wall > 600) return null;
    const key = '__computaRendererWorkDiagnosticV1', owner = request.ownerToken;
    const previous = Object.getOwnPropertyDescriptor(globalThis, key);
    if (previous) {
      if (!Object.hasOwn(previous, 'value') || previous.value?.owner !== owner
        || previous.value?.document !== document || previous.value?.expires !== expires) return null;
      return previous.value.begin();
    }
    const origin = performance.timeOrigin;
    if (typeof origin !== 'number' || !Number.isFinite(origin) || origin < 0 || origin > 1e15) return null;
    const originalDocument = document;
    const state = { version: 1, invocationCount: 0, stages: Array.from({ length: 13 }, () => [0, 0, 0]),
      slowSpans: [], saturated: false };
    const active = () => {
      const now = Date.now() / 1000;
      return document === originalDocument && window === window.top && location.origin === 'https://chatgpt.com'
        && (globalThis.__computaModelOwner === undefined || globalThis.__computaModelOwner === owner)
        && Number.isFinite(now) && now < expires;
    };
    const now = () => {
      if (!active()) return null;
      const value = performance.now();
      return typeof value === 'number' && Number.isFinite(value) && value >= 0 ? value : null;
    };
    const round = value => Math.round(value * 1000) / 1000;
    const record = (index, started) => {
      if (!Number.isInteger(index) || index < 0 || index >= 13 || typeof started !== 'number'
        || !Number.isFinite(started) || started < 0) return;
      const ended = now(), duration = ended === null ? null : ended - started;
      if (duration === null || duration < 0 || duration > 600000 || origin + started > 1e15) return;
      const row = state.stages[index];
      if (row[0] >= 4096 || row[1] + duration > 1e9) { state.saturated = true; return; }
      row[0]++; row[1] = round(row[1] + duration); row[2] = Math.max(row[2], round(duration));
      if (duration >= 10) {
        state.slowSpans.push([index, round(origin + started), round(duration)]);
        state.slowSpans.sort((a, b) => b[2] - a[2]);
        state.slowSpans.length = Math.min(state.slowSpans.length, 8);
      }
    };
    const snapshot = () => active() ? { version: 1, invocationCount: state.invocationCount,
      stages: state.stages.map(row => [...row]), slowSpans: state.slowSpans.map(row => [...row]),
      saturated: state.saturated } : null;
    const api = Object.freeze({ owner, document: originalDocument, expires, begin() {
      if (!active()) return null;
      if (state.invocationCount >= 256) { state.saturated = true; return null; }
      state.invocationCount++;
      return Object.freeze({ now, record, snapshot });
    } });
    Object.defineProperty(globalThis, key, { value: api });
    return api.begin();
  } catch { return null; }
}
// END COMPUTA RENDERER WORK DIAGNOSTIC V1
// No supplied callback ever executes a guard; these functions record only clocks.
function chatGPTSyncWorkStart() {
  try { return globalThis.__computaObservationDiagnosticV1?.syncNow?.() ?? chatGPTRendererWorkDiagnostic?.now() ?? null; }
  catch { return null; }
}
function chatGPTSyncWorkEnd(index, started) {
  try { if (index < 5) globalThis.__computaObservationDiagnosticV1?.recordSync?.(index, started); } catch { }
  try { chatGPTRendererWorkDiagnostic?.record(index, started); } catch { }
}
// BEGIN COMPUTA MATCHED BENCHMARK PROBE V1 — diagnostic-only, shared verbatim.
function computaInstallMatchedBenchmarkProbe(config) {
  const keys = ['schemaVersion', 'nonce', 'expectedSHA256', 'expectedCanonicalSHA256', 'expectedUTF8Bytes'];
  const uuid = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/;
  const sha = /^[0-9a-f]{64}$/;
  if (!config || typeof config !== 'object' || Object.keys(config).length !== keys.length
    || !keys.every(key => Object.hasOwn(config, key)) || config.schemaVersion !== 1
    || !uuid.test(config.nonce) || !sha.test(config.expectedSHA256) || !sha.test(config.expectedCanonicalSHA256)
    || !Number.isSafeInteger(config.expectedUTF8Bytes) || config.expectedUTF8Bytes < 1 || config.expectedUTF8Bytes > 180_200
    || window !== window.top || location.origin !== 'https://chatgpt.com') return null;
  const globalKey = '__computaMatchedBenchmarkProbeV1';
  const existing = globalThis[globalKey];
  if (existing) {
    try {
      const snapshot = existing.snapshot();
      return existing.nonce === config.nonce && snapshot.expectedSHA256 === config.expectedSHA256
        && snapshot.expectedCanonicalSHA256 === config.expectedCanonicalSHA256
        && snapshot.expectedUTF8Bytes === config.expectedUTF8Bytes ? existing : null;
    } catch { return null; }
  }
  const originalDocument = document, started = performance.now();
  if (!Number.isFinite(started) || started < 0) return null;
  const canonical = text => text.replace(/\r\n?/g, '\n').normalize('NFC').trim();
  const roots = role => {
    const selector = `[data-message-author-role="${role}"], [data-markdown-text-style="${role}-message"], article[data-turn="${role}"]`
      + (role === 'user' ? ', [data-user-message-bubble]' : '');
    const all = [...document.querySelectorAll(selector)];
    return all.filter(node => !all.some(other => other !== node && other.contains(node)));
  };
  if (location.pathname !== '/' || roots('user').length || roots('assistant').length) return null;
  const visible = node => !!node && node.isConnected && node.getClientRects().length > 0
    && getComputedStyle(node).visibility !== 'hidden' && getComputedStyle(node).display !== 'none';
  const enabled = node => visible(node) && !node.disabled && node.getAttribute('aria-disabled') !== 'true';
  const state = { schemaVersion: 1, nonce: config.nonce, expectedSHA256: config.expectedSHA256,
    expectedCanonicalSHA256: config.expectedCanonicalSHA256, expectedUTF8Bytes: config.expectedUTF8Bytes,
    invalidReason: 'none', sendClickCount: 0, userCount: 0, assistantCount: 0,
    editorUTF8Bytes: null, editorSHA256: null, editorCanonicalSHA256: null,
    editorRenderedUTF8Bytes: null, editorRenderedSHA256: null, editorRepresentation: 'unknown',
    userUTF8Bytes: null, userSHA256: null, responseUTF8Bytes: null, responseSHA256: null,
    editorMatchesExpected: null, userMatchesExpected: null, payloadMatched: false,
    installedUnixMs: Date.now(), sendUnixMs: null, sendSinceInstallMs: null,
    firstTextAfterSendMs: null, firstCompleteAfterSendMs: null, lastTextChangeAfterSendMs: null,
    completionScope: 'none', responseKind: 'none', currentComplete: false };
  let sendAt = null, userRoot = null, answerRoot = null, pinnedUserText = null;
  let lastUserText = null, lastAnswerText = null, userGeneration = 0, answerGeneration = 0;
  let observer = null, stopped = false;
  const elapsed = from => {
    const now = performance.now(), value = now - from;
    return Number.isFinite(value) && value >= 0 && value <= 600_000 ? Math.round(value * 1_000) / 1_000 : null;
  };
  const detach = () => { observer?.disconnect(); document.removeEventListener('click', onClick, true); stopped = true; };
  const invalid = reason => { if (state.invalidReason === 'none') state.invalidReason = reason; state.payloadMatched = false; detach(); };
  const qualify = () => { state.payloadMatched = state.invalidReason === 'none' && state.sendClickCount === 1
    && state.userCount === 1 && state.assistantCount === 1 && state.editorMatchesExpected === true && state.userMatchesExpected === true; };
  const hash = (text, receive) => {
    const bytes = new TextEncoder().encode(text);
    if (bytes.length > 220_000) { invalid('overflow'); return; }
    try {
      Promise.resolve(crypto.subtle.digest('SHA-256', bytes)).then(value => {
        if (state.invalidReason !== 'none') return;
        receive([...new Uint8Array(value)].map(byte => byte.toString(16).padStart(2, '0')).join(''), bytes.length);
        qualify();
      }, () => invalid('hash_failed'));
    } catch { invalid('hash_failed'); }
  };
  const userBody = root => root.querySelector('[data-markdown-text-style="user-message"]')
    || root.querySelector('.whitespace-pre-wrap') || root.querySelector('[data-message-author-role="user"]') || root;
  const answerBody = root => root.getAttribute('data-markdown-text-style') === 'assistant-message' ? root
    : root.querySelector('[data-markdown-text-style="assistant-message"]') || root.querySelector('.markdown')
      || root.querySelector('[data-message-author-role="assistant"]') || root;
  const scopedCopy = (answer, users, assistants) => {
    for (let node = answer, depth = 0; node && depth < 10; node = node.parentElement, depth++) {
      if (['MAIN', 'BODY', 'HTML'].includes(node.tagName) || users.some(user => node === user || node.contains(user))
        || assistants.filter(other => node === other || node.contains(other)).length > 1) break;
      const footerCopies = [...node.querySelectorAll('.turn-action-controls button[aria-label="Copy"], button[data-testid="copy-turn-action-button"]')]
        .filter(copy => !answer.contains(copy) && !copy.closest('pre,code'));
      if (footerCopies.some(enabled)) return 'assistant_ancestor';
    }
    // Physical paired-turn fallback mirrors the current footer layout, without
    // borrowing native ownership/proof objects. It is never inference authority.
    const turn = answer.closest('div[data-talvt-turn-state]');
    const outer = turn?.closest('div[data-content-search-turn-key]');
    if (!turn || turn.getAttribute('data-talvt-turn-state') !== 'complete' || !outer || outer === turn
      || !visible(turn) || !visible(outer) || outer.closest('div[data-talvt-turn-state]')
      || outer.parentElement?.closest('div[data-content-search-turn-key]')
      || outer.querySelectorAll('div[data-talvt-turn-state]').length !== 1
      || users.length !== 1 || assistants.length !== 1 || !turn.contains(users[0]) || !turn.contains(assistants[0])
      || !outer.contains(users[0]) || !outer.contains(assistants[0])) return 'none';
    const precedes = (a, b) => a !== b && !a.contains(b) && !b.contains(a) && (a.compareDocumentPosition(b) & 4) !== 0;
    if (!precedes(users[0], assistants[0])) return 'none';
    const content = 'pre,code,blockquote,.markdown,[data-turn],form,input,textarea,select,option,[contenteditable],'
      + '[role="textbox"],[role="menu"],[role="dialog"],[role="listbox"],[data-message-author-role],'
      + '[data-markdown-text-style],[data-user-message-bubble],[data-tool-call-id]';
    const outside = node => node?.closest('div[data-talvt-turn-state]') === turn && !node.closest(content)
      && ![...users, ...assistants].some(root => root.contains(node));
    const copies = [...turn.querySelectorAll('button[aria-label="Copy"]')].filter(outside);
    if (copies.length !== 1 || !enabled(copies[0])) return 'none';
    const companions = ['Rate response', 'Read aloud', 'Regenerate response'].map(name =>
      [...turn.querySelectorAll('button,[role="button"]')].filter(node => node.getAttribute('aria-label') === name && outside(node) && enabled(node)));
    if (companions.some(items => items.length > 1) || companions.filter(items => items.length === 1).length < 2) return 'none';
    for (let row = copies[0].parentElement, depth = 0; row && row !== turn && depth < 6; row = row.parentElement, depth++) {
      if (!companions.flat().every(node => row.contains(node))) continue;
      if (!outside(row) || !visible(row) || !precedes(assistants[0], row) || row.querySelector(content)
        || row.querySelectorAll('*').length > 256) return 'none';
      const pending = [...row.childNodes]; let visited = 0;
      while (pending.length) {
        if (++visited > 256) return 'none';
        const node = pending.pop();
        if (node.nodeType === 3 && (node.textContent || '').trim()) return 'none';
        if (node.nodeType === 1) {
          if (['SCRIPT', 'STYLE', 'TEMPLATE', 'IFRAME'].includes(node.tagName)) return 'none';
          if (node.tagName !== 'BUTTON' && node.getAttribute('role') !== 'button') pending.push(...node.childNodes);
        }
      }
      return 'paired_turn';
    }
    return 'none';
  };
  const sample = () => {
    if (stopped || sendAt === null) return;
    if (document !== originalDocument || location.origin !== 'https://chatgpt.com') { invalid('document_changed'); return; }
    if (elapsed(started) === null) { invalid('expired'); return; }
    state.currentComplete = false;
    const users = roots('user'), assistants = roots('assistant');
    state.userCount = Math.min(2, users.length); state.assistantCount = Math.min(2, assistants.length);
    if (users.length > 1) { invalid('extra_user'); return; }
    if (assistants.length > 1) { invalid('extra_answer'); return; }
    if (userRoot && users.length && users[0] !== userRoot) { invalid('user_root_changed'); return; }
    if (answerRoot && assistants.length && assistants[0] !== answerRoot) { invalid('answer_root_changed'); return; }
    if (users.length === 1) {
      userRoot ||= users[0];
      const text = canonical(userBody(userRoot).innerText || userBody(userRoot).textContent || '');
      if (pinnedUserText !== null && text !== pinnedUserText) { invalid('user_body_changed'); return; }
      if (text && text !== lastUserText) {
        lastUserText = text; const generation = ++userGeneration;
        hash(text, (value, bytes) => {
          if (generation !== userGeneration) return;
          state.userSHA256 = value; state.userUTF8Bytes = bytes;
          state.userMatchesExpected = value === config.expectedCanonicalSHA256;
          if (state.userMatchesExpected) pinnedUserText = text;
        });
      }
    }
    if (assistants.length === 1) {
      answerRoot ||= assistants[0]; const answer = answerBody(answerRoot);
      const codes = [...answer.querySelectorAll('code')];
      const kind = codes.length === 1 ? 'code' : 'rendered';
      const text = canonical(codes.length === 1 ? (codes[0].textContent || '') : (answer.innerText || answer.textContent || ''));
      // A fence language label alone is not a first response token.
      if (text && text.toLowerCase() !== 'json' && visible(answer)) {
        state.firstTextAfterSendMs ??= elapsed(sendAt);
        if (text !== lastAnswerText) {
          lastAnswerText = text; state.lastTextChangeAfterSendMs = elapsed(sendAt); state.responseKind = kind;
          const generation = ++answerGeneration;
          hash(text, (value, bytes) => { if (generation === answerGeneration) { state.responseSHA256 = value; state.responseUTF8Bytes = bytes; } });
        }
        const stop = [...document.querySelectorAll('button[data-testid="stop-button"],button[aria-label="Stop streaming"],button[aria-label="Stop generating"],button[aria-label="Stop"]')].some(visible);
        const scope = scopedCopy(answer, users, assistants);
        if (!stop && scope !== 'none') { state.firstCompleteAfterSendMs ??= elapsed(sendAt); state.completionScope = scope; state.currentComplete = true; }
      } else if (lastAnswerText !== null) {
        // Do not retain a stale hash if the same physical answer empties.
        lastAnswerText = null; answerGeneration += 1;
        state.responseSHA256 = null; state.responseUTF8Bytes = null; state.responseKind = 'none';
        state.lastTextChangeAfterSendMs = elapsed(sendAt);
      }
    } else if (lastAnswerText !== null) {
      lastAnswerText = null; answerGeneration += 1;
      state.responseSHA256 = null; state.responseUTF8Bytes = null; state.responseKind = 'none';
      state.lastTextChangeAfterSendMs = elapsed(sendAt);
    }
    qualify();
  };
  function onClick(event) {
    const target = event.target instanceof Element ? event.target.closest('button[data-testid="send-button"],'
      + 'button[aria-label="Send prompt"],button[aria-label="Send message"],button[aria-label="Send"]') : null;
    if (!target || !enabled(target)) return;
    // A passive probe never suppresses the website click, even if its timing
    // sample is invalidated by pre-Send contamination.
    if (roots('user').length || roots('assistant').length) { invalid('not_fresh'); return; }
    state.sendClickCount = Math.min(2, state.sendClickCount + 1);
    if (state.sendClickCount !== 1) { invalid('multiple_sends'); return; }
    sendAt = performance.now(); state.sendUnixMs = Date.now(); state.sendSinceInstallMs = elapsed(started);
    const editors = [...document.querySelectorAll('#prompt-textarea[contenteditable="true"],textarea#prompt-textarea,#prompt-textarea [contenteditable="true"],[contenteditable="true"][aria-label="Ask ChatGPT"],textarea[data-testid="prompt-textarea"]')]
      .filter(visible).filter((node, i, all) => !all.some(other => other !== node && other.contains(node)));
    if (editors.length !== 1) { invalid('editor_unavailable'); return; }
    const editor = editors[0], rendered = editor instanceof HTMLTextAreaElement ? editor.value : (editor.innerText || editor.textContent || '');
    const renderedBytes = new TextEncoder().encode(rendered).length;
    // ProseMirror can expose one presentation-only terminal LF in innerText.
    // Preserve its raw hash separately. Only the exact remaining whole payload
    // may match; textarea values and all other whitespace remain byte-exact.
    const terminalNewline = !(editor instanceof HTMLTextAreaElement) && rendered.endsWith('\n')
      && renderedBytes === config.expectedUTF8Bytes + 1;
    const text = terminalNewline ? rendered.slice(0, -1) : rendered;
    state.editorRepresentation = terminalNewline ? 'single_terminal_newline' : 'exact';
    hash(rendered, (value, bytes) => { state.editorRenderedSHA256 = value; state.editorRenderedUTF8Bytes = bytes; });
    hash(text, (value, bytes) => {
      state.editorSHA256 = value; state.editorUTF8Bytes = bytes;
      state.editorMatchesExpected = value === config.expectedSHA256 && bytes === config.expectedUTF8Bytes;
      if (!state.editorMatchesExpected) invalid('editor_mismatch');
    });
    hash(canonical(text), value => { state.editorCanonicalSHA256 = value; });
    sample();
  }
  observer = new MutationObserver(sample);
  observer.observe(document.documentElement || document, { subtree: true, childList: true, characterData: true,
    attributes: true, attributeFilter: ['disabled', 'aria-disabled', 'class', 'style', 'hidden', 'data-talvt-turn-state', 'data-message-author-role', 'data-markdown-text-style', 'data-user-message-bubble'] });
  document.addEventListener('click', onClick, true);
  const api = Object.freeze({ nonce: config.nonce,
    snapshot() { if (!stopped && elapsed(started) === null) invalid('expired'); return { ...state }; },
    read() { return JSON.stringify(this.snapshot()); }, stop() { detach(); } });
  Object.defineProperty(globalThis, globalKey, { value: api, configurable: true });
  return api;
}
// END COMPUTA MATCHED BENCHMARK PROBE V1.

function chatGPTMatchedBenchmarkResult(observed) {
  try {
    const binding = input.matchedBenchmarkProbe, probe = globalThis.__computaMatchedBenchmarkProbeV1;
    if (input.action !== 'inspect' || !binding || !probe || probe.nonce !== binding.nonce
      || !observed || typeof observed !== 'object') return observed;
    const snapshot = probe.snapshot();
    if (snapshot.expectedSHA256 !== binding.expectedSHA256 || snapshot.expectedCanonicalSHA256 !== binding.expectedCanonicalSHA256
      || snapshot.expectedUTF8Bytes !== binding.expectedUTF8Bytes) return observed;
    return { ...observed, benchmarkMilestones: snapshot };
  } catch { return observed; }
}

// The separately loaded auxiliary diagnostic never supplies inference proof.
// Its private input is present only for an armed, captured first-Instant run.
function chatGPTObservationDiagnosticResult(observed) {
  try {
    const binding = input.matchedObservationDiagnostic;
    if (!binding || !['inspect', 'failedPageDiagnostic', 'stop'].includes(input.action)
      || !observed || typeof observed !== 'object') return observed;
    const api = globalThis.__computaObservationDiagnosticV1, probe = globalThis.__computaMatchedBenchmarkProbeV1;
    const fields = ['schemaVersion', 'nonce', 'expectedSHA256', 'expectedCanonicalSHA256', 'expectedUTF8Bytes'];
    if (!api || api.revision !== 1 || !probe || !fields.every(name => api.binding?.[name] === binding[name])) return observed;
    const diagnostic = input.stopObservationDiagnostic === true || input.action !== 'inspect' ? api.stop() : api.snapshot();
    const current = probe.snapshot();
    // Read the existing passive binding again even if the auxiliary's finite
    // observation window has ended. No output text, timing or callback authorizes an action.
    if (!fields.every(name => current[name] === binding[name]) || current.invalidReason !== 'none'
      || current.sendClickCount !== 1 || current.userCount !== 1 || current.assistantCount !== 1
      || current.payloadMatched !== true || current.editorMatchesExpected !== true || current.userMatchesExpected !== true
      || current.editorSHA256 !== binding.expectedSHA256 || current.editorCanonicalSHA256 !== binding.expectedCanonicalSHA256
      || current.userSHA256 !== binding.expectedCanonicalSHA256 || current.editorUTF8Bytes !== binding.expectedUTF8Bytes
      || current.userUTF8Bytes !== binding.expectedUTF8Bytes) return observed;
    return { ...observed, observationDiagnostic: diagnostic };
  } catch { return observed; }
}

function chatGPTPreparationResult(observed) {
  try {
    const work = chatGPTRendererWorkDiagnostic?.snapshot();
    if (work && observed && typeof observed === 'object') {
      const state = Object.getOwnPropertyDescriptor(globalThis, '__computaRendererRegexDiagnosticV1')?.value;
      const expiry = state && Object.getOwnPropertyDescriptor(state, 'expiresAtUnixSeconds')?.value;
      const snapshot = state && Object.getOwnPropertyDescriptor(state, 'snapshot')?.value;
      if (expiry === input.rendererWorkDiagnosticExpiresAtUnixSeconds && typeof snapshot === 'function') {
        const regex = snapshot();
        if (regex) work.regex = regex;
      }
      observed = { ...observed, rendererWorkDiagnostic: work };
    }
  } catch { /* Private profiling cannot change an observation. */ }
  observed = chatGPTMatchedBenchmarkResult(observed);
  if (input.matchedObservationDiagnostic != null) observed = chatGPTObservationDiagnosticResult(observed);
  if (!chatGPTPreparationTimingEnabled || !observed || typeof observed !== 'object') return observed;
  try {
    const openingRecoveryUsed = input.action === 'prepare' && globalThis.__computaChatFirstPrepareOpening?.recoveryClaimed === true
      || input.action === 'insert' && globalThis.__computaChatSubmissionState?.pending?.firstInsertOpening?.recoveryClaimed === true;
    const { started, ...timings } = chatGPTPreparationTiming;
    return { ...observed, preparationTiming: { ...timings, totalMs: chatGPTPreparationElapsed(started), openingRecoveryUsed } };
  } catch { return observed; }
}
function websiteChatProvisionalHeaderRecords(pin, pending, records) {
  if (pending.completed || pin.invalidated === true) return;
  const proving = pending.proofLease != null && globalThis.__computaChatActiveInvocation === pending.proofLease;
  const allowed = value => {
    if (typeof value !== 'string' || value.length > 128) return false;
    const caption = websiteChatHeaderPresentation(value);
    return caption.kind === 'empty' || proving && caption.kind === 'generic'
      || caption.kind === 'canonical' && caption.power.key === pending.power.key
      || caption.kind === 'versioned_power' && caption.family === pending.family && caption.power.key === pending.power.key;
  };
  const diagnostic = {};
  const reject = (stage, rule, value) => {
    if (value && diagnostic.rule == null) { diagnostic.stage = stage; diagnostic.rule = rule; } return value;
  };
  // WebKit concatenates the two labels of the replacement span in textContent.
  // During this exact remount proof it is neutral history only when it names
  // the pinned power. The rendered picker still has to prove family and power.
  const allowedChild = node => {
    if (allowed(node.textContent || '')) return true;
    if (!proving || node.tagName !== 'SPAN') return false;
    const caption = websiteChatHeaderPresentation(node.textContent, true);
    return caption.power?.key === pending.power.key && (!caption.family || caption.family === pending.family);
  };
  const changed = reject('records', 'record_limit', records.length > 512)
    || websiteChatHeaderMutationMismatch(records, pending.header, pending.power, diagnostic, null, pending.family)
    || records.some(record => record.type === 'characterData'
      ? reject('character_data', 'provisional_old', !allowed(record.oldValue))
        || reject('character_data', 'provisional_current', !allowed(record.target?.textContent))
      : record.type === 'childList' && (reject('child_list', 'child_nodes_limit', [...(record.addedNodes || []), ...(record.removedNodes || [])].length > 128)
        || [...(record.addedNodes || []), ...(record.removedNodes || [])].some(node => reject('child_list', 'provisional_child', !allowedChild(node)))));
  if (changed) websiteChatInvalidatePin(pin, 'header_mutation', Object.freeze(diagnostic), 'provisional_header');
}
function websiteChatDrainProvisionalHeader(pin) {
  const pending = pin?.provisionalHeader;
  if (!pending || pending.completed) return;
  websiteChatProvisionalHeaderRecords(pin, pending, pending.observer.takeRecords?.() || []);
  if (pin.invalidated === true) return;
  const current = websiteChatPickerState();
  const proving = pending.proofLease != null && globalThis.__computaChatActiveInvocation === pending.proofLease;
  const diagnostic = { stage: 'provisional_context', rule: null };
  const reject = (rule, value) => { if (value && diagnostic.rule == null) diagnostic.rule = rule; return value; };
  if (reject('pin_current', globalThis.__computaChatPresetPin !== pin)
    || reject('pin_owner', pin.owner !== pending.owner)
    || reject('pin_document', pin.document !== pending.document)
    || reject('global_owner', globalThis.__computaModelOwner !== pending.owner)
    || reject('document', document !== pending.document)
    || reject('frame', window !== window.top)
    || reject('origin', location.origin !== 'https://chatgpt.com')
    || reject('selection_identity', pin.selection !== pending.selection)
    || reject('selection_family', pin.selection?.family?.key !== pending.family)
    || reject('selection_power', pin.selection?.power?.key !== pending.power.key)
    || reject('previous_connected', pending.previous.isConnected !== false)
    || reject('header_identity', pin.headerTrigger !== pending.previous && !(proving && pin.headerTrigger === pending.header))
    || reject('trigger_count', current.triggerCount !== 1)
    || reject('trigger_identity', current.trigger !== pending.header)
    || reject('trigger_enabled', !current.enabled(pending.header))
    || reject('closed_presentation', !proving && !current.closedPresentation)
    || reject('selection_family', current.headerFamily && current.headerFamily !== pending.family)
    || reject('header_power', current.headerPower && current.headerPower.key !== pending.power.key)
    || reject('header_presentation', !current.headerPower && !(proving && current.headerPresentation))
    || reject('duplicate', current.duplicate)
    || reject('conflicting', current.conflicting)
    || reject('indicator', current.indicatorInvalid)
    || reject('selection_ambiguous', current.selectionAmbiguous)
    || reject('navigation_ambiguous', current.navigationAmbiguous)
    || reject('slider_power', current.semanticSlider && current.semanticSlider.getAttribute('aria-valuenow')
      !== String(websiteChatPowers.findIndex(power => power.key === pending.power.key)))
    || reject('checked_family', current.checkedFamily && current.checkedFamily.key !== pending.family))
    websiteChatInvalidatePin(pin, 'header_replaced', Object.freeze(diagnostic), 'provisional_context');
}
function websiteChatClaimProvisionalHeader(pin, current, diagnostic = null) {
  const reject = (rule, value) => {
    if (value && diagnostic && diagnostic.rule == null) diagnostic.rule = rule;
    return value;
  };
  const pending = pin.provisionalHeader;
  if (pending) {
    websiteChatDrainProvisionalHeader(pin);
    return !reject('pending_completed', pending.completed)
      && !reject('pending_header', pending.header !== current.trigger)
      && !reject('pending_invalidated', pin.invalidated === true);
  }
  if (reject('previous_missing', !pin.headerTrigger)
    || reject('previous_connected', pin.headerTrigger.isConnected !== false)
    || reject('trigger_count', current.triggerCount !== 1)
    || reject('trigger_missing', !current.trigger)
    || reject('trigger_disabled', !current.enabled(current.trigger))
    || reject('closed_presentation', !current.closedPresentation)
    || reject('selection_family', current.headerFamily && current.headerFamily !== pin.selection.family.key)
    || reject('header_power', current.headerPower?.key !== pin.selection.power.key)
    || reject('product', !chatGPTProductModeProof())
    || reject('temporary', !chatGPTTemporaryVerified())) return false;
  const candidate = { owner: pin.owner, document, invocation: websiteChatInvocationLease,
    previous: pin.headerTrigger, header: current.trigger, selection: pin.selection,
    family: pin.selection.family.key, power: { ...pin.selection.power }, completed: false, proofLease: null, observer: null };
  candidate.observer = new MutationObserver(records => websiteChatProvisionalHeaderRecords(pin, candidate, records));
  candidate.observer.observe(candidate.header, { subtree: true, childList: true, characterData: true, characterDataOldValue: true });
  pin.provisionalHeader = candidate;
  websiteChatDrainProvisionalHeader(pin);
  return !reject('pending_invalidated', pin.invalidated === true);
}
function chatGPTBoundRouteModelDeadlineFailed(candidate) {
  if (!candidate?.routeModelRemount || candidate.verified === true) return false;
  if (candidate.contextFailure === 'deadline') return true;
  if (Number.isFinite(candidate.deadline) && Date.now() <= candidate.deadline) return false;
  // Negative history is sticky even if the wall clock moves backward. These
  // existing failure slots grant no model, body, receipt or retry authority.
  candidate.modelFailure ||= { error: 'model_unverified' };
  candidate.contextFailure ||= 'deadline';
  return true;
}
function websiteChatDeferredModelRead(expected, context) {
  const started = chatGPTSyncWorkStart();
  try { return websiteChatDeferredModelReadUnprofiled(expected, context); }
  finally { chatGPTSyncWorkEnd(12, started); }
}
function websiteChatDeferredModelReadUnprofiled(expected, context) {
  if (input.deferModelVerification !== true || globalThis.__computaModelFirstSubmitted !== true
    || !['inspect', 'verifyModel', 'verifyProductMode', 'submit'].includes(input.action)
    || !['action_precheck', 'action_final_guard'].includes(context?.scope)
    || input.action === 'submit' && context.scope === 'action_precheck') return null;
  if (!websiteChatInvocationLease || globalThis.__computaChatActiveInvocation !== websiteChatInvocationLease
    || websiteChatInvocationLease.document !== document || window !== window.top
    || location.origin !== 'https://chatgpt.com' || document.URL !== input.expectedURL
      && !(input.action === 'submit' && context?.scope === 'action_final_guard' && context.action === 'submit'
        && chatGPTSubmissionContext(globalThis.__computaChatSubmissionState, true))
    || globalThis.__computaModelOwner !== input.ownerToken) return { error: 'document_changed' };
  if (chatGPTComposerChoice(expected)) {
    const proof = chatGPTComposerEvidence(expected);
    return proof.error ? proof : { modelVerificationPending: true };
  }
  const pin = globalThis.__computaChatPresetPin;
  if (!websiteChatPresetIntentValid(expected) || !pin || pin.owner !== input.ownerToken || pin.document !== document
    || !pin.headerTrigger || !websiteChatFamilyValid(pin.selection?.family) || !websiteChatPowerValid(pin.selection?.power))
    return { error: 'model_unverified' };
  websiteChatDrainPinnedMutations(pin);
  const pinnedChoice = websiteChatPresetChoice(pin.selection.family, pin.selection.power);
  if (pin.invalidated === true || !pinnedChoice || expected.key !== pinnedChoice.key
    || expected.label !== pinnedChoice.label && !(pin.selection.power.key === 'pro' && expected.label === 'Pro'))
    return { error: 'model_mismatch' };
  const current = websiteChatPickerState();
  if (current.triggerCount !== 1 || !current.trigger || !current.enabled(current.trigger)
    || !websiteChatClosedHeaderMatches(current, pin.selection.power, pin) || current.duplicate || current.conflicting || current.indicatorInvalid
    || current.selectionAmbiguous || current.navigationAmbiguous) return { error: 'model_unverified' };
  // One replacement may retain negative history while pending. Its observer
  // never transfers the original pin or creates positive model evidence.
  if (current.trigger !== pin.headerTrigger && !websiteChatClaimProvisionalHeader(pin, current))
    return { error: 'model_mismatch' };
  const diagnostic = { stage: 'deferred_model', rule: null };
  const reject = (rule, value) => { if (value && diagnostic.rule == null) diagnostic.rule = rule; return value; };
  if (reject('header_power', current.headerPower && current.headerPower.key !== pin.selection.power.key)
    || reject('slider_power', current.semanticSlider && current.semanticSlider.getAttribute('aria-valuenow')
      !== String(websiteChatPowers.findIndex(power => power.key === pin.selection.power.key)))
    || reject('checked_family', current.checkedFamily && current.checkedFamily.key !== pin.selection.family.key)) {
    websiteChatInvalidatePin(pin, 'semantic_mutation', Object.freeze(diagnostic), 'deferred_model');
    return { error: 'model_mismatch' };
  }
  return { modelVerificationPending: true };
}
function chatGPTResponseReadSnapshot() {
  const visible = node => !!node && node.isConnected && node.getClientRects().length > 0
    && getComputedStyle(node).visibility !== 'hidden' && !node.closest('[inert], [aria-hidden="true"]');
  const enabled = node => visible(node) && !node.disabled && node.getAttribute('aria-disabled') !== 'true';
  const roots = chatGPTMessageRoots('assistant');
  const nodes = roots.map(node => node.getAttribute('data-markdown-text-style') === 'assistant-message' ? node
    : node.querySelector('[data-markdown-text-style="assistant-message"]') || node.querySelector('.markdown')
      || node.querySelector('[data-message-author-role="assistant"]')
      || (node.getAttribute('data-message-author-role') === 'assistant' ? node : null)).filter(visible);
  const answers = nodes.filter(node => !nodes.some(other => other !== node && other.contains(node)));
  const answer = answers.at(-1);
  const scope = chatGPTAnswerCopyScope(answer, answers, chatGPTMessageRoots('user'), visible, enabled);
  const footer = scope.footer;
  const copies = footer ? scope.copies.map(node => ({ node, enabled: enabled(node) })) : [];
  const extraction = modelResponseExtraction(answer);
  return { roots, answers, answer, footer, copies, association: scope.association || null,
    text: modelResponseText(answer, extraction).slice(0, 220_001),
    literalDIL: extraction.flags?.selectedExtraction === 'literal_dil',
    busy: [...document.querySelectorAll('button[data-testid="stop-button"], button[aria-label="Stop streaming"], button[aria-label="Stop generating"], button[aria-label="Stop"]')].some(visible),
    users: chatGPTMessageRoots('user').map(root => {
      const body = chatGPTUserBody(root);
      return { root, body, text: normalizedFirstBody(body) };
    }) };
}
function chatGPTResponseSnapshotMatches(captured, observed) {
  const current = chatGPTResponseReadSnapshot();
  const same = (left, right) => left.length === right.length && left.every((value, index) => value === right[index]);
  return observed.busy === false && observed.answerComplete === true && observed.text === captured.text
    // Matching fallback bytes cannot retain a literal source proof whose
    // current source visibility/structure changed during the final picker await.
    && (observed.completionEvidence?.codeStructure?.selectedExtraction !== 'literal_dil'
      || captured.literalDIL === true && current.literalDIL === true)
    && observed.responseCount === captured.answers.length && observed.userCount === captured.users.length
    && captured.busy === false && current.busy === false && !!captured.answer && captured.answer.isConnected
    && !!captured.footer && captured.footer.isConnected && current.answer === captured.answer && current.footer === captured.footer
    && chatGPTCopyAssociationMatches(current.association, captured.association)
    && current.text === captured.text && same(current.roots, captured.roots) && same(current.answers, captured.answers)
    && current.copies.length === captured.copies.length && captured.copies.some(copy => copy.enabled)
    && current.copies.every((copy, index) => copy.node === captured.copies[index].node && copy.enabled === captured.copies[index].enabled)
    && current.users.length === captured.users.length && current.users.every((user, index) => {
      const previous = captured.users[index];
      return user.root === previous.root && user.body === previous.body && user.body?.isConnected && user.text === previous.text;
    });
}
// Native supplies only the candidate it already waited on. Check the current
// exact body, completion footer and Stop state before opening any picker. This
// cannot prove a model or complete a response: a match only permits the normal
// fresh full proof; a mismatch uses this invocation's ordinary deferred read.
function chatGPTQuietCompletionPrecheck(request) {
  if (!Object.prototype.hasOwnProperty.call(request, 'quietCompletionCandidate')) return null;
  const candidate = request.quietCompletionCandidate;
  if (!candidate || typeof candidate !== 'object' || Array.isArray(candidate)
    || Object.keys(candidate).sort().join(',') !== 'responseCount,text,userCount'
    || typeof candidate.text !== 'string' || !candidate.text.length
    || new TextEncoder().encode(candidate.text).length > 220_000
    || !Number.isSafeInteger(candidate.responseCount) || candidate.responseCount < 1 || candidate.responseCount > 10_000
    || !Number.isSafeInteger(candidate.userCount) || candidate.userCount < 1 || candidate.userCount > 16
    || request.provider !== 'chatgpt' || request.action !== 'inspect' || request.deferModelVerification !== false
    || request.expectedModelChoice == null || globalThis.__computaModelFirstSubmitted !== true
    || !Array.isArray(request.expectedUserCounts) || request.expectedUserCounts.length !== 1
    || request.expectedUserCounts[0] !== candidate.userCount || request.submissionSequence !== candidate.userCount
    || typeof request.expectedFirstUserFingerprint !== 'string' || !/^[a-f0-9]{64}$/.test(request.expectedFirstUserFingerprint))
    return { error: 'model_unverified' };
  const state = globalThis.__computaChatSubmissionState, record = state?.lastVerified;
  const current = chatGPTResponseReadSnapshot();
  return !!record && state.pending == null && chatGPTSubmissionContext(state)
    && record.phase === 'verified' && record.sequence === candidate.userCount && chatGPTSubmissionPins(record)
    && chatGPTSubmissionBodyIntact(record, current.users.map(user => user.root))
    && current.text === candidate.text && current.answers.length === candidate.responseCount
    && current.users.length === candidate.userCount && current.busy === false
    && !!current.answer && current.answer.isConnected && !!current.footer && current.footer.isConnected
    && current.copies.some(copy => copy.enabled);
}
// The main-world decoder supplies only a terminal candidate. It cannot bypass
// the isolated adapter's current submission, physical answer, footer or model
// proof. In particular the terminal event can precede an empty DIL render.
function chatGPTSingleJSONFence(text) {
  if (typeof text !== 'string' || !text.length || text.length > 220_000
    || new TextEncoder().encode(text).length > 220_000) return null;
  const normalized = text.replace(/\r\n/g, '\n');
  if (normalized.includes('\r') || !normalized.startsWith('```json\n')) return null;
  const end = normalized.endsWith('\n```\n') ? normalized.length - 5
    : normalized.endsWith('\n```') ? normalized.length - 4 : -1;
  if (end < 8) return null;
  const body = normalized.slice(8, end);
  if (!body || body.includes('```') || body.includes('<escape>') || body.includes('</escape>')) return null;
  let value;
  try { value = JSON.parse(body); } catch { return null; }
  return value && !Array.isArray(value) && ['message', 'tool_calls'].includes(value.type) ? body : null;
}

// Raw envelopes are admitted only by the separately identified stream-run
// renderer below. Parsing validates the entire source without rewriting bytes;
// the native response codec still validates the envelope and allowed tools.
function chatGPTWholeJSONEnvelope(text) {
  if (typeof text !== 'string' || !text.length || text.length > 220_000
    || new TextEncoder().encode(text).length > 220_000) return false;
  let value;
  try { value = JSON.parse(text); } catch { return false; }
  return value !== null && typeof value === 'object' && !Array.isArray(value)
    && ['message', 'tool_calls'].includes(value.type);
}

// This is the observed text-only renderer shape, not a DIL/Markdown parser.
// Every text leaf is accounted for; a hidden placeholder must be truly empty.
function chatGPTLiteralDILDecline(report, reason, detail = null) {
  try { if (report) report(reason, detail); } catch { /* Diagnostics cannot alter extraction. */ }
  return null;
}
function chatGPTLiteralDILText(answer, messageID, report = null) {
  if (!answer?.isConnected || typeof messageID !== 'string') return chatGPTLiteralDILDecline(report, 'text_context');
  const children = node => [...node.childNodes];
  const only = (node, expected) => {
    const actual = children(node);
    return actual.length === expected.length && actual.every((value, index) => value === expected[index]);
  };
  const attrs = (node, allowed) => [...node.attributes].every(attribute => allowed.includes(attribute.name));
  const physical = node => {
    if (!node?.isConnected || node.nodeType !== 1 || node.getClientRects().length === 0
      || node.closest('[inert], [aria-hidden="true"], [hidden]')) return false;
    const style = getComputedStyle(node);
    if (style.display === 'none' || style.visibility !== 'visible' || !(Number(style.opacity) > 0)) return false;
    for (const pseudo of ['::before', '::after'])
      if (!['none', 'normal', '""', "''"].includes(getComputedStyle(node, pseudo).content)) return false;
    return true;
  };
  for (let node = answer.parentElement, depth = 0; node; node = node.parentElement) {
    if (++depth > 64) return chatGPTLiteralDILDecline(report, 'text_ancestor_limit');
    if (!node.isConnected || node.closest('[inert], [aria-hidden="true"], [hidden]')) return chatGPTLiteralDILDecline(report, 'text_ancestor_visibility');
    const style = getComputedStyle(node);
    if (style.display === 'none' || style.visibility !== 'visible' || !(Number(style.opacity) > 0)) return chatGPTLiteralDILDecline(report, 'text_ancestor_visibility');
  }
  const sources = [...answer.querySelectorAll('[data-dil-source-message-id]')];
  if (sources.length !== 1) return chatGPTLiteralDILDecline(report, 'text_source_count');
  const source = sources[0], layout = source.children[0], hidden = layout?.children[0], portal = layout?.children[1];
  const dil = portal?.children[0], paragraph = dil?.children[0];
  const run = source.childNodes.length === 2, tail = run ? source.childNodes[1] : null;
  const classes = (node, fixed, prefixes) => {
    if (node.classList.length !== fixed.length + prefixes.length) return false;
    const names = [...node.classList];
    return names.length === fixed.length + prefixes.length && fixed.every(name => names.includes(name))
      && prefixes.every(prefix => names.some(name => name.startsWith(prefix)
        && /^[A-Za-z0-9_-]{1,64}$/.test(name.slice(prefix.length))));
  };
  const customStyle = (node, pattern) => {
    const value = node.getAttribute('style');
    return typeof value === 'string' && value.length <= 128 && pattern.test(value);
  };
  const emptyContents = node => {
    if (!node?.isConnected || node.tagName !== 'DIV' || node.namespaceURI !== 'http://www.w3.org/1999/xhtml'
      || node.getAttribute('class') !== 'contents' || !attrs(node, ['class'])
      || node.childNodes.length !== 0 || node.textContent !== ''
      || node.closest('[inert], [aria-hidden="true"], [hidden]')) return false;
    const style = getComputedStyle(node);
    return style.display === 'contents' && style.visibility === 'visible' && style.opacity === '1'
      && ['::before', '::after'].every(pseudo => ['none', 'normal', '""', "''"].includes(getComputedStyle(node, pseudo).content));
  };
  if (source.tagName !== 'DIV' || source.getAttribute('data-dil-source-message-id') !== messageID
    || source.getAttribute('data-chatgpt-copy-reference') !== '0' || source.getAttribute('data-markdown-copy') !== 'contents'
    || !attrs(source, ['class', 'data-dil-source-message-id', 'data-chatgpt-copy-reference', 'data-markdown-copy'])
    || !only(answer, [source])) return chatGPTLiteralDILDecline(report, 'text_source_shape');
  if (!layout || layout.tagName !== 'DIV' || !attrs(layout, ['class'])
    || (run ? !only(source, [layout, tail]) || !emptyContents(tail)
      || layout.getAttribute('class') !== '[--entity-prose-inset:0px]'
      || !classes(source, ['my-4', 'first:mt-0', 'last:mb-0', 'empty:hidden'], [])
      : !only(source, [layout]))) return chatGPTLiteralDILDecline(report, 'text_layout_shape');
  if (!hidden || hidden.tagName !== 'DIV' || hidden.getAttribute('hidden') !== ''
    || !attrs(hidden, ['hidden']) || children(hidden).length !== 0 || hidden.textContent !== ''
    || hidden.getClientRects().length !== 0 || getComputedStyle(hidden).display !== 'none') return chatGPTLiteralDILDecline(report, 'text_hidden_placeholder');
  if (!portal || portal.tagName !== 'DIV' || !attrs(portal, ['class', 'data-theme', 'style'])
    || !only(layout, [hidden, portal])
    || run && !customStyle(portal, /^\s*--puik-portal-zoom:\s*1\s*;?\s*$/))
    return chatGPTLiteralDILDecline(report, 'text_portal_shape');
  if (!dil) return chatGPTLiteralDILDecline(report, 'text_dil_missing');
  if (dil.tagName !== 'DIV') return chatGPTLiteralDILDecline(report, 'text_dil_tag');
  if (!only(portal, [dil])) return chatGPTLiteralDILDecline(report, 'text_dil_children');
  if (dil.getAttribute('data-dil-message-id') !== messageID) return chatGPTLiteralDILDecline(report, 'text_dil_message_id');
  if (dil.getAttribute(run ? 'data-dil-response' : 'data-d-inline-reveal') !== '')
    return chatGPTLiteralDILDecline(report, 'text_dil_marker');
  if (dil.getAttribute('data-d-direction') !== 'col') return chatGPTLiteralDILDecline(report, 'text_dil_direction');
  if (dil.getAttribute('dir') !== 'auto') return chatGPTLiteralDILDecline(report, 'text_dil_dir');
  const dilAttributes = ['class', 'dir', run ? 'data-dil-response' : 'data-d-inline-reveal', 'data-d-direction', 'data-dil-message-id'];
  if (!attrs(dil, dilAttributes)) {
    // Distinguish only this exact extra empty marker; both shapes stay rejected.
    const oppositeMarker = run ? 'data-d-inline-reveal' : 'data-dil-response';
    try {
      if (dil.attributes.length <= dilAttributes.length + 1 && dil.getAttribute(oppositeMarker) === ''
        && attrs(dil, [...dilAttributes, oppositeMarker]))
        return chatGPTLiteralDILDecline(report, 'text_dil_opposite_marker_empty');
    } catch { /* Diagnostic failure retains the original attribute rejection. */ }
    return chatGPTLiteralDILDecline(report, 'text_dil_attributes');
  }
  if (!paragraph || paragraph.tagName !== 'P' || !only(dil, [paragraph])
    || paragraph.getAttribute('data-d-text-flow') !== '' || paragraph.getAttribute('data-d-component') !== 'text'
    || !attrs(paragraph, ['class', 'data-d-text-flow', 'data-d-component'])) return chatGPTLiteralDILDecline(report, 'text_paragraph_shape');
  const pair = (node, prefixes) => prefixes.every(prefix => [...node.classList]
    .some(name => name.startsWith(prefix) && /^[A-Za-z0-9_-]{1,64}$/.test(name.slice(prefix.length))));
  if (!pair(portal, ['PortalBoundary-', 'Renderer-']) || !pair(dil, ['DilRenderer-', 'DilResponseRoot-'])
    || run && (!classes(portal, ['relative'], ['PortalBoundary-', 'Renderer-'])
      || !classes(dil, [], ['DilRenderer-', 'DilResponseRoot-', 'Reveal-'])
      || !classes(paragraph, [], ['TextBase-', 'Text-']))) return chatGPTLiteralDILDecline(report, 'text_renderer_classes');
  // A separate plaintext profile accounts for every original direct Text
  // child. Reading data preserves literal whitespace without rendered-text
  // reconstruction; neither an element nor even an empty comment is ignored.
  const directCount = paragraph.childNodes.length;
  if (directCount >= 1 && directCount <= 128) {
    const nodes = children(paragraph);
    if (nodes.length !== directCount) return chatGPTLiteralDILDecline(report, 'text_span_count');
    if (nodes.every(node => node.nodeType === 3)) {
      if (paragraph.ownerDocument !== document) return chatGPTLiteralDILDecline(report, 'text_context');
      if (![answer, source, layout, portal, dil, paragraph].every(physical))
        return chatGPTLiteralDILDecline(report, 'text_physical');
      let text = '';
      const fragments = [];
      for (const node of nodes) {
        if (!node.isConnected || node.parentNode !== paragraph || node.parentElement !== paragraph
          || node.ownerDocument !== document)
          return chatGPTLiteralDILDecline(report, 'text_span_shape');
        const fragment = node.data;
        if (typeof fragment !== 'string') return chatGPTLiteralDILDecline(report, 'text_span_shape');
        if (fragment.length > 220_000 - text.length) return chatGPTLiteralDILDecline(report, 'text_size');
        fragments.push(fragment); text += fragment;
      }
      if (!text.length) return chatGPTLiteralDILDecline(report, 'text_span_shape');
      // Lone UTF-16 surrogates have no byte-exact UTF-8 representation.
      for (let index = 0; index < text.length; index++) {
        const unit = text.charCodeAt(index);
        if (unit >= 0xD800 && unit <= 0xDBFF) {
          const next = text.charCodeAt(++index);
          if (!(next >= 0xDC00 && next <= 0xDFFF)) return chatGPTLiteralDILDecline(report, 'text_context');
        } else if (unit >= 0xDC00 && unit <= 0xDFFF) return chatGPTLiteralDILDecline(report, 'text_context');
      }
      if (new TextEncoder().encode(text).length > 220_000) return chatGPTLiteralDILDecline(report, 'text_size');
      if (text !== paragraph.textContent || text !== source.textContent || text !== answer.textContent)
        return chatGPTLiteralDILDecline(report, 'text_mismatch');
      const current = children(paragraph);
      if (current.length !== nodes.length || current.some((node, index) => node !== nodes[index]
        || !node.isConnected || node.parentNode !== paragraph || node.parentElement !== paragraph
        || node.ownerDocument !== document || node.data !== fragments[index]))
        return chatGPTLiteralDILDecline(report, 'text_mismatch');
      return { text, displayed: null, directText: true };
    }
  }
  // The observed run profile has one text leaf; do not inventory unknown siblings.
  if (run && paragraph.childNodes.length !== 1) return chatGPTLiteralDILDecline(report, 'text_span_count');
  const spans = children(paragraph);
  if (!spans.length || spans.length > 128) return chatGPTLiteralDILDecline(report, 'text_span_count');
  if (![answer, source, layout, portal, dil, paragraph].every(physical)) return chatGPTLiteralDILDecline(report, 'text_physical');
  if (run) {
    const span = spans[0];
    if (spans.length !== 1 || span.nodeType !== 1 || span.tagName !== 'SPAN' || !physical(span)
      || span.getAttribute('data-d-stream-run') !== '' || span.getAttribute('data-d-text-flow') !== 'run'
      || !attrs(span, ['data-d-stream-run', 'data-d-text-flow', 'style'])
      || !customStyle(span, /^\s*--d-stream-ink:\s*rgb\(\s*13\s*,\s*13\s*,\s*13\s*\)\s*;?\s*$/)
      || span.childNodes.length !== 1 || span.childNodes[0].nodeType !== 3 || !span.textContent.length)
      return chatGPTLiteralDILDecline(report, 'text_span_shape');
    const text = span.textContent;
    if (text.length > 220_000) return chatGPTLiteralDILDecline(report, 'text_size');
    if (text !== answer.textContent || text !== source.textContent || text !== paragraph.textContent)
      return chatGPTLiteralDILDecline(report, 'text_mismatch');
    return { text, displayed: null, run: true };
  }
  let text = '', displayed = '';
  for (const span of spans) {
    if (span.nodeType !== 1 || span.tagName !== 'SPAN' || !physical(span)
      || span.getAttribute('data-d-text-flow') !== 'word' || span.getAttribute('data-d-stream-word') !== ''
      || !attrs(span, ['data-d-text-flow', 'data-d-stream-word']) || span.childElementCount !== 0
      || children(span).some(node => node.nodeType !== 3) || !span.textContent.length) return chatGPTLiteralDILDecline(report, 'text_span_shape');
    text += span.textContent;
    // Only the terminal line break of each observed word span is a presentation
    // separator. Internal whitespace, JSON escapes and string bytes stay exact.
    displayed += span.textContent.replace(/\r?\n$/, ' ');
    if (text.length > 220_000) return chatGPTLiteralDILDecline(report, 'text_size');
  }
  if (displayed.endsWith(' ')) displayed = displayed.slice(0, -1);
  if (text !== answer.textContent || text !== source.textContent || text !== paragraph.textContent) return chatGPTLiteralDILDecline(report, 'text_mismatch');
  return { text, displayed };
}

// Read exact JSON bytes only from the two fully accounted observed DIL
// text shapes. These DOM IDs establish structural consistency, never native
// submission/model/response authority. The ordinary completion proof still runs.
function chatGPTLiteralDILResponse(answer, expectedMessageID = null, report = null) {
  const sources = answer ? [...answer.querySelectorAll('[data-dil-source-message-id]')] : [];
  if (sources.length !== 1) return chatGPTLiteralDILDecline(report, 'response_source_count');
  const id = sources[0].getAttribute('data-dil-source-message-id');
  if (typeof id !== 'string' || !/^[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}$/.test(id)
    || expectedMessageID !== null && id !== expectedMessageID) return chatGPTLiteralDILDecline(report, 'response_source_id');
  let scope = null;
  for (let node = answer, depth = 0; node && depth < 5; depth++, node = node.parentElement)
    if (node.getAttribute('data-chatgpt-selection-message-id') !== null) { scope = node; break; }
  if (!scope?.isConnected || scope.getAttribute('data-chatgpt-selection-message-id') !== id) return chatGPTLiteralDILDecline(report, 'response_selection_scope');
  const assistantSelector = '[data-message-author-role="assistant"], [data-markdown-text-style="assistant-message"], article[data-turn="assistant"]';
  const candidates = [...(scope.matches(assistantSelector) ? [scope] : []), ...scope.querySelectorAll(assistantSelector)];
  if (candidates.length > 64) return chatGPTLiteralDILDecline(report, 'response_assistant_limit');
  const roots = candidates.filter(node => !candidates.some(other => other !== node && other.contains(node)));
  if (roots.length !== 1 || !(roots[0] === answer || roots[0].contains(answer))
    || scope.querySelector('[data-message-author-role="user"], [data-markdown-text-style="user-message"], article[data-turn="user"], [data-user-message-bubble]')) return chatGPTLiteralDILDecline(report, 'response_assistant_scope');
  const literal = chatGPTLiteralDILText(answer, id, report);
  if (!literal) return null;
  if (chatGPTSingleJSONFence(literal.text) === null && !((literal.run || literal.directText === true) && chatGPTWholeJSONEnvelope(literal.text)))
    return chatGPTLiteralDILDecline(report, 'response_fence');
  const plainFailure = (node, outerAncestor = false) => {
    if (node.namespaceURI !== 'http://www.w3.org/1999/xhtml') return 'namespace';
    const style = getComputedStyle(node);
    if (style.textTransform !== 'none') return 'text_transform';
    if (style.webkitTextSecurity !== 'none') return 'text_security';
    if (style.contentVisibility === 'hidden') return 'content_visibility';
    if (style.filter !== 'none') return 'filter';
    if (!outerAncestor && style.clipPath !== 'none') return 'clip_path';
    return null;
  };
  // The literal helper has already bounded and accounted for this whole tree.
  // Its one truly empty hidden placeholder supplies no source bytes.
  if ([answer, ...answer.querySelectorAll('*')].some(node => !node.hasAttribute('hidden') && plainFailure(node) !== null)) return chatGPTLiteralDILDecline(report, 'response_masking');
  // Clipping outside the fully accounted answer changes painting, not its
  // authored text bytes. Ordinary offscreen/scrolling source reads retain
  // their existing semantics; this is not a claim that every pixel is visible.
  // Source-local clipping and all other visibility/identity checks remain.
  for (let node = answer, depth = 0; node; node = node.parentElement) {
    if (++depth > 64) return chatGPTLiteralDILDecline(report, 'response_ancestor_limit');
    const property = plainFailure(node, node !== answer);
    if (property !== null) {
      // First failed predicate only; no computed value or arbitrary tag leaves this read.
      let detail = null;
      try {
        const tag = String(node.tagName).toLowerCase();
        detail = { depth, tag: ['div', 'span', 'article', 'section', 'main', 'body', 'html', 'form', 'aside'].includes(tag) ? tag : 'other', property };
      } catch { /* Keep the original rejection if diagnostics are unavailable. */ }
      return chatGPTLiteralDILDecline(report, 'response_ancestor_masking', detail);
    }
    const selectionID = node.getAttribute('data-chatgpt-selection-message-id');
    if (selectionID !== null && selectionID !== id) return chatGPTLiteralDILDecline(report, 'response_selection_id');
  }
  return literal.text;
}

function chatGPTTerminalResponseTextRelation(source, answer, extraction, messageID) {
  if (typeof source !== 'string' || source.length > 220_000 || new TextEncoder().encode(source).length > 220_000
    || typeof extraction?.text !== 'string') return null;
  if (extraction.flags?.selectedExtraction === 'literal_dil') {
    // Equal bytes cannot substitute for the independent terminal message-ID join.
    const literal = chatGPTLiteralDILResponse(answer, messageID);
    if (literal === null || literal !== extraction.text) return null;
    const fenced = chatGPTSingleJSONFence(literal) !== null;
    if (source === literal) return fenced ? 'dil_literal_json_fence' : 'exact';
    return fenced && source === '<escape>' + literal + '</escape>' ? 'dil_escaped_literal_json_fence' : null;
  }
  if (source === extraction.text) return 'exact';
  const fence = chatGPTSingleJSONFence(source);
  if (fence !== null && extraction.flags?.selectedExtraction === 'raw_code'
    && extraction.flags?.extractionReason === 'accepted_literal_code') {
    const code = extraction.text.replace(/\r\n/g, '\n');
    if (!code.includes('\r') && (code === fence || code === fence + '\n')) return 'json_code_fence';
  }
  if (extraction.flags?.selectedExtraction !== 'rendered_fallback' || extraction.code || extraction.blocks?.length) return null;
  const literal = chatGPTLiteralDILText(answer, messageID);
  if (!literal || chatGPTSingleJSONFence(literal.text) === null || extraction.text !== literal.displayed) return null;
  if (source === literal.text) return 'dil_literal_json_fence';
  // One exact wrapper was observed on this exact physical text-only renderer.
  // No general provider escape semantics or source rewriting is inferred.
  return source === '<escape>' + literal.text + '</escape>' ? 'dil_escaped_literal_json_fence' : null;
}

function chatGPTTerminalCompletionMatches(observed) {
  const candidate = input.terminalCompletionCandidate;
  const finish = reason => {
    // Content-free rejection facts only. They never supply a match bit or
    // alter a busy/error/preparation read, and are recomputed for this read.
    try {
      if (input.action === 'inspect' && !observed.error && observed.busy === false && observed.answerComplete === true) {
        const path = location.pathname;
        const routeKind = path === '/' ? 'root'
          : /^\/c\/local-chatgpt(?:%3[Aa]|:)[A-Za-z0-9-]+\/?$/.test(path) ? 'local'
            : /^\/c\/[a-f0-9]{8}-[a-f0-9]{4}-[a-f0-9]{4}-[a-f0-9]{4}-[a-f0-9]{12}\/?$/.test(path) ? 'server' : 'other';
        observed.terminalCompletionDiagnostic = { reason, routeKind };
      }
    } catch { /* Diagnostics cannot change completion admission. */ }
    return reason === 'matched';
  };
  const keys = ['correlationID', 'sequence', 'inputSHA256', 'inputMessageID', 'conversationID', 'messageID', 'text'];
  const uuid = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/;
  if (candidate == null) return finish('absent_candidate');
  if (!candidate || typeof candidate !== 'object' || Array.isArray(candidate)
    || Object.keys(candidate).length !== keys.length || !keys.every(key => Object.hasOwn(candidate, key))
    || !['correlationID', 'inputMessageID', 'conversationID', 'messageID'].every(key => typeof candidate[key] === 'string' && uuid.test(candidate[key]))
    || typeof candidate.inputSHA256 !== 'string' || !/^[a-f0-9]{64}$/.test(candidate.inputSHA256)
    || !Number.isSafeInteger(candidate.sequence) || candidate.sequence < 1 || candidate.sequence > 16
    || typeof candidate.text !== 'string' || candidate.text.length === 0 || new TextEncoder().encode(candidate.text).length > 220_000
    || input.provider !== 'chatgpt' || input.action !== 'inspect' || input.submissionSequence !== candidate.sequence
    || !Array.isArray(input.expectedUserCounts) || ![1, 2].includes(input.expectedUserCounts.length)
    || !input.expectedUserCounts.includes(candidate.sequence)
    || !input.expectedUserCounts.every(count => count === candidate.sequence || count === candidate.sequence - 1)
    || window !== window.top || location.origin !== 'https://chatgpt.com' || document.URL !== input.expectedURL) return finish('context_invalid');
  if (location.pathname !== '/c/' + candidate.conversationID) return finish('route_mismatch');
  if (globalThis.__computaModelOwner !== input.ownerToken) return finish('context_invalid');
  if (observed.error || observed.busy !== false || observed.answerComplete !== true
    || observed.userCount !== candidate.sequence) return finish('current_body_invalid');
  const state = globalThis.__computaChatSubmissionState, record = state?.lastVerified;
  if (!record || state.pending != null || !chatGPTSubmissionContext(state)
    || record.phase !== 'verified' || record.sequence !== candidate.sequence || !chatGPTSubmissionPins(record)) return finish('context_invalid');
  const current = chatGPTResponseReadSnapshot();
  if (current.busy !== false || !current.answer?.isConnected || !current.footer?.isConnected
    || current.text !== observed.text || current.answers.length !== observed.responseCount
    || current.users.length !== candidate.sequence || !current.copies.some(copy => copy.enabled)
    || !chatGPTSubmissionBodyIntact(record, current.users.map(user => user.root))) return finish('current_body_invalid');
  const relation = chatGPTTerminalResponseTextRelation(candidate.text, current.answer,
    modelResponseExtraction(current.answer), candidate.messageID);
  if (!relation) return finish('text_relation');
  // This attribute was observed on the final assistant's containing element,
  // after the decoded terminal event. Never borrow an ID from another turn.
  let scope = current.answer;
  for (let depth = 0; scope && depth < 5; depth++, scope = scope.parentElement) {
    if (scope.getAttribute('data-chatgpt-selection-message-id') !== null) {
      const matches = scope.isConnected && scope.getAttribute('data-chatgpt-selection-message-id') === candidate.messageID
        && current.answers.filter(answer => answer === scope || scope.contains(answer)).length === 1
        && !current.users.some(user => user.root === scope || scope.contains(user.root));
      if (matches) observed.terminalCompletionRepresentation = relation;
      return finish(matches ? 'matched' : 'assistant_id');
    }
  }
  return finish('assistant_id');
}
function chatGPTFinalizeResponseRead(observed) {
  delete observed.terminalCompletionDiagnostic;
  if (observed.error) return observed;
  const terminalChecked = () => {
    // Never retain a positive bit from an earlier read or across an await.
    delete observed.terminalCompletionMatched;
    delete observed.terminalCompletionRepresentation;
    delete observed.terminalCompletionDiagnostic;
    if (chatGPTTerminalCompletionMatches(observed)) observed.terminalCompletionMatched = true;
    return observed;
  };
  if (!chatGPTFinalResponseSnapshot) return terminalChecked();
  if (!websiteChatInvocationLease || globalThis.__computaChatActiveInvocation !== websiteChatInvocationLease
    || websiteChatInvocationLease.document !== document || window !== window.top
    || location.origin !== 'https://chatgpt.com' || document.URL !== input.expectedURL
    || globalThis.__computaModelOwner !== input.ownerToken) return { error: 'document_changed' };
  const pin = globalThis.__computaChatPresetPin;
  websiteChatDrainPinnedMutations(pin);
  const picker = websiteChatPickerState();
  const proof = chatGPTFinalResponseSnapshot;
  if (chatGPTComposerChoice(proof.expected)) {
    if (!websiteModelChoiceEqual(input.expectedModelChoice, proof.expected)
      || proof.composerPin !== globalThis.__computaChatComposerChoice
      || !chatGPTComposerEvidence(proof.expected).modelEvidence) return { error: 'model_mismatch' };
  } else if (!pin || pin !== proof.pin || pin.headerTrigger !== proof.header || pin.selection !== proof.selection
    || pin.owner !== input.ownerToken || pin.document !== document || pin.invalidated === true
    || pin.selection?.family?.key !== proof.family || pin.selection?.power?.key !== proof.power
    || picker.trigger !== proof.header || !websiteChatClosedHeaderMatches(picker, pin.selection.power, pin)
    || !websiteModelChoiceEqual(input.expectedModelChoice, proof.expected))
    return { error: 'model_mismatch' };
  if (!chatGPTProductModeProof()) return { error: 'product_mode_unverified' };
  if (!chatGPTTemporaryVerified()) return { error: 'temporary_mode_unverified' };
  const first = globalThis.__computaModelFirstProof;
  if (proof.users.length > 0 && (!first || first.marker !== input.expectedFirstUserMarker
    || first.fingerprint !== proof.fingerprint || observed.firstUserFingerprint !== proof.fingerprint
    || input.expectedFirstUserFingerprint != null && input.expectedFirstUserFingerprint !== proof.fingerprint))
    return { error: 'conversation_changed', detail: 'first_user_message' };
  return chatGPTResponseSnapshotMatches(chatGPTFinalResponseSnapshot, observed)
    ? terminalChecked() : { error: 'conversation_changed', detail: 'response_changed' };
}
// ChatGPT alone can defer in-flight reads. Keep the shared full-proof control
// layer byte-identical; every nondeferred read still executes that original path.
const websiteChatFullDrainPinnedMutations = websiteChatDrainPinnedMutations;
websiteChatDrainPinnedMutations = function(pin) {
  websiteChatFullDrainPinnedMutations(pin);
  websiteChatDrainProvisionalHeader(pin);
};
// Controlled first-Instant ordering: wait for the current exact editor and
// enabled Send without inferring why either is still unavailable. This performs
// no action and cannot replace the unchanged full picker proof that follows.
let chatGPTFirstInsertFinalDeadline = null;
function chatGPTAwaitFirstInsertEditor(request, observed) {
  if (observed.error || observed.inserted !== true || request.action !== 'insert'
    || request.expectedModelChoice?.key !== 'chat/latest/instant' || request.submissionSequence !== 1
    || request.submissionMarker !== request.expectedFirstUserMarker
    || !Array.isArray(request.expectedSubmissionProofs) || request.expectedSubmissionProofs.length !== 0
    || request.expectedFirstUserFingerprint != null || request.expectedConversation != null) return null;
  const state = globalThis.__computaChatSubmissionState, record = state?.pending;
  const pin = globalThis.__computaChatPresetPin, attempt = globalThis.__computaModelSelection;
  if (!record || !pin || !attempt?.completed) return null;
  const started = chatGPTPreparationNow();
  const until = Date.now() + 1_800, originalDocument = document, originalURL = document.URL;
  const invocation = websiteChatInvocationLease, selection = pin.selection;
  const canonical = record.canonical, fingerprint = record.fingerprint, familyKey = selection?.family?.key;
  const visible = node => !!node && node.isConnected && node.getClientRects().length > 0
    && getComputedStyle(node).visibility !== 'hidden' && !node.closest('[inert], [aria-hidden="true"]');
  const enabled = node => visible(node) && !node.disabled && node.getAttribute('aria-disabled') !== 'true';
  const composers = () => [...new Set(document.querySelectorAll(websiteChatEditorSelectors().join(', ')))].filter(visible);
  const sends = () => [...new Set(document.querySelectorAll('button[data-testid="send-button"], button[aria-label="Send prompt"], '
    + 'button[aria-label="Send message"], button[aria-label="Send"]'))].filter(visible);
  const composerCandidates = composers(), sendCandidates = sends();
  // This is a read-only ordering hint, not control dispatch or body binding.
  // Zero controls may be a pending mount; no positive proof uses that state.
  if (composerCandidates.length > 1 || sendCandidates.length > 1) return { error: 'composer_unavailable' };
  let send = sendCandidates[0] || null, editorReady = false;
  const failure = () => {
    if (window !== window.top || document !== originalDocument || document.URL !== originalURL
      || document.URL !== request.expectedURL || location.origin !== 'https://chatgpt.com'
      || !invocation || websiteChatInvocationLease !== invocation || globalThis.__computaChatActiveInvocation !== invocation
      || globalThis.__computaModelOwner !== request.ownerToken) return { error: 'document_changed' };
    if (globalThis.__computaChatSubmissionState !== state || state.pending !== record || state.lastVerified != null
      || state.revoked || state.document !== document || state.owner !== request.ownerToken
      || state.firstMarker !== request.expectedFirstUserMarker || !websiteModelChoiceEqual(state.modelChoice, request.expectedModelChoice)
      || record.document !== document || record.owner !== request.ownerToken
      || record.sequence !== 1 || record.marker !== request.submissionMarker || record.phase !== 'prepared'
      || record.root !== null || record.body !== null || record.expansionAttempted
      || record.canonical !== canonical || canonical !== chatGPTSubmissionCanonical(request.prompt)
      || record.fingerprint !== fingerprint || typeof fingerprint !== 'string' || !/^[a-f0-9]{64}$/.test(fingerprint)
      || globalThis.__computaModelFirstPrompt !== request.prompt || globalThis.__computaModelFirstSubmitted === true
      || globalThis.__computaModelFirstProof || chatGPTMessageRoots('user').length || chatGPTMessageRoots('assistant').length)
      return chatGPTSubmissionFailure(state, 'begin_admission', record);
    websiteChatDrainPinnedMutations(pin);
    if (globalThis.__computaChatPresetPin !== pin || globalThis.__computaModelSelection !== attempt
      || attempt.completed !== true || pin.invalidated === true || pin.owner !== request.ownerToken || pin.document !== document
      || pin.selection !== selection || selection?.family?.key !== familyKey || selection?.power?.key !== 'instant'
      || !websiteModelChoiceEqual(request.expectedModelChoice, websiteChatPresetChoice(selection.family, selection.power)))
      return { error: 'model_mismatch' };
    const picker = websiteChatPickerState();
    if (picker.trigger !== pin.headerTrigger || !websiteChatClosedHeaderMatches(picker, pin.selection.power, pin)
      || picker.duplicate || picker.conflicting || picker.indicatorInvalid || picker.selectionAmbiguous || picker.navigationAmbiguous)
      return { error: 'model_unverified' };
    if (!chatGPTProductModeProof()) return { error: 'product_mode_unverified' };
    if (!chatGPTTemporaryVerified()) return { error: 'temporary_mode_unverified' };
    const currentComposers = composers(), currentSends = sends();
    if (currentComposers.length > 1 || currentSends.length > 1
      || [...document.querySelectorAll('button[data-testid="stop-button"], button[aria-label="Stop streaming"], '
        + 'button[aria-label="Stop generating"], button[aria-label="Stop"]')].some(visible)) return { error: 'composer_unavailable' };
    send = currentSends[0] || null;
    editorReady = false;
    const composer = currentComposers[0];
    if (!composer) return null;
    if (!enabled(composer)) return { error: 'composer_unavailable' };
    const value = composer instanceof HTMLTextAreaElement ? composer.value : composer.innerText;
    if (typeof value !== 'string' || value.replace(/\r\n/g, '\n').trim() !== request.prompt.trim()
      || chatGPTSubmissionCanonical(value) !== record.canonical) return { error: 'prompt_not_inserted' };
    editorReady = true;
    return null;
  };
  let rejected = failure();
  if (rejected) return rejected;
  const readyAtEntry = editorReady && enabled(send);
  if (chatGPTPreparationTimingEnabled) chatGPTPreparationTiming.editorReadyAtEntry = readyAtEntry;
  if (readyAtEntry) {
    if (Date.now() >= until) return { error: 'send_unavailable' };
    chatGPTFirstInsertFinalDeadline = until;
    chatGPTPreparationRecord('editorReadinessMs', started);
    return null;
  }
  return (async () => {
    let clockFailed = false;
    try {
      const changed = await websiteModelWaitForChange(until, () => {
        rejected = failure(); return !!rejected || editorReady && enabled(send);
      }, 'model_wait', () => { clockFailed = true; }, true);
      if (rejected) return rejected;
      if (clockFailed || !changed || Date.now() >= until) return { error: 'send_unavailable' };
      rejected = failure();
      if (rejected) return rejected;
      if (Date.now() >= until || !editorReady || !enabled(send)) return { error: 'send_unavailable' };
      chatGPTFirstInsertFinalDeadline = until;
      return null;
    } finally { chatGPTPreparationRecord('editorReadinessMs', started); }
  })();
}
const websiteModelFullReadEvidence = websiteModelReadEvidence;
websiteModelReadEvidence = async function(provider, expected, openingRecovery = null, context = null) {
  const routeRecovery = provider === 'chatgpt' ? globalThis.__computaModelBoundFirstExpansion : null;
  const routeHeader = routeRecovery?.routeModelRemount;
  if (routeHeader && !chatGPTBoundRouteModelRemountIntact(routeRecovery)) return { error: 'model_mismatch' };
  // A route witness retained only negative history of this exact successor.
  // It cannot use the in-flight shortcut: the existing full readonly family /
  // power proof must transfer the original pin before any accepted result.
  const requireRouteModelProof = !!routeHeader && (!routeHeader.completed || routeRecovery.verified !== true);
  const routeProofExpired = () => requireRouteModelProof && chatGPTBoundRouteModelDeadlineFailed(routeRecovery);
  if (routeProofExpired()) return { error: 'model_unverified' };
  if (provider === 'chatgpt' && !requireRouteModelProof) {
    const deferred = websiteChatDeferredModelRead(expected, context);
    if (deferred) return deferred;
  }
  const pin = provider === 'chatgpt' ? globalThis.__computaChatPresetPin : null;
  const pending = pin?.provisionalHeader;
  if (pending && !pending.completed) {
    websiteChatDrainPinnedMutations(pin);
    if (pin.invalidated === true) return { error: 'model_mismatch' };
    pending.proofLease = websiteChatInvocationLease;
  }
  const precheckStarted = context?.scope === 'action_precheck' ? chatGPTPreparationNow() : null;
  const cappedContext = provider === 'chatgpt' && input.action === 'insert' && context?.scope === 'action_final_guard'
    && context.action === 'insert' && chatGPTFirstInsertFinalDeadline !== null
    ? { ...context, firstInsertDeadline: chatGPTFirstInsertFinalDeadline } : context;
  try {
    const result = await websiteModelFullReadEvidence(provider, expected, openingRecovery, cappedContext);
    if (routeProofExpired()) return { error: 'model_unverified' };
    if (pending && !pending.completed) {
      websiteChatDrainPinnedMutations(pin);
      if (pin.invalidated === true) return { error: 'model_mismatch' };
      if (!result.error && result.modelEvidence && globalThis.__computaChatPresetPin === pin
        && pin.headerTrigger === pending.header) {
        pending.completed = true;
        pending.observer.disconnect?.();
      }
    }
    if (requireRouteModelProof && !result.error && (!result.modelEvidence || !pending?.completed
      || pin !== routeRecovery.routeModelPin || pin.headerTrigger !== routeHeader.header
      || !websiteModelChoiceEqual(result.modelEvidence.selected, expected))) return { error: 'model_unverified' };
    return result;
  } finally {
    if (pending) pending.proofLease = null;
    if (context?.scope === 'action_precheck') chatGPTPreparationRecord('modelPrecheckMs', precheckStarted);
  }
};
const websiteModelFullFinalGuard = websiteModelFinalGuard;
websiteModelFinalGuard = async function(provider, request, observed, currentTemporary = null) {
  const candidate = provider === 'chatgpt' && !observed.error && request.action === 'inspect'
    && request.expectedModelChoice != null && request.deferModelVerification !== true
    && observed.answerComplete && observed.busy === false && observed.responseCount > 0
    ? chatGPTResponseReadSnapshot() : null;
  if (candidate && !chatGPTResponseSnapshotMatches(candidate, observed))
    return { error: 'conversation_changed', detail: 'response_changed' };
  const editorWait = provider === 'chatgpt' ? chatGPTAwaitFirstInsertEditor(request, observed) : null;
  const editorFailure = editorWait instanceof Promise ? await editorWait : editorWait;
  if (editorFailure) return editorFailure;
  const finalGuardStarted = chatGPTPreparationNow();
  let result;
  try {
    result = await websiteModelFullFinalGuard(provider, request, observed, currentTemporary);
    if (result.error === 'temporary_mode_unverified' && request.action === 'submit'
      && observed.submitted === true && provider === 'chatgpt' && request.submissionSequence === 1
      && request.expectedModelChoice != null && currentTemporary === chatGPTTemporaryVerified
      && chatGPTTemporaryOutlineVerified('waiting')) {
      // Between the optimistic echo and the thread mount the placeholder
      // has no visible outline. Wait once for paint, then re-read both
      // proofs. Never re-enter the page action or treat a timer as evidence.
      const pending = globalThis.__computaChatSubmissionState.pending;
      const deadline = Date.now() + 1500;
      for (let i = 0; i < 30 && Date.now() < deadline; i++) {
        await new Promise(resolve => setTimeout(resolve, 50));
        if (globalThis.__computaChatSubmissionState?.pending !== pending
          || !chatGPTTemporaryOutlineVerified('waiting')) break;
        if (!chatGPTRenderedTemporary() || !chatGPTTemporaryVerified()) continue;
        result = await websiteModelFullFinalGuard(provider, request, { ...observed, temporary: true }, currentTemporary);
        break;
      }
    }
  }
  finally { chatGPTPreparationRecord('finalGuardMs', finalGuardStarted); }
  if (result.error) return result;
  if (result.modelVerificationPending === true) {
    delete result.modelEvidence;
    return result;
  }
  if (candidate) {
    if (!chatGPTResponseSnapshotMatches(candidate, result))
      return { error: 'conversation_changed', detail: 'response_changed' };
    const pin = globalThis.__computaChatPresetPin;
    chatGPTFinalResponseSnapshot = { ...candidate, pin, composerPin: globalThis.__computaChatComposerChoice, header: pin?.headerTrigger,
      selection: pin?.selection, family: pin?.selection?.family?.key, power: pin?.selection?.power?.key,
      expected: result.modelEvidence?.selected, fingerprint: firstUserFingerprint };
  }
  return result;
};

// A fenced envelope keeps JSON escapes out of the website's Markdown parser.
// Admit only one literal code body with no author prose elsewhere in this answer.
function modelResponseExtraction(answer) {
  const flags = { literalCodeValidJSON: null, literalCodeKnownEnvelopeType: null,
    selectedExtraction: 'rendered_fallback', extractionReason: 'absent_answer' };
  let blocks = [], code = null;
  // A verified literal code body needs no rendered-text traversal. Read the
  // rendered fallback only after its unchanged structural checks decline.
  const fallback = reason => ({ text: answer ? (answer.innerText || answer.textContent || '').trim() : '',
    blocks, code, flags: { ...flags, extractionReason: reason } });
  if (!answer) return fallback('absent_answer');
  blocks = [...answer.querySelectorAll('pre')];
  const codes = [...answer.querySelectorAll('code')];
  if (codes.length === 1) code = codes[0];
  if (blocks.length > 1) return fallback('multiple_pre');
  if (codes.length !== 1) {
    if (codes.length === 0 && blocks.length === 0) {
      const literal = chatGPTLiteralDILResponse(answer, null, (reason, detail) => {
        flags.literalDILDecline = reason;
        if (detail !== null) flags.literalDILAncestorMasking = detail;
      });
      if (literal !== null) return { text: literal, blocks, code, flags: { ...flags,
        selectedExtraction: 'literal_dil', extractionReason: 'accepted_literal_dil' } };
    }
    return fallback(codes.length ? 'multiple_code' : 'missing_code');
  }
  const raw = code.textContent || '';
  if (blocks.length === 1 && !blocks[0].contains(code)) return fallback('outside_content');
  const noPre = blocks.length === 0;
  // Current ChatGPT also renders short code bodies in this exact DIV/CODE
  // structure. A generic CODE element without PRE is never admitted.
  const divCode = noPre && code.closest('code.block.text-size-code') === code
    && code.parentElement?.closest('div.text-size-chat.overflow-auto.outline-none.px-4.pt-0.pb-3') === code.parentElement;
  if (noPre && !divCode) return fallback('missing_pre');
  if (raw.length > 220_000) return fallback('oversized_code');
  let envelope;
  try { envelope = JSON.parse(raw); flags.literalCodeValidJSON = true; }
  catch { flags.literalCodeValidJSON = false; return fallback('invalid_json'); }
  const knownType = envelope && !Array.isArray(envelope) && ['message', 'tool_calls'].includes(envelope.type);
  flags.literalCodeKnownEnvelopeType = knownType ? envelope.type : 'unknown';
  if (!knownType) return fallback('unknown_envelope_type');
  // Both observed PRE and PRE-free widgets retain this structural core while
  // generated classes and border/header-height styling change. Bind the actual
  // preceding header to this sole code body; a footer or caption is insufficient.
  // PRE-free bodies still require the exact CODE/content identity above.
  const wrapper = (noPre ? code : blocks[0]).closest('div.relative.w-full.min-w-0.overflow-clip.contain-inline-size');
  const chrome = new Set();
  const visible = node => !!node && node.isConnected && node.getClientRects().length > 0
    && getComputedStyle(node).visibility !== 'hidden' && !node.closest('[inert], [aria-hidden="true"]');
  if (wrapper && wrapper !== answer && answer.contains(wrapper)
    && wrapper.querySelectorAll('pre').length === blocks.length && wrapper.querySelectorAll('code').length === 1) {
    let codeBranch = noPre ? code.parentElement : blocks[0];
    for (let depth = 0; codeBranch && codeBranch.parentElement !== wrapper && depth < 4; depth++)
      codeBranch = codeBranch.parentElement;
    const branches = [...wrapper.children];
    const codeIndex = codeBranch?.parentElement === wrapper ? branches.indexOf(codeBranch) : -1;
    const headers = [...wrapper.querySelectorAll('div.flex.items-center.font-sans.text-sm.select-none')]
      .filter(node => visible(node) && !node.closest('pre')
        && node.parentElement === wrapper && !node.querySelectorAll('pre, code').length
        && codeIndex >= 0 && branches.indexOf(node) >= 0 && branches.indexOf(node) < codeIndex);
    if (headers.length === 1) {
      const labels = [...headers[0].querySelectorAll('div.min-w-0.flex-1.truncate')].filter(node =>
        visible(node) && node.childElementCount === 0 && (node.textContent || '').trim() === 'JSON'
        && node.parentElement === headers[0]);
      const copyNodes = [...headers[0].querySelectorAll('button[aria-label="Copy"], button[aria-label="Copy code"]')].filter(visible);
      const copies = copyNodes.filter(node => !node.disabled && node.getAttribute('aria-disabled') !== 'true'
        && !(node.textContent || '').trim());
      if (labels.length === 1 && copies.length === 1 && copyNodes.length === 1) {
        chrome.add(labels[0]); chrome.add(copies[0]);
      }
    }
  }
  if (noPre && chrome.size !== 2) return fallback('outside_content');
  let visited = 0, scanLimit = false;
  const onlyCodeAndWhitespace = node => {
    if (++visited > 10_000) { scanLimit = true; return false; }
    if (node === code || chrome.has(node)) return true;
    if (node.nodeType === 3) return /^\s*$/.test(node.textContent || '');
    if (node.nodeType !== 1) return true;
    // Actual controls inside this pre are code-block chrome, never surrounding prose.
    if (node.tagName.toLowerCase() === 'button' && blocks.length === 1 && blocks[0].contains(node)) return true;
    return [...node.childNodes].every(onlyCodeAndWhitespace);
  };
  if (!onlyCodeAndWhitespace(answer)) return fallback(scanLimit ? 'outside_scan_limit' : 'outside_content');
  return { text: raw, blocks, code, flags: { ...flags, selectedExtraction: 'raw_code', extractionReason: 'accepted_literal_code' } };
}

function modelResponseText(answer, extraction = modelResponseExtraction(answer)) {
  return extraction.text;
}

// Diagnostic counts describe only this scoped answer; no response bytes leave this function.
function modelResponseStructure(answer, extraction = modelResponseExtraction(answer)) {
  const { blocks, code } = extraction;
  const allCodes = answer ? [...answer.querySelectorAll('code')] : [];
  let visited = 0, outsideTextLength = 0, outsideTruncated = false;
  const outsideNodes = [];
  const nodeShape = node => ({ tag: /^[a-zA-Z][a-zA-Z0-9-]{0,31}$/.test(node.tagName) ? node.tagName.toLowerCase() : 'other',
    classes: [...node.classList].filter(name => /^[a-zA-Z0-9_-]{1,48}$/.test(name)).slice(0, 6),
    preDescendants: Math.min(node.querySelectorAll('pre').length, 1_000),
    copyControls: Math.min(node.querySelectorAll('button[aria-label="Copy"], button[aria-label="Copy code"]').length, 1_000) });
  const countOutside = node => {
    if (++visited > 10_000) { outsideTruncated = true; return; }
    if (node === code) return;
    if (node.nodeType === 3) {
      const text = (node.textContent || '').trim();
      outsideTextLength = Math.min(220_001, outsideTextLength + text.length);
      if (text && outsideNodes.length < 4) {
        const ancestors = [];
        for (let parent = node.parentElement; parent && ancestors.length < 4; parent = parent.parentElement) {
          ancestors.push(nodeShape(parent)); if (parent === answer) break;
        }
        outsideNodes.push({ kind: text === 'json' ? 'json' : /^[\uE000-\uF8FF]+$/u.test(text) ? 'private_use' : 'other',
          textLength: Math.min(text.length, 220_001), ancestors });
      }
      return;
    }
    if (node.nodeType !== 1) return;
    if (blocks.length === 1 && node.tagName.toLowerCase() === 'button' && blocks[0].contains(node)) return;
    for (const child of node.childNodes) { countOutside(child); if (outsideTruncated) break; }
  };
  if (answer) countOutside(answer);
  const preParentTags = [];
  if (blocks.length === 1) for (let node = blocks[0].parentElement; node && preParentTags.length < 3; node = node.parentElement) {
    preParentTags.push(/^[a-zA-Z][a-zA-Z0-9-]{0,31}$/.test(node.tagName) ? node.tagName.toLowerCase() : 'other');
    if (node === answer) break;
  }
  const result = { preCount: Math.min(blocks.length, 1_000), codeCount: Math.min(allCodes.length, 1_000),
    codeTextLength: Math.min((code?.textContent || '').length, 220_001), outsideTextLength, outsideTruncated, preParentTags, outsideNodes,
    ...extraction.flags };
  while (JSON.stringify(result).length > 8_192 && result.outsideNodes.length) result.outsideNodes.pop();
  return result;
}

// Report only the first mismatch's offset and Unicode scalar values, never prompt text.
function modelEditorDifference(actual, expected) {
  let firstDifference = 0;
  while (firstDifference < Math.min(actual.length, expected.length)
    && actual.charCodeAt(firstDifference) === expected.charCodeAt(firstDifference)) firstDifference++;
  // A differing low surrogate still belongs to the scalar beginning one unit earlier.
  if (firstDifference > 0 && actual.charCodeAt(firstDifference - 1) >= 0xD800
    && actual.charCodeAt(firstDifference - 1) <= 0xDBFF
    && (actual.charCodeAt(firstDifference) >= 0xDC00 && actual.charCodeAt(firstDifference) <= 0xDFFF
      || expected.charCodeAt(firstDifference) >= 0xDC00 && expected.charCodeAt(firstDifference) <= 0xDFFF)) firstDifference--;
  const scalarAt = text => {
    if (firstDifference >= text.length) return null;
    const scalar = text.codePointAt(firstDifference);
    return scalar >= 0xD800 && scalar <= 0xDFFF ? undefined : scalar;
  };
  return { firstDifference: Math.min(firstDifference, 360_000), actualScalar: scalarAt(actual), expectedScalar: scalarAt(expected) };
}

// Fixed ChatGPT DOM adapter for the app-owned embedded browser.
// Runs in a private WebKit content world; input arrives as structured arguments.
function chatGPTMessageRoots(role) {
  const selector = `[data-message-author-role="${role}"], [data-markdown-text-style="${role}-message"], article[data-turn="${role}"]`
    + (role === 'user' ? ', [data-user-message-bubble]' : '');
  const nodes = [...document.querySelectorAll(selector)];
  return nodes.filter(node => !nodes.some(other => other !== node && other.contains(node)));
}
// The generic footer search stays within assistant-only ancestors. The named
// paired-turn layout below needs a separately verified current submission and
// a content-free assistant action row; its state alone never proves completion.
function chatGPTPairedTurnCopyScope(answer, answers, users, visible, enabled) {
  if (!answer || answers.at(-1) !== answer || users.length > 64 || answers.length > 64) return null;
  if (!websiteChatInvocationLease || globalThis.__computaChatActiveInvocation !== websiteChatInvocationLease
    || websiteChatInvocationLease.document !== document || window !== window.top
    || input.provider !== 'chatgpt' || location.origin !== 'https://chatgpt.com') return null;
  const state = globalThis.__computaChatSubmissionState, record = state?.lastVerified;
  if (!state || state.revoked || state.pending != null || state.document !== document
    || state.owner !== input.ownerToken || globalThis.__computaModelOwner !== state.owner
    || !record || record.phase !== 'verified' || !Number.isInteger(record.sequence)
    || record.sequence !== users.length || record.document !== document || record.owner !== state.owner
    || record.sequence !== input.submissionSequence || record.marker !== input.submissionMarker
    || document.URL !== input.expectedURL
    || !chatGPTSubmissionPins(record) || !chatGPTSubmissionBodyIntact(record, users)) return null;
  const turn = answer.closest('div[data-talvt-turn-state]');
  if (!turn || turn.getAttribute('data-talvt-turn-state') !== 'complete' || !visible(turn)) return null;
  const outer = turn.closest('div[data-content-search-turn-key]');
  const turnKey = outer?.getAttribute('data-content-search-turn-key');
  if (!outer || outer === turn || !visible(outer) || typeof turnKey !== 'string'
    || !turnKey.length || turnKey.length > 256 || /[\x00-\x20\x7f]/.test(turnKey)
    || outer.closest('div[data-talvt-turn-state]')
    || outer.parentElement?.closest('div[data-content-search-turn-key]')) return null;
  const namedTurns = [...outer.querySelectorAll('div[data-talvt-turn-state]')];
  if (namedTurns.length !== 1 || namedTurns[0] !== turn) return null;
  const physicalAssistants = chatGPTMessageRoots('assistant');
  if (physicalAssistants.length > 64) return null;
  const pairUsers = users.filter(node => turn.contains(node));
  const pairAssistants = physicalAssistants.filter(node => turn.contains(node));
  if (pairUsers.length !== 1 || pairAssistants.length !== 1) return null;
  const user = pairUsers[0], assistant = pairAssistants[0];
  if (user !== record.root || user !== users.at(-1) || assistant !== physicalAssistants.at(-1)
    || users.filter(node => outer.contains(node)).length !== 1
    || physicalAssistants.filter(node => outer.contains(node)).length !== 1
    || answers.filter(node => outer.contains(node)).length !== 1
    || !(assistant === answer || assistant.contains(answer)) || !visible(user) || !visible(assistant)
    || [...users, ...physicalAssistants].some(node => node === turn || node.contains(turn))) return null;
  const precedes = (left, right) => left !== right && !left.contains(right) && !right.contains(left)
    && typeof left.compareDocumentPosition === 'function' && (left.compareDocumentPosition(right) & 4) !== 0;
  if (!precedes(user, assistant)) return null;
  const content = 'pre, code, blockquote, .markdown, [data-turn], form, input, textarea, select, option, '
    + '[contenteditable], [role="textbox"], [role="menu"], [role="dialog"], [role="listbox"], [data-chatgpt-selection-message-id], '
    + '[data-message-author-role], [data-markdown-text-style], [data-user-message-bubble], article[data-turn], '
    + '[data-testid="tool-message"], [data-testid="tool-response"], [data-tool-call-id]';
  const outsideContent = node => node && node.closest('div[data-talvt-turn-state]') === turn
    && !node.closest(content) && ![...users, ...physicalAssistants].some(root => root.contains(node));
  const allCopies = [...turn.querySelectorAll('button[aria-label="Copy"]')];
  if (allCopies.length > 64) return null;
  const copies = allCopies.filter(outsideContent);
  if (copies.length !== 1 || !enabled(copies[0])) return null;
  const copy = copies[0], names = ['Rate response', 'Read aloud', 'Regenerate response'];
  const buttons = [...turn.querySelectorAll('button, [role="button"]')];
  if (buttons.length > 128) return null;
  const companions = [];
  for (const name of names) {
    const matches = buttons.filter(node => node.getAttribute('aria-label') === name && outsideContent(node));
    if (matches.length > 1) return null;
    if (matches.length === 1 && enabled(matches[0])) companions.push(matches[0]);
  }
  if (companions.length < 2) {
    // The alternate assistant toolbar groups Copy, Feedback, Read aloud and
    // More actions. Both menu buttons and the reader must belong to this row.
    if (companions.length !== 1 || companions[0].getAttribute('aria-label') !== 'Read aloud'
      || companions[0].parentElement !== copy.parentElement) return null;
    for (const name of ['Feedback', 'More actions']) {
      const matches = buttons.filter(node => node.getAttribute('aria-label') === name && outsideContent(node));
      if (matches.length !== 1) return null;
      const menu = matches[0];
      if (menu.tagName !== 'BUTTON' || menu.getAttribute('aria-haspopup') !== 'menu'
        || menu.parentElement !== copy.parentElement || !enabled(menu)) return null;
      companions.push(menu);
    }
  }
  const contentFree = row => {
    const pending = [...row.childNodes];
    let visited = 0;
    while (pending.length) {
      if (++visited > 256) return false;
      const node = pending.pop();
      if (node.nodeType === 3) { if ((node.textContent || '').trim()) return false; }
      else if (node.nodeType === 1) {
        if (['SCRIPT', 'STYLE', 'TEMPLATE', 'IFRAME'].includes(node.tagName)) return false;
        if (node.tagName !== 'BUTTON' && node.getAttribute('role') !== 'button') pending.push(...node.childNodes);
      }
    }
    return true;
  };
  // A footer is a content-free, bounded common ancestor, never the paired turn
  // or its outer conversation wrapper. Copy remains the completion signal.
  for (let row = copy.parentElement, depth = 0; row && row !== turn && depth < 6; row = row.parentElement, depth++) {
    if (!companions.every(node => row.contains(node))) continue;
    if (!outsideContent(row) || !visible(row) || !precedes(assistant, row)
      || row.querySelector(content) || row.querySelectorAll('*').length > 256
      || [...users, ...physicalAssistants].some(node => row.contains(node)) || !contentFree(row)) return null;
    return { copies: [copy], enabledCopies: [copy], depth, footer: row,
      association: { turn, outer, turnKey, user, assistant, record, row, companions } };
  }
  return null;
}

function chatGPTCopyAssociationMatches(left, right) {
  if (left == null || right == null) return left == null && right == null;
  return ['turn', 'outer', 'turnKey', 'user', 'assistant', 'record', 'row'].every(key => left[key] === right[key])
    && left.companions.length === right.companions.length
    && left.companions.every((node, index) => node === right.companions[index]);
}

function chatGPTAnswerCopyScope(answer, answers, users, visible, enabled) {
  let copies = [], enabledCopies = [], depth = -1, footer = null;
  for (let node = answer, currentDepth = 0; node && currentDepth < 10; node = node.parentElement, currentDepth++) {
    if (['MAIN', 'BODY', 'HTML'].includes(node.tagName)
      || users.some(user => node === user || node.contains(user))
      || answers.filter(other => node === other || node.contains(other)).length > 1) break;
    copies = [...node.querySelectorAll('.turn-action-controls button[aria-label="Copy"], button[data-testid="copy-turn-action-button"], button[aria-label="Copy"]')].filter(visible);
    enabledCopies = copies.filter(enabled); depth = currentDepth;
    if (enabledCopies.length) { footer = node; break; }
  }
  return (footer ? null : chatGPTPairedTurnCopyScope(answer, answers, users, visible, enabled))
    || { copies, enabledCopies, depth, footer };
}
// Counts from the selected body and its physical assistant root distinguish an
// empty selection wrapper from an empty turn. No response text or identifiers
// enter this diagnostic, and it never changes extraction or completion.
function chatGPTAnswerScopeDiagnostic(answer) {
  const root = answer && chatGPTMessageRoots('assistant').find(node => node === answer || node.contains(answer));
  return { kind: 'chatgpt_answer_scope_v1', rootPresent: !!root, bodyPresent: !!answer,
    rootTextLength: Math.min((root?.textContent || '').length, 220_001),
    bodyTextLength: Math.min((answer?.textContent || '').length, 220_001),
    rootChildren: Math.min(root?.childElementCount || 0, 1_000),
    bodyChildren: Math.min(answer?.childElementCount || 0, 1_000) };
}
function chatGPTUserBody(root) {
  return root.querySelector('[data-markdown-text-style="user-message"]')
    || root.querySelector('.whitespace-pre-wrap') || root.querySelector('[data-message-author-role="user"]') || root;
}
// Private per-round ownership. A composer or Send acknowledgment is never
// proof of a rendered request; only the exact owned body can bind its digest.
const chatGPTSubmissionDiagnosticStages = Object.freeze(['missing_state', 'begin_invocation', 'begin_input', 'begin_text',
  'begin_initial', 'begin_admission', 'begin_digest', 'claim_admission', 'observe_context', 'observe_ordinal',
  'observe_record', 'observe_count', 'observe_body', 'observe_expansion', 'observe_text', 'observe_parent', 'observe_digest']);
function chatGPTSubmissionDiagnostic(state, stage, selectedRecord = null) {
  // Finite, read-only failure facts. Never call the product proof getter here:
  // that getter can latch authority; diagnostics must not change its state.
  try {
    if (!chatGPTSubmissionDiagnosticStages.includes(stage)) return null;
    const actions = ['inspect', 'prepare', 'insert', 'sendReady', 'submit', 'verifyModel', 'verifyProductMode',
      'ensureChatMode', 'stop', 'discoverModels', 'selectModel', 'modelDiagnostic', 'enableTemporary', 'cleanup', 'unknown'];
    const sequence = value => Number.isInteger(value) && value >= 0 && value <= 16 ? value : null;
    const record = selectedRecord || state?.pending || state?.lastVerified;
    const roots = chatGPTMessageRoots('user'), root = record && Number.isInteger(record.sequence) ? roots[record.sequence - 1] : null;
    const body = root && chatGPTUserBody(root), product = globalThis.__computaChatProductMode;
    const raw = body ? body.innerText || body.textContent || '' : null;
    const canonical = typeof raw === 'string' && raw.length <= 180_200 ? chatGPTSubmissionCanonical(raw) : null;
    const contextMatches = websiteChatInvocationLease != null && globalThis.__computaChatActiveInvocation === websiteChatInvocationLease
      && !!state && !state.revoked && state.document === document && state.owner === input.ownerToken
      && globalThis.__computaChatSubmissionState === state && globalThis.__computaModelOwner === state.owner
      && window === window.top && input.provider === 'chatgpt' && location.origin === 'https://chatgpt.com'
      && document.URL === input.expectedURL && state.firstMarker === input.expectedFirstUserMarker
      && !!product && !product.invalidated && product.document === document && product.owner === state.owner
      && product.temporaryAcknowledged === true && chatGPTRenderedTemporary()
      && (input.expectedModelChoice == null || state.modelChoice == null || websiteModelChoiceEqual(state.modelChoice, input.expectedModelChoice));
    return { kind: 'chatgpt_submission_v1', action: actions.includes(input.action) ? input.action : 'unknown', stage,
      requestedSequence: sequence(input.submissionSequence), recordSequence: sequence(record?.sequence), userCount: Math.min(roots.length, 17),
      contextMatches: !!contextMatches, nativePinMatches: !!record && chatGPTSubmissionPins(record),
      pendingRecord: !!record && state?.pending === record, lastVerifiedRecord: !!record && state?.lastVerified === record,
      rootSame: !!record?.root && root === record.root, bodySame: !!record?.body && body === record.body,
      oldRootConnected: record?.root?.isConnected === true, oldBodyConnected: record?.body?.isConnected === true,
      currentRootConnected: root?.isConnected === true, currentBodyConnected: body?.isConnected === true,
      canonicalMatches: !!record && canonical !== null && canonical === record.canonical,
      oldRootPresent: record?.root != null, oldBodyPresent: record?.body != null,
      recordPhase: !record ? 'none' : ['prepared', 'send_claimed', 'verified'].includes(record.phase) ? record.phase : 'unknown',
      contextChecks: chatGPTSubmissionContextFailure?.state === state ? chatGPTSubmissionContextFailure.checks : null };
  } catch { return null; }
}
function chatGPTSubmissionFailure(state, stage = 'missing_state', record = null) {
  if (websiteChatInvocationLease == null || globalThis.__computaChatActiveInvocation !== websiteChatInvocationLease)
    return { error: 'document_changed', detail: 'model_read_context' };
  const context = chatGPTSubmissionContextFailure;
  if (['inspect', 'verifyModel', 'verifyProductMode'].includes(input.action)
    && ['observe_context', 'observe_digest'].includes(stage) && context?.state === state
    && context.checks.urlMatches === false && document.URL !== input.expectedURL
    && chatGPTSubmissionContextCheckKeys.slice(0, chatGPTSubmissionContextCheckKeys.indexOf('urlMatches'))
      .every(key => context.checks[key] === true)) {
    // A URL-bound read that crossed an SPA transition supplies no authority.
    // Native must certify the existing route edge and issue a fresh inspect;
    // do not let this discarded read revoke that inspect's unchanged claim.
    // Body/pin/owner failures at the current URL still permanently revoke.
    return { error: 'document_changed', detail: 'model_read_context' };
  }
  const submissionDiagnostic = chatGPTSubmissionDiagnostic(state, stage, record);
  if (state) state.revoked = true;
  return { error: 'conversation_changed', detail: 'submission_message', ...(submissionDiagnostic ? { submissionDiagnostic } : {}) };
}
// This invocation-local witness observes the authoritative conjunction once.
// Null means short-circuiting did not evaluate that check. Returning the actual
// operand preserves the old truthiness, ordering and product getter effects.
const chatGPTSubmissionContextCheckKeys = Object.freeze(['invocationClaimed', 'invocationCurrent', 'statePresent',
  'stateNotRevoked', 'stateDocumentMatches', 'stateOwnerMatches', 'stateCurrent', 'globalOwnerMatches', 'topFrame',
  'providerMatches', 'originMatches', 'urlMatches', 'firstMarkerMatches', 'productProofVerified', 'temporaryVerified',
  'modelChoiceMatches']);
let chatGPTSubmissionContextFailure = null;
function chatGPTSubmissionContext(state, initialDispatchAcknowledgment = false) {
  const checks = Object.fromEntries(chatGPTSubmissionContextCheckKeys.map(key => [key, null]));
  const check = (key, value) => { checks[key] = !!value; return value; };
  const result = check('invocationClaimed', websiteChatInvocationLease != null)
    && check('invocationCurrent', globalThis.__computaChatActiveInvocation === websiteChatInvocationLease)
    && check('statePresent', state) && check('stateNotRevoked', !state.revoked)
    && check('stateDocumentMatches', state.document === document) && check('stateOwnerMatches', state.owner === input.ownerToken)
    && check('stateCurrent', globalThis.__computaChatSubmissionState === state)
    && check('globalOwnerMatches', globalThis.__computaModelOwner === state.owner)
    && check('topFrame', window === window.top) && check('providerMatches', input.provider === 'chatgpt')
    && check('originMatches', location.origin === 'https://chatgpt.com')
    && check('urlMatches', document.URL === input.expectedURL || initialDispatchAcknowledgment && chatGPTInitialSubmissionRoute(state))
    && check('firstMarkerMatches', state.firstMarker === input.expectedFirstUserMarker)
    && check('productProofVerified', chatGPTProductModeProof()) && check('temporaryVerified', chatGPTTemporaryVerified())
    && check('modelChoiceMatches', input.expectedModelChoice == null || state.modelChoice == null
      || websiteModelChoiceEqual(state.modelChoice, input.expectedModelChoice));
  if (!result && chatGPTSubmissionContextFailure == null) chatGPTSubmissionContextFailure = { state, checks };
  return result;
}
function chatGPTInitialSubmissionRoute(state) {
  // This acknowledges only the already-claimed first click. Native still
  // validates the root-to-conversation edge, and the next URL-bound read must
  // prove the complete body before any response or conversation can be used.
  try {
    const oldURL = new URL(input.expectedURL), nextURL = new URL(document.URL), record = state.pending;
    return input.action === 'submit' && record?.sequence === 1 && record.phase === 'send_claimed'
      && input.submissionSequence === 1 && input.submissionMarker === record.marker
      && input.expectedFirstUserFingerprint == null && oldURL.origin === 'https://chatgpt.com'
      && oldURL.pathname === '/' && nextURL.origin === oldURL.origin && /^\/c\/[^/]+\/?$/.test(nextURL.pathname)
      && globalThis.__computaModelLastSubmissionCount === 0 && chatGPTMessageRoots('user').length <= 1;
  } catch { return false; }
}
async function chatGPTFirstReplacementObservation(request, capturedCount, snapshot, access) {
  const observed = await websiteModelReplacementObservation(request, capturedCount, snapshot, access);
  if (observed?.error !== 'first_user_observation_replaced') return observed;
  const state = globalThis.__computaChatSubmissionState, record = state?.lastVerified;
  // Only carry the shared helper's existing certified discard. No per-round
  // read invents a certificate or renews Native's one-fresh-inspect budget.
  if (chatGPTSubmissionContext(state) && record?.sequence === 1 && record.phase === 'verified'
    && state.pending == null && record.root === snapshot.root && record.body === snapshot.body
    && !record.root.isConnected && !record.body.isConnected && !record.replacement
    && record.fingerprint === request.expectedFirstUserFingerprint && chatGPTSubmissionPins(record)) {
    const roots = chatGPTMessageRoots('user'), root = roots[0], body = root && chatGPTUserBody(root);
    if (roots.length === capturedCount && root?.isConnected && body?.isConnected
      && chatGPTSubmissionBodyText(body, record.canonical) === record.canonical)
      record.replacement = { root, body, oldRoot: record.root, oldBody: record.body, document, owner: state.owner };
  }
  return observed;
}
function chatGPTSubmissionReplacement(state, record, root, body, roots) {
  if (input.action !== 'inspect' || record.sequence !== 1 || record.phase !== 'verified'
    || state.pending != null || state.lastVerified !== record || !chatGPTSubmissionContext(state)
    || !chatGPTSubmissionPins(record) || record.root.isConnected || record.body.isConnected
    || root === record.root || body === record.body || roots[0] !== root || !root.isConnected || !body.isConnected
    || chatGPTUserBody(root) !== body) return null;
  const receipt = record.replacement;
  if (receipt && input.expectedFirstUserFingerprint === record.fingerprint
    && receipt.root === root && receipt.body === body && receipt.oldRoot === record.root && receipt.oldBody === record.body
    && receipt.document === document && receipt.owner === state.owner) return receipt;
  // A private-only first read cannot freeze physical identity before Native
  // adopts its first fingerprint. Its later independent binding inspect still
  // proves the actual full body and current outbound digest from scratch.
  if (!receipt && record.nativeFirstPinned !== true && input.allowFirstUserBinding === true
    && input.expectedFirstUserFingerprint == null && roots.length === 1)
    return { root, body, oldRoot: record.root, oldBody: record.body, document, owner: state.owner, provisional: true };
  return null;
}
function chatGPTSubmissionCanonical(text) {
  return typeof text === 'string' && text.length <= 180_200
    ? text.replace(/\r\n?/g, '\n').normalize('NFC').trim() : null;
}
// ChatGPT renders the known request fence as PRE/CODE and removes just its
// two delimiter lines. Reconstruct that exact presentation, never Markdown in
// general or parsed JSON equivalence. The complete original outbound digest
// remains the authority. Pins last only for this invocation's awaited reads.
const chatGPTSubmissionPresentationPins = new WeakMap();
// A scoped Show more click may update the same body on a later render. The
// old, still-clipped render may be read again before that mutation arrives.
const chatGPTExpandingPresentation = new WeakMap();
function chatGPTSubmissionExpectedBody(body) {
  const roots = chatGPTMessageRoots('user'), state = globalThis.__computaChatSubmissionState;
  for (const record of [state?.pending, state?.lastVerified]) {
    const root = record && roots[record.sequence - 1];
    if (root && chatGPTUserBody(root) === body) return record.canonical;
  }
  // A successful current-round proof advances lastVerified during this same
  // invocation. Keep the previously captured parent's presentation stable.
  return chatGPTSubmissionPresentationPins.get(body)?.expected
    ?? (roots[0] && chatGPTUserBody(roots[0]) === body
      ? chatGPTSubmissionCanonical(globalThis.__computaModelFirstPrompt) : null);
}
function chatGPTSubmissionBodyText(body, expected = chatGPTSubmissionExpectedBody(body)) {
  try {
    const raw = () => (body?.innerText || body?.textContent || '').replace(/\r\n?/g, '\n').normalize('NFC').trim();
    const begin = 'COMPLETE_RESPONSES_REQUEST_JSON:\n', end = '\nEND_COMPLETE_RESPONSES_REQUEST_JSON.';
    if (typeof expected !== 'string' || expected.length > 180_200) return raw();
    const start = expected.indexOf(begin), finish = expected.indexOf(end);
    if (start < 0 || finish < start + begin.length || expected.indexOf(begin, start + begin.length) !== -1
      || expected.indexOf(end, finish + end.length) !== -1) return raw();
    const framed = expected.slice(start + begin.length, finish);
    if (!framed.startsWith('```\n') || !framed.endsWith('\n```') || framed.slice(4, -4).includes('`')) return raw();
    const previous = chatGPTSubmissionPresentationPins.get(body);
    // The site's optimistic literal echo needs no reconstruction. A projected
    // body cannot switch back to another presentation during an awaited proof.
    if (!previous && !body.querySelector('pre')) return raw();
    if (body.tagName !== 'DIV' || !body.classList.contains('whitespace-pre-wrap')) return null;
    const children = [...body.childNodes];
    if (children.length !== 2 && children.length !== 3) return null;
    const [prefix, pre, suffix] = children;
    if (prefix.nodeType !== 3 || prefix.parentElement !== body || pre.nodeType !== 1
      || pre.parentElement !== body || pre.tagName !== 'PRE'
      || pre.getAttribute('data-markdown-copy') !== 'code-block' || pre.getAttribute('data-horizontal-scroll') !== 'true'
      || suffix && (suffix.nodeType !== 3 || suffix.parentElement !== body)) return null;
    const contents = [...pre.childNodes], code = contents[0];
    if (contents.length !== 1 || code.nodeType !== 1 || code.parentElement !== pre || code.tagName !== 'CODE'
      || code.getAttribute('data-markdown-copy-content') !== 'true') return null;
    const codeNodes = [...code.childNodes], text = codeNodes[0];
    if (codeNodes.length !== 1 || text.nodeType !== 3 || text.parentElement !== code) return null;
    for (const node of [body, pre, code]) {
      const style = getComputedStyle(node);
      if (!node.isConnected || node.namespaceURI !== 'http://www.w3.org/1999/xhtml'
        || !node.getClientRects().length || node.closest('[hidden], [inert], [aria-hidden="true"]')
        || style.display === 'none' || ['hidden', 'collapse'].includes(style.visibility) || Number(style.opacity) === 0) return null;
    }
    const reconstructed = chatGPTSubmissionCanonical(prefix.textContent + '```\n' + text.textContent
      + (suffix ? '\n```' + suffix.textContent : ''));
    // The website can clip inside the code block or in the text following it.
    // Only a complete, exactly placed code block can have a rendered suffix.
    // A proper prefix can request expansion but cannot satisfy the outbound digest.
    if (prefix.textContent !== expected.slice(0, start + begin.length)
      || suffix && text.textContent !== framed.slice(4, -4)
      || !reconstructed || !expected.startsWith(reconstructed)
      || !suffix && reconstructed.length >= expected.length) return null;
    const nodes = [prefix, pre, code, text, suffix || null];
    if (previous && (previous.expected !== expected || previous.nodes.some((node, index) => node !== nodes[index])
      || previous.text !== reconstructed)) {
      if (chatGPTExpandingPresentation.get(body) !== expected || previous.expected !== expected
        || previous.text.length >= expected.length || reconstructed !== expected) return null;
    }
    if (reconstructed === expected) chatGPTExpandingPresentation.delete(body);
    chatGPTSubmissionPresentationPins.set(body, { expected, nodes, text: reconstructed });
    return reconstructed;
  } catch { return null; }
}
// WebKit appends one layout LF to a lone paragraph's innerText. Accept that
// representation only if the entire literal DOM separately matches the prompt.
function chatGPTExactSubmitDraft(editor, rendered, prompt) {
  if (typeof prompt !== 'string' || typeof rendered !== 'string') return false;
  if (rendered === prompt) return true;
  if (rendered !== prompt + '\n' || !editor?.isConnected
    || editor.getAttribute('contenteditable') !== 'true' || !editor.classList.contains('ProseMirror')
    || editor.childNodes.length !== 1) return false;
  const paragraph = editor.firstChild;
  if (paragraph?.tagName !== 'P' || paragraph.attributes.length || paragraph.childNodes.length > 4096) return false;
  let offset = 0;
  for (const node of paragraph.childNodes) {
    let text;
    if (node.nodeType === 3) text = node.data;
    else if (node.tagName === 'BR' && !node.attributes.length && !node.childNodes.length) text = '\n';
    else if (node.tagName === 'SPAN' && node.getAttributeNames().every(name => name.startsWith('data-'))
      && node.childNodes.length === 1 && node.firstChild.nodeType === 3) text = node.firstChild.data;
    else return false;
    if (!prompt.startsWith(text, offset)) return false;
    offset += text.length;
  }
  return offset === prompt.length;
}
function chatGPTSubmissionPins(record) {
  const pins = input.expectedSubmissionProofs;
  if (!Array.isArray(pins) || pins.length > 2) return false;
  let previous = null, matched = false;
  for (const pin of pins) {
    if (!pin || Object.keys(pin).sort().join(',') !== 'fingerprint,sequence'
      || !Number.isInteger(pin.sequence) || pin.sequence < 1 || pin.sequence > 10_000
      || typeof pin.fingerprint !== 'string' || !/^[a-f0-9]{64}$/.test(pin.fingerprint)
      || previous != null && pin.sequence !== previous + 1) return false;
    previous = pin.sequence;
    if (pin.sequence === record.sequence) matched = pin.fingerprint === record.fingerprint;
  }
  return matched;
}
function chatGPTSubmissionBodyIntact(record, roots = chatGPTMessageRoots('user'), replacement = null) {
  const root = replacement?.root || record.root, body = replacement?.body || record.body;
  return root?.isConnected && body?.isConnected
    && roots[record.sequence - 1] === root && chatGPTUserBody(root) === body
    && (!replacement || !record.root.isConnected && !record.body.isConnected
      && replacement.oldRoot === record.root && replacement.oldBody === record.body)
    && chatGPTSubmissionBodyText(body, record.canonical) === record.canonical;
}
async function chatGPTBeginSubmission(request) {
  if (websiteChatInvocationLease == null || globalThis.__computaChatActiveInvocation !== websiteChatInvocationLease)
    return chatGPTSubmissionFailure(null, 'begin_invocation');
  const sequence = request.submissionSequence, marker = request.submissionMarker;
  let state = globalThis.__computaChatSubmissionState;
  if (!Number.isInteger(sequence) || sequence < 1 || sequence > 16
    || typeof marker !== 'string' || !/^[a-f0-9-]{36}$/i.test(marker)) return chatGPTSubmissionFailure(state, 'begin_input');
  const roots = chatGPTMessageRoots('user'), canonical = chatGPTSubmissionCanonical(request.prompt);
  const suffix = `Computa session marker: ${marker}`;
  if (canonical == null || !canonical.endsWith(`\n\n${suffix}`)
    || canonical.split('\n').filter(line => line === suffix).length !== 1
    || roots.length !== sequence - 1) return chatGPTSubmissionFailure(state, 'begin_text');
  if (!state) {
    if (sequence !== 1 || roots.length || marker !== input.expectedFirstUserMarker) return chatGPTSubmissionFailure(state, 'begin_initial');
    state = { document, owner: input.ownerToken, firstMarker: input.expectedFirstUserMarker,
      modelChoice: websiteModelChoiceValid(input.expectedModelChoice) ? input.expectedModelChoice : null,
      revoked: false, pending: null, lastVerified: null, markers: new Set() };
    globalThis.__computaChatSubmissionState = state;
  }
  const parent = state.lastVerified;
  if (!chatGPTSubmissionContext(state) || state.pending || state.markers.has(marker)
    || (sequence === 1 ? parent != null : !parent || parent.sequence !== sequence - 1
      || !chatGPTSubmissionPins(parent) || !chatGPTSubmissionBodyIntact(parent, roots)))
    return chatGPTSubmissionFailure(state, 'begin_admission', parent);
  const captured = [...roots];
  const hashStarted = chatGPTPreparationNow();
  let digest;
  try { digest = await crypto.subtle.digest('SHA-256', new TextEncoder().encode(canonical)); }
  finally { chatGPTPreparationRecord('beginSubmissionHashMs', hashStarted); }
  const now = chatGPTMessageRoots('user');
  if (!chatGPTSubmissionContext(state) || state.pending || state.lastVerified !== parent
    || now.length !== captured.length || now.some((node, index) => node !== captured[index])
    || parent && !chatGPTSubmissionBodyIntact(parent, now)) return chatGPTSubmissionFailure(state, 'begin_digest', parent);
  state.markers.add(marker);
  state.pending = { document, owner: state.owner, sequence, marker, canonical,
    fingerprint: [...new Uint8Array(digest)].map(byte => byte.toString(16).padStart(2, '0')).join(''),
    phase: 'prepared', root: null, body: null, expansionAttempted: false };
  return null;
}
function chatGPTClaimSubmission(request, prompt, userCount) {
  const state = globalThis.__computaChatSubmissionState;
  if (!state) return request.submissionSequence == null && request.submissionMarker == null ? null : chatGPTSubmissionFailure(state, 'claim_admission');
  const record = state.pending;
  if (!chatGPTSubmissionContext(state) || !record || record.phase !== 'prepared'
    || record.sequence !== request.submissionSequence || record.marker !== request.submissionMarker
    || userCount !== record.sequence - 1 || chatGPTSubmissionCanonical(prompt) !== record.canonical
    || !chatGPTSubmissionPins(record)) return chatGPTSubmissionFailure(state, 'claim_admission', record);
  record.phase = 'send_claimed';
  return null;
}
async function chatGPTExpandSubmission(state, record, root, body, rendered) {
  if (!['inspect', 'verifyModel'].includes(input.action) || input.allowSubmissionExpansion !== true || record.sequence < 2
    || record.phase !== 'send_claimed' || record.expansionAttempted || !rendered
    || rendered.length >= record.canonical.length || !record.canonical.startsWith(rendered)
    || rendered.includes(`Computa session marker: ${record.marker}`)
    || !websiteModelChoiceValid(input.expectedModelChoice)) return false;
  const capturedRoots = chatGPTMessageRoots('user');
  const intact = () => chatGPTSubmissionContext(state) && state.pending === record
    && chatGPTSubmissionPins(record) && capturedRoots.length === record.sequence
    && chatGPTMessageRoots('user').length === capturedRoots.length
    && chatGPTMessageRoots('user').every((node, index) => node === capturedRoots[index])
    && root === capturedRoots[record.sequence - 1] && root.isConnected && body.isConnected
    && chatGPTUserBody(root) === body;
  if (!intact()) return false;
  record.expansionAttempted = true;
  const controls = () => chatGPTFirstUserExpandControls(root, capturedRoots, 3);
  const candidates = controls(), control = candidates.length === 1 ? candidates[0] : null;
  const available = () => control && control.isConnected && (control.tagName === 'BUTTON' || control.getAttribute('role') === 'button')
    && !control.disabled && control.getAttribute('aria-disabled') !== 'true' && getComputedStyle(control).pointerEvents !== 'none'
    && controls().length === 1 && controls()[0] === control;
  if (!available()) return false;
  const model = await websiteModelReadEvidence('chatgpt', input.expectedModelChoice, null,
    { scope: 'action_precheck', action: input.action });
  if (model.error || !intact() || !available()
    || chatGPTSubmissionBodyText(body, record.canonical) !== rendered) return false;
  if (!chatGPTControlExposed(control)) {
    const rect = control.getBoundingClientRect(), x = rect.left + rect.width / 2, y = rect.top + rect.height / 2;
    const offscreen = [x, y, rect.width, rect.height].every(Number.isFinite) && rect.width > 0 && rect.height > 0
      && (x < 0 || y < 0 || Number.isFinite(window.innerWidth) && x >= window.innerWidth
        || Number.isFinite(window.innerHeight) && y >= window.innerHeight);
    if (!offscreen || typeof control.scrollIntoView !== 'function') return false;
    control.scrollIntoView({ block: 'center', inline: 'nearest', behavior: 'instant' });
  }
  if (!intact() || !available() || !chatGPTControlExposed(control)) return false;
  chatGPTExpandingPresentation.set(body, record.canonical);
  control.click();
  await websiteModelWaitForChange(Date.now() + 1_800, () => !intact()
    || chatGPTSubmissionBodyText(body, record.canonical) !== rendered, 'submission_expansion');
  return intact() && chatGPTSubmissionBodyText(body, record.canonical) === record.canonical;
}
function chatGPTPendingProductSubmission(state, record, roots, root, body, rendered, observed) {
  // A product-only recheck has no model or expansion authority. A recognized
  // collapsed current body can remain pending until the normal model/inspect
  // path proves every actual byte. This result never binds a body or answer.
  try {
    const parent = state.lastVerified, product = observed.productModeEvidence;
    return input.action === 'verifyProductMode' && state.pending === record && record.phase === 'send_claimed'
      && record.sequence > 1 && record.root == null && record.body == null && record.expansionAttempted === false
      && input.submissionSequence === record.sequence && input.submissionMarker === record.marker
      && roots.length === record.sequence && roots[record.sequence - 1] === root
      && root.isConnected && body.isConnected && chatGPTUserBody(root) === body
      && chatGPTSubmissionContext(state) && chatGPTSubmissionPins(record)
      && parent?.sequence === record.sequence - 1 && chatGPTSubmissionPins(parent) && chatGPTSubmissionBodyIntact(parent, roots)
      && observed.temporary === true && product?.product === 'chatgpt' && product.mode === 'chat'
      && ['composer_mode_control', 'chat_composer_marker'].includes(product.source) && product.temporaryTransition === 'acknowledged'
      && typeof rendered === 'string' && rendered.length > 0 && rendered.length < record.canonical.length
      && record.canonical.startsWith(rendered) && !rendered.includes(`Computa session marker: ${record.marker}`)
      && chatGPTSubmissionBodyText(body, record.canonical) === rendered;
  } catch { return false; }
}
function chatGPTOptimisticSubmissionPending(state, record, roots, root, body, rendered) {
  // The first clipped DIV on the temporary root/local route can be remounted
  // twice while its full text is being hashed. Defer the display-only click
  // until the durable route or this one-shot grace period, on the native
  // observation deadline. A negative receipt cannot bind a body or answer.
  const directSpan = body?.tagName === 'SPAN' && body.parentElement === root;
  const transientClip = !directSpan && input.action === 'inspect' && record?.sequence === 1
    && body?.tagName === 'DIV' && root?.getAttribute('data-user-message-bubble') === 'true'
    && root.lastElementChild?.contains(body)
    && typeof rendered === 'string' && rendered.length > 0 && rendered.length < record.canonical.length
    && document.URL === input.expectedURL && new URL(document.URL).searchParams.get('temporary-chat') === 'true'
    && /^\/(?:c\/local-chatgpt(?:%3[Aa]|:)[A-Za-z0-9-]+\/?)?$/.test(new URL(document.URL).pathname)
    && chatGPTFirstUserExpandControls(root, roots, 3).length === 1;
  if (!directSpan && !transientClip) return null;
  const parent = state?.lastVerified, first = globalThis.__computaModelFirstProof;
  const markerLine = `Computa session marker: ${record?.marker}`;
  if (!['inspect', 'verifyModel', 'verifyProductMode'].includes(input.action)
    || !record || state.pending !== record || record.phase !== 'send_claimed'
    || record.root != null || record.body != null || record.expansionAttempted !== false
    || record.document !== document || record.owner !== state.owner || !chatGPTSubmissionContext(state)
    || input.submissionSequence !== record.sequence || input.submissionMarker !== record.marker
    || !chatGPTSubmissionPins(record) || roots.length !== record.sequence || roots[record.sequence - 1] !== root
    || !root?.isConnected || !body.isConnected || chatGPTUserBody(root) !== body
    || root.getAttribute('data-user-message-bubble') !== 'true' || !body.classList.contains('whitespace-pre-wrap')
    || !chatGPTTemporaryUserWitness(root, body)
    || typeof rendered !== 'string' || !rendered || (rendered !== record.canonical
      && (rendered.length >= record.canonical.length || !record.canonical.startsWith(rendered) || rendered.includes(markerLine)))
    || (record.sequence === 1
      ? parent != null || first != null || input.expectedFirstUserFingerprint != null || input.allowFirstUserBinding !== true
        || globalThis.__computaModelLastSubmissionCount !== 0
      : !parent || parent.sequence !== record.sequence - 1 || !chatGPTSubmissionPins(parent)
        || !chatGPTSubmissionBodyIntact(parent, roots) || !first || first.marker !== input.expectedFirstUserMarker
        || first.fingerprint !== input.expectedFirstUserFingerprint
        || globalThis.__computaModelLastSubmissionCount !== record.sequence - 1))
    return chatGPTSubmissionFailure(state, 'observe_optimistic', record);
  if (transientClip) {
    if (record.firstClipDeadline == null) {
      // A quiet page may never mutate again. Wake the existing observer once
      // when deferral ends. Only a fresh, guarded inspection can expand or bind.
      const grace = 1800;
      record.firstClipDeadline = Date.now() + grace;
      setTimeout(() => {
        if (window !== window.top || location.origin !== 'https://chatgpt.com'
          || state !== globalThis.__computaChatSubmissionState || state.revoked || state.document !== document
          || state.owner !== globalThis.__computaModelOwner || state.pending !== record
          || record.phase !== 'send_claimed' || record.expansionAttempted) return;
        try { window.webkit?.messageHandlers?.computaChatGPTSignal?.postMessage({ ownerToken: state.owner, kind: 'dom_changed' }); }
        catch { /* A closed page has no listener. */ }
      }, grace);
    }
    if (Date.now() >= record.firstClipDeadline) return null;
  }
  return { error: 'submission_observation_pending', detail: 'optimistic_user_body',
    submissionSequence: record.sequence, submissionFingerprint: record.fingerprint };
}
async function chatGPTSubmissionResult(request, observed) {
  if (observed.error) return observed;
  const capability = { submissionOwnershipCapability: 'per_submission_ownership_v1' };
  const state = globalThis.__computaChatSubmissionState;
  if (!state) return observed;
  if (!chatGPTSubmissionContext(state, request.action === 'submit' && observed.submitted === true)) return chatGPTSubmissionFailure(state, 'observe_context');
  // Dispatch acknowledgment only. Never inspect/hash a body on the click path.
  if (request.action === 'submit' && observed.submitted === true)
    return { ...observed, ...capability, submissionPending: true, text: '', answerComplete: false };
  const roots = chatGPTMessageRoots('user'), pending = state.pending;
  const active = pending?.phase === 'send_claimed' ? pending : state.lastVerified;
  if (active && !['insert', 'sendReady', 'submit'].includes(request.action)
    && (request.submissionSequence !== active.sequence || request.submissionMarker !== active.marker))
    return chatGPTSubmissionFailure(state, 'observe_ordinal', active);
  let record = pending?.phase === 'send_claimed' && roots.length === pending.sequence ? pending : state.lastVerified;
  if (!record) {
    if (roots.length === 0 && (!pending || pending.sequence === 1))
      return { ...observed, ...capability, ...(pending?.phase === 'send_claimed'
        ? { submissionPending: true, text: '', answerComplete: false } : {}) };
    return chatGPTSubmissionFailure(state, 'observe_record');
  }
  const waiting = pending?.phase === 'send_claimed' && record !== pending;
  if (roots.length !== (waiting ? pending.sequence - 1 : record.sequence)
    || !chatGPTSubmissionPins(record) || record.document !== document || record.owner !== state.owner)
    return chatGPTSubmissionFailure(state, 'observe_count', record);
  const root = roots[record.sequence - 1], body = root && chatGPTUserBody(root);
  const replacement = record.phase === 'verified' && (root !== record.root || body !== record.body)
    ? chatGPTSubmissionReplacement(state, record, root, body, roots) : null;
  if (!root?.isConnected || !body?.isConnected || record.phase === 'verified' && (root !== record.root || body !== record.body) && !replacement)
    return chatGPTSubmissionFailure(state, 'observe_body', record);
  let rendered = chatGPTSubmissionBodyText(body, record.canonical), expanded = false;
  if (record === pending) {
    const optimistic = chatGPTOptimisticSubmissionPending(state, record, roots, root, body, rendered);
    if (optimistic) return optimistic;
  }
  if (rendered !== record.canonical && record === pending && record.sequence > 1) {
    if (chatGPTPendingProductSubmission(state, record, roots, root, body, rendered, observed))
      return { ...observed, ...capability, submissionPending: true, text: '', answerComplete: false };
    if (!await chatGPTExpandSubmission(state, record, root, body, rendered)) return chatGPTSubmissionFailure(state, 'observe_expansion', record);
    expanded = true;
    rendered = chatGPTSubmissionBodyText(body, record.canonical);
  }
  const markerLine = `Computa session marker: ${record.marker}`;
  if (rendered !== record.canonical || !rendered.endsWith(`\n\n${markerLine}`)
    || rendered.split('\n').filter(line => line === markerLine).length !== 1) return chatGPTSubmissionFailure(state, 'observe_text', record);
  const capturedAssistants = chatGPTMessageRoots('assistant'), capturedParent = state.lastVerified;
  if (capturedParent && !chatGPTSubmissionBodyIntact(capturedParent, roots, capturedParent === record ? replacement : null)) return chatGPTSubmissionFailure(state, 'observe_parent', capturedParent);
  const digest = await crypto.subtle.digest('SHA-256', new TextEncoder().encode(rendered));
  const fingerprint = [...new Uint8Array(digest)].map(byte => byte.toString(16).padStart(2, '0')).join('');
  const currentRoots = chatGPTMessageRoots('user');
  const routeRecovery = globalThis.__computaModelBoundFirstExpansion;
  // This new route-only picker handoff retains its original deadline through
  // the final digest too, before the existing body receipt can be consumed.
  if (routeRecovery?.state === state && routeRecovery.record === record
    && chatGPTBoundRouteModelDeadlineFailed(routeRecovery)) return { error: 'model_unverified' };
  if (!chatGPTSubmissionContext(state) || (state.pending !== pending) || !chatGPTSubmissionPins(record)
    || state.lastVerified !== capturedParent || capturedParent && !chatGPTSubmissionBodyIntact(capturedParent, currentRoots, capturedParent === record ? replacement : null)
    || currentRoots.length !== roots.length || currentRoots.some((node, index) => node !== roots[index])
    || !root.isConnected || !body.isConnected || chatGPTUserBody(root) !== body
    || chatGPTSubmissionBodyText(body, record.canonical) !== rendered
    || fingerprint !== record.fingerprint || replacement && (replacement.provisional
      ? input.allowFirstUserBinding !== true || input.expectedFirstUserFingerprint != null || record.nativeFirstPinned === true
      : record.replacement !== replacement || input.expectedFirstUserFingerprint !== record.fingerprint)) return chatGPTSubmissionFailure(state, 'observe_digest', record);
  if (replacement) { record.root = root; record.body = body; record.replacement = null; }
  if (input.expectedFirstUserFingerprint === record.fingerprint) record.nativeFirstPinned = true;
  if (record === pending) { record.root = root; record.body = body; record.phase = 'verified'; state.lastVerified = record; state.pending = null; }
  if (expanded && chatGPTFinalResponseSnapshot) {
    // Only this invocation's authorized expansion can advance the current
    // body's strict prefix to its now digest-proven exact canonical bytes.
    // Preserve physical identity, every prior user, and the assistant snapshot.
    const captured = chatGPTFinalResponseSnapshot.users[record.sequence - 1];
    if (chatGPTFinalResponseSnapshot.users.length !== record.sequence || !captured
      || captured.root !== root || captured.body !== body || !captured.text
      || captured.text.length >= rendered.length || !rendered.startsWith(captured.text)
      || captured.text.includes(markerLine)) return chatGPTSubmissionFailure(state, 'observe_expansion_snapshot', record);
    chatGPTFinalResponseSnapshot.users = chatGPTFinalResponseSnapshot.users.map((user, index) =>
      index === record.sequence - 1 ? { ...user, text: rendered } : user);
  }
  const nowAssistants = chatGPTMessageRoots('assistant');
  const responseChanged = nowAssistants.length !== capturedAssistants.length
    || nowAssistants.some((node, index) => node !== capturedAssistants[index]);
  return { ...observed, ...capability, submissionProof: { sequence: record.sequence, fingerprint },
    ...(waiting || responseChanged || nowAssistants.length < record.sequence ? { submissionPending: waiting, text: '', answerComplete: false,
      responseCount: nowAssistants.length } : {}) };
}
function chatGPTRenderedTemporary() {
  const visible = node => node.isConnected && node.getClientRects().length > 0
    && getComputedStyle(node).visibility !== "hidden" && !node.closest('[inert], [aria-hidden="true"]');
  // Read layout only for exact off controls on the common path. The Save
  // fallback retains its original current-visibility and exact-label rules.
  if ([...document.querySelectorAll('button[aria-label="Turn off temporary chat"]')].some(visible)) return true;
  if (new URL(document.URL).searchParams.get('temporary-chat') !== 'true') return false;
  const buttons = [...document.querySelectorAll('button')].filter(visible);
  if (buttons.some(node => node.getAttribute('aria-label') === 'Save chat' || (node.innerText || '').trim() === 'Save chat')) return true;
  return chatGPTTemporaryOutlineVerified();
}
// Pure physical signature only. Callers must independently prove the submitted
// user root and the acknowledged transition; this decoration grants no ownership.
function chatGPTTemporaryOutlineForRoot(root, body) {
  const started = chatGPTSyncWorkStart();
  try { return chatGPTTemporaryOutlineForRootUnprofiled(root, body); }
  finally { chatGPTSyncWorkEnd(9, started); }
}
function chatGPTTemporaryPhysical(node, decoration = null) {
  if (!node?.isConnected || node.nodeType !== 1 || node.getClientRects().length === 0) return false;
  const rect = node.getBoundingClientRect();
  if (![rect.width, rect.height].every(value => Number.isFinite(value) && value > 0 && value <= 10_000_000)) return false;
  let current = node, depth = 0;
  for (; current && depth < 64; current = current.parentElement, depth++) {
    const style = getComputedStyle(current), opacity = Number(style.opacity);
    if (current.hasAttribute('inert') || current !== decoration && current.getAttribute('aria-hidden') === 'true'
      || style.display === 'none' || style.visibility === 'hidden' || style.visibility === 'collapse'
      || !Number.isFinite(opacity) || opacity <= 0) return false;
  }
  return current == null;
}
function chatGPTTemporaryOutlineForRootUnprofiled(root, body) {
  try {
    const svgNamespace = 'http://www.w3.org/2000/svg';
    const excluded = '[data-message-author-role="assistant"], [data-markdown-text-style="assistant-message"], '
      + '[data-turn="assistant"], [role="tooltip"], pre, code, button, a, form, input, textarea, '
      + '[role="button"], [role="link"], [role="menu"], [role="dialog"], [contenteditable="true"], [contenteditable=""]';
    const physical = chatGPTTemporaryPhysical;
    if (!root || !body || root === body || root.tagName !== 'DIV'
      || root.getAttribute('data-user-message-bubble') !== 'true' || !root.contains(body)
      || root.closest(excluded) || body.closest(excluded) || !physical(root) || !physical(body)) return false;
    const selected = root.querySelector('[data-markdown-text-style="user-message"]')
      || root.querySelector('.whitespace-pre-wrap') || root.querySelector('[data-message-author-role="user"]') || root;
    const content = root.lastElementChild;
    const bodyShape = content?.tagName === 'DIV' && content.contains(body)
      || content === body && body.tagName === 'SPAN' && body.classList.contains('whitespace-pre-wrap');
    if (selected !== body || root.children.length !== 2 || !bodyShape) return false;
    const allSVGs = [...root.querySelectorAll('svg[class]')];
    if (allSVGs.length > 128) return false;
    const outlines = allSVGs.filter(node => [...node.classList].some(value => value.startsWith('temporaryOutline-')));
    if (outlines.length !== 1) return false;
    const svg = outlines[0], attrs = node => [...node.attributes].map(attribute => attribute.name).sort().join(',');
    if (svg !== root.firstElementChild || svg.parentElement !== root || body.contains(svg)
      || svg.namespaceURI !== svgNamespace || svg.localName !== 'svg'
      || attrs(svg) !== 'aria-hidden,class,focusable' || svg.getAttribute('aria-hidden') !== 'true'
      || svg.getAttribute('focusable') !== 'false' || svg.closest(excluded) || !physical(svg, svg)) return false;
    const classes = [...svg.classList].sort();
    const fixed = ['absolute', 'h-full', 'inset-0', 'pointer-events-none', 'w-full'];
    if (classes.length !== 6 || !fixed.every(value => classes.includes(value))
      || classes.filter(value => /^temporaryOutline-[A-Za-z0-9_-]{1,64}$/.test(value)).length !== 1
      || svg.children.length !== 1 || [...svg.childNodes].some(node => node.nodeType !== 1
        && (node.nodeType !== 3 || node.textContent.trim() !== ''))) return false;
    const rect = svg.firstElementChild;
    const values = { x: '0.5', y: '0.5', width: 'calc(100% - 1px)', height: 'calc(100% - 1px)',
      fill: 'none', stroke: 'currentColor', 'stroke-opacity': '0.4', 'stroke-width': '1',
      'stroke-dasharray': '8 8', 'vector-effect': 'non-scaling-stroke' };
    if (rect.namespaceURI !== svgNamespace || rect.localName !== 'rect'
      || attrs(rect) !== Object.keys(values).sort().join(',') || rect.children.length !== 0
      || rect.textContent.trim() !== '' || !Object.entries(values).every(([name, value]) => rect.getAttribute(name) === value)
      || !physical(rect, svg)) return false;
    const style = getComputedStyle(rect);
    return style.stroke !== 'none' && Number(style.strokeOpacity) > 0 && Number.parseFloat(style.strokeWidth) > 0;
  } catch { return false; }
}
// The mounted thread uses a shorter accessible name. This selector is
// unavailable on a fresh page, before the toggle or before the first Send.
const chatGPTThreadLabel = 'Temporary chat';
const chatGPTThreadEditor = 'form[data-chatgpt-composer=""][data-thread-find-composer="true"][data-composer-placement="thread"] '
  + `[contenteditable="true"][role="textbox"][aria-label="${chatGPTThreadLabel}"]`;
function chatGPTThreadRequested() {
  const state = globalThis.__computaChatSubmissionState;
  return websiteChatTemporaryEditorRequested() && globalThis.__computaChatProductMode.temporaryAcknowledged === true
    && globalThis.__computaModelFirstSubmitted === true && !!state && !state.revoked && state.document === document
    && state.owner === globalThis.__computaModelOwner && state.firstMarker === globalThis.__computaModelFirstMarker;
}
const chatGPTInitialEditorSelectors = websiteChatEditorSelectors;
websiteChatEditorSelectors = function() {
  const selectors = chatGPTInitialEditorSelectors();
  if (chatGPTThreadRequested()) selectors.push(chatGPTThreadEditor);
  return selectors;
};
// The temporary composer can survive a change to the user bubble decoration.
// Only the exact Chat thread form, paired with a physical user bubble and
// the already verified submission below, can corroborate a previous toggle.
// Never use this to enter Temporary chat or to authorize input on a fresh page.
function chatGPTTemporaryThreadEditor(root, body, waiting = false) {
  if (root?.tagName !== 'DIV' || root.getAttribute('data-user-message-bubble') !== 'true'
    || root === body || !root.contains(body) || !body.classList.contains('whitespace-pre-wrap')
    || body.closest('[data-message-author-role="assistant"], [data-turn="assistant"], [data-markdown-text-style="assistant-message"], '
      + '[role="tooltip"], [role="button"], [role="dialog"], [role="menu"], button, a, form, pre, code, [contenteditable="true"]')
    || (!waiting && (!chatGPTTemporaryPhysical(root) || !chatGPTTemporaryPhysical(body)))) return false;
  const mode = chatGPTProductModeState(), editor = mode.markedEditor;
  if (!mode.markerRecognized || mode.contradictory || mode.markerCandidateOverflow
    || (!waiting && mode.markedForm.getAttribute('data-composer-placement') !== 'thread')
    || !(editor.getAttribute('aria-label') === websiteChatTemporaryEditorLabel
      || chatGPTThreadRequested() && editor.matches(chatGPTThreadEditor))
    || editor.closest('[role="menu"], [role="dialog"], nav, aside, button, a, pre, code')
    || !chatGPTTemporaryPhysical(editor)) return false;
  // During generation the site can fade out the model button. A rendered
  // Save control corroborates this thread independently. The model guard
  // still checks the actual selected family and power before release.
  if (!waiting && !chatGPTTemporaryPhysical(mode.markedTrigger)
    && ![...document.querySelectorAll('button[aria-label="Save chat"]')].some(node =>
      mode.outside(node) && chatGPTTemporaryPhysical(node))) return false;
  const editors = [...document.querySelectorAll(websiteChatEditorSelectors().join(', '))].filter(mode.physical);
  return editors.length === 1 && editors[0] === editor
    && ![...document.querySelectorAll('button[aria-label="Turn on temporary chat"], button[aria-label="Temporary chat"]')].some(mode.physical);
}
function chatGPTTemporaryUserWitness(root, body) {
  return chatGPTTemporaryOutlineForRoot(root, body) || chatGPTTemporaryThreadEditor(root, body);
}
// This fallback observes an existing acknowledged Temporary session only. It
// never latches product provenance, binds a body, or calls proof/context getters.
function chatGPTTemporaryOutlineVerified(purpose = 'verify') {
  try {
    const product = globalThis.__computaChatProductMode, state = globalThis.__computaChatSubmissionState;
    const url = new URL(document.URL), marker = input.expectedFirstUserMarker;
    if (websiteChatInvocationLease == null || globalThis.__computaChatActiveInvocation !== websiteChatInvocationLease
      || websiteChatInvocationLease.document !== document || websiteChatInvocationLease.owner !== input.ownerToken
      || window !== window.top || input.provider !== 'chatgpt' || url.origin !== 'https://chatgpt.com'
      || url.username || url.password || url.searchParams.getAll('temporary-chat').length !== 1
      || url.searchParams.get('temporary-chat') !== 'true'
      || !/^\/(?:c\/(?:[A-Za-z0-9-]+|local-chatgpt(?:%3[Aa]|:)[A-Za-z0-9-]+)\/?)?$/.test(url.pathname)
      || !state || state.revoked || state.document !== document || state.owner !== input.ownerToken
      || globalThis.__computaModelOwner !== state.owner
      || document.URL !== input.expectedURL && !chatGPTInitialSubmissionRoute(state)
      || !product || product.invalidated || product.document !== document || product.owner !== state.owner
      || product.temporaryRequested !== true || product.temporaryAcknowledged !== true
      || !websiteModelChoiceValid(state.modelChoice)
      || input.expectedModelChoice != null && !websiteModelChoiceEqual(state.modelChoice, input.expectedModelChoice)
      || typeof marker !== 'string' || !/^[a-f0-9-]{36}$/i.test(marker) || state.firstMarker !== marker
      || globalThis.__computaModelFirstMarker !== marker || globalThis.__computaModelFirstSubmitted !== true) return false;
    const prompt = globalThis.__computaModelFirstPrompt, markerLine = `Computa session marker: ${marker}`;
    if (typeof prompt !== 'string' || prompt.length > 180_000 || !prompt.endsWith(`\n\n${markerLine}`)
      || prompt.split('\n').filter(line => line === markerLine).length !== 1) return false;
    const canonical = chatGPTSubmissionCanonical(prompt), roots = chatGPTMessageRoots('user');
    const root = roots[0], body = root && chatGPTUserBody(root);
    if (canonical == null || !root?.isConnected || !body?.isConnected || roots.length < 1 || roots.length > 16) return false;
    const rendered = chatGPTSubmissionBodyText(body, canonical), first = globalThis.__computaModelFirstProof;
    if (!rendered) return false;
    if (input.expectedFirstUserFingerprint == null) {
      // The first claimed Send may still be clipped. Its exact prepared bytes
      // and native round pin precede expansion; they grant no rendered binding.
      const record = state.pending?.phase === 'send_claimed' ? state.pending : state.lastVerified;
      if (roots.length !== 1 || globalThis.__computaModelLastSubmissionCount !== 0
        || !record || record.sequence !== 1 || record.document !== document || record.owner !== state.owner
        || record.marker !== marker || record.canonical !== canonical || !chatGPTSubmissionPins(record)
        || !['send_claimed', 'verified'].includes(record.phase)
        || record.phase === 'verified' && (input.action !== 'inspect' || input.allowFirstUserBinding !== true
          || !chatGPTSubmissionBodyIntact(record, roots))
        || first != null && (first.marker !== marker || first.fingerprint !== record.fingerprint || rendered !== canonical)
        || rendered !== canonical && (!canonical.startsWith(rendered) || rendered.length >= canonical.length
          || rendered.includes(markerLine))) return false;
    } else {
      // Retained rounds retain the full first native/private pin and the latest
      // digest-proven body. A pending append cannot replace either witness.
      const record = state.lastVerified;
      if (typeof input.expectedFirstUserFingerprint !== 'string' || !/^[a-f0-9]{64}$/.test(input.expectedFirstUserFingerprint)
        || !first || first.marker !== marker || first.fingerprint !== input.expectedFirstUserFingerprint
        || rendered !== canonical || !record || record.phase !== 'verified' || record.document !== document
        || record.owner !== state.owner || !chatGPTSubmissionPins(record) || !chatGPTSubmissionBodyIntact(record, roots)) return false;
    }
    if (purpose === 'waiting') return input.action === 'submit' && state.pending?.phase === 'send_claimed'
      && state.pending.sequence === 1 && input.submissionMarker === state.pending.marker
      && !body.closest('[hidden], [inert], [aria-hidden="true"]') && chatGPTTemporaryThreadEditor(root, body, true);
    return chatGPTTemporaryUserWitness(root, body);
  } catch { return false; }
}
// Product mode is independent of the family picker: normal Chat and Work can
// offer the same models. Only a fresh, empty normal root may establish Chat
// provenance, followed by this owner's actual temporary-chat transition.
function chatGPTProductModeState() {
  const started = chatGPTSyncWorkStart();
  try { return chatGPTProductModeStateUnprofiled(); }
  finally { chatGPTSyncWorkEnd(6, started); }
}
function chatGPTProductModeStateUnprofiled() {
  const boundary = '[data-message-author-role], [data-markdown-text-style], [data-turn], [data-user-message-bubble], [role="tooltip"]';
  const physical = node => !!node && node.isConnected && node.getClientRects().length > 0
    && getComputedStyle(node).visibility !== 'hidden';
  const visible = node => physical(node) && !node.closest('[inert], [aria-hidden="true"]');
  const enabled = node => visible(node) && !node.disabled && node.getAttribute('aria-disabled') !== 'true';
  const label = node => websiteModelNormalize(node.getAttribute('aria-label') || node.innerText || node.textContent);
  const labelledGroup = node => {
    if (node.getAttribute('aria-label') != null) return websiteModelNormalize(node.getAttribute('aria-label')) === 'Composer mode';
    const id = node.getAttribute('aria-labelledby');
    if (typeof id !== 'string' || !id || id.length > 256 || /\s/.test(id)) return false;
    const labels = [...document.querySelectorAll('[id]')].slice(0, 512).filter(item => item.getAttribute('id') === id);
    return labels.length === 1 && physical(labels[0]) && websiteModelNormalize(labels[0].textContent) === 'Composer mode';
  };
  const groups = [...document.querySelectorAll('[aria-label], [aria-labelledby]')].slice(0, 1_024)
    .filter(node => !node.closest(boundary) && labelledGroup(node) && physical(node));
  const group = groups.length === 1 ? groups[0] : null;
  const controls = group ? [...group.querySelectorAll('button, [role="button"], [role="radio"], [role="switch"], [role="checkbox"]')].slice(0, 32)
    .filter(node => physical(node) && !node.closest(boundary) && ['Chat', 'Work'].includes(label(node))) : [];
  const chat = controls.filter(node => label(node) === 'Chat'), work = controls.filter(node => label(node) === 'Work');
  const state = node => {
    const role = node.getAttribute('role');
    const pressed = node.getAttribute('aria-pressed'), checked = node.getAttribute('aria-checked');
    // Mixed states or competing state attributes never imply a product choice.
    if (pressed != null && checked != null) return null;
    const value = pressed != null && (node.tagName.toLowerCase() === 'button' && (!role || role === 'button') || role === 'button')
      ? pressed : checked != null && ['radio', 'switch', 'checkbox'].includes(role) ? checked : null;
    return value === 'true' ? true : value === 'false' ? false : null;
  };
  const pair = chat.length === 1 && work.length === 1;
  const chatSelected = pair ? state(chat[0]) : null, workSelected = pair ? state(work[0]) : null;
  const recognized = pair && chatSelected != null && workSelected != null && chatSelected !== workSelected;
  // The unified picker deliberately removes the Chat/Work group. Its actual
  // composer FORM emits this marker only for Chat (never a Work conversation
  // or Work home composer). Suggestion-card mode attributes are not evidence.
  const forms = [...document.querySelectorAll('form[data-chatgpt-composer], form[data-thread-find-composer]')];
  const activeForms = forms.length <= 64 ? forms.filter(node => physical(node) && !node.closest(boundary)) : [];
  const markedForm = activeForms.length === 1 ? activeForms[0] : null;
  const formIssue = node => {
    if (!node || node.tagName?.toLowerCase() !== 'form') return 'form';
    if (node.getAttribute('data-chatgpt-composer') !== '') return 'chat_marker';
    if (node.getAttribute('data-thread-find-composer') !== 'true') return 'thread_marker';
    if (!['home', 'thread'].includes(node.getAttribute('data-composer-placement'))) return 'placement';
    return null;
  };
  const markerShape = node => formIssue(node) === null;
  const chatEditor = '[contenteditable="true"][role="textbox"][aria-label="Ask ChatGPT"]';
  const editorSelectors = [chatEditor];
  if (websiteChatTemporaryEditorRequested())
    editorSelectors.push(`[contenteditable="true"][role="textbox"][aria-label="${websiteChatTemporaryEditorLabel}"]`);
  if (chatGPTThreadRequested()) editorSelectors.push(chatGPTThreadEditor);
  const editorCandidates = markedForm ? [...document.querySelectorAll(editorSelectors.join(', '))] : [];
  const triggerCandidates = markedForm ? [...document.querySelectorAll('button[aria-label="Select ChatGPT model"]')] : [];
  const editors = editorCandidates.length <= 64 ? editorCandidates.filter(node => physical(node) && !node.closest(boundary)) : [];
  const triggers = triggerCandidates.length <= 64 ? triggerCandidates.filter(node => physical(node) && !node.closest(boundary)) : [];
  const markedEditor = editors.length === 1 && editors[0].closest('form') === markedForm ? editors[0] : null;
  const paidTrigger = triggers.length === 1 && triggers[0].closest('form') === markedForm ? triggers[0] : null;
  // The basic composer carries the same explicit Chat form/editor markers, but
  // offers Thinking in its tools. A signed-out or partially hydrated page with
  // a missing picker alone must never qualify as this account layout.
  let composerTools = null;
  if (markedEditor && triggerCandidates.length === 0 && groups.length === 0) {
    const tools = [...markedForm.querySelectorAll('button[aria-label="Add files and more"]')].filter(node => visible(node) && !node.closest(boundary));
    const temporary = [...document.querySelectorAll('button[aria-label="Temporary chat"], button[aria-label="Turn on temporary chat"], button[aria-label="Turn off temporary chat"]')]
      .filter(node => visible(node) && !node.closest(boundary));
    if (tools.length === 1 && (temporary.length === 1 || globalThis.__computaChatProductMode?.composerTools === true && globalThis.__computaChatProductMode.temporaryAcknowledged === true)) composerTools = tools[0];
  }
  const markedTrigger = paidTrigger || composerTools;
  const firstFormIssue = formIssue(markedForm);
  const markerRecognized = firstFormIssue === null && visible(markedForm) && visible(markedEditor) && visible(markedTrigger);
  const markerInputs = () => {
    if (groups.length || !markedForm || markerRecognized) return {};
    const control = (raw, physical, owned) => {
      if (!raw.length) return 'no_exact_match';
      if (raw.length > 64) return 'overflow';
      if (!physical.length) return 'no_physical_match';
      if (physical.length > 1) return 'multiple';
      return owned ? 'owned' : 'outside_form';
    };
    return { markerInputs: { form: firstFormIssue || 'matches',
      editor: control(editorCandidates, editors, markedEditor), picker: control(triggerCandidates, triggers, markedTrigger) } };
  };
  const markerReady = markerRecognized && enabled(markedEditor) && enabled(markedTrigger);
  return { group, groups, chat: chat[0] || null, work: work[0] || null, recognized, chatSelected, workSelected,
    ready: recognized && enabled(chat[0]) && enabled(work[0]),
    contradictory: groups.length > 1 || !!group && (!recognized || workSelected === true), physical, visible, enabled,
    outside: node => !!node && node.nodeType === 1 && !node.closest(boundary),
    namedGroup: node => !!node && node.nodeType === 1 && !node.closest(boundary) && labelledGroup(node),
    labelledGroup, markedForm, markedEditor, markedTrigger, composerTools, markerRecognized, markerReady, markerShape, markerInputs,
    markerActiveForms: Math.min(activeForms.length, 16),
    markerCandidateOverflow: forms.length > 64 || editorCandidates.length > 64 || triggerCandidates.length > 64,
    modeControl: (node, trackedGroup = false) => !!node && node.nodeType === 1 && (trackedGroup || !node.closest(boundary)) && label(node) === 'Work'
      && (node.tagName.toLowerCase() === 'button' || ['button', 'radio', 'switch', 'checkbox'].includes(node.getAttribute('role'))) };
}
function chatGPTProductModeDiagnostic(state) {
  const control = node => !node ? null : {
    tag: node.tagName.toLowerCase() === 'button' ? 'button' : 'other',
    role: ['button', 'radio', 'switch', 'checkbox'].includes(node.getAttribute('role')) ? node.getAttribute('role') : null,
    pressed: ['true', 'false', 'mixed'].includes(node.getAttribute('aria-pressed')) ? node.getAttribute('aria-pressed') : null,
    checked: ['true', 'false', 'mixed'].includes(node.getAttribute('aria-checked')) ? node.getAttribute('aria-checked') : null,
    visible: state.visible(node), enabled: state.enabled(node) };
  return { kind: 'chatgpt_product_mode_structure', groupCount: Math.min(state.groups.length, 16),
    groupVisible: state.visible(state.group), recognized: state.recognized, contradictory: state.contradictory,
    chat: control(state.chat), work: control(state.work),
    ...state.markerInputs(),
    markerDiagnostic: { version: 1, activeForms: state.markerActiveForms, candidateOverflow: state.markerCandidateOverflow,
      recognized: state.markerRecognized, enabled: state.markerReady,
      proofSource: ['composer_mode_control', 'chat_composer_marker'].includes(globalThis.__computaChatProductMode?.source)
        ? globalThis.__computaChatProductMode.source : null },
    proofPresent: !!globalThis.__computaChatProductMode, proofInvalidated: globalThis.__computaChatProductMode?.invalidated === true,
    chatClickClaimed: globalThis.__computaChatModeClickClaimed === true,
    ...chatGPTProductProofFailureDiagnostic() };
}
function chatGPTProductProofFailureDiagnostic() {
  const proof = globalThis.__computaChatProductMode;
  const reasons = ['work_selected', 'mutation_overflow', 'mutation_scan_overflow', 'mutation_uninspectable', 'product_history_ambiguous', 'group_overflow', 'work_overflow', 'contradictory_controls',
    'owner', 'document', 'frame', 'origin', 'route', 'not_ready', 'temporary_unclaimed'];
  if (!proof?.invalidated || !reasons.includes(proof.invalidationReason)) return {};
  const diagnostic = { productProofFailure: proof.invalidationReason };
  for (const key of ['productMutationRelevantCount', 'productMutationIgnoredCount'])
    if (Number.isInteger(proof[key]) && proof[key] >= 0) diagnostic[key] = Math.min(proof[key], 1_000);
  const histogram = chatGPTProductMutationHistogramDiagnostic(proof.productMutationHistogram);
  if (histogram) diagnostic.productMutationHistogram = histogram;
  if (proof.invalidationReason === 'mutation_uninspectable'
    && ['record_shape', 'node_shape', 'children_shape', 'ancestry_cycle', 'label_bounds', 'read_exception'].includes(proof.productMutationFailureRule)
    && ['element', 'text', 'comment', 'document', 'fragment', 'other', 'missing'].includes(proof.productMutationFailureNodeKind)) {
    diagnostic.productMutationFailureRule = proof.productMutationFailureRule;
    diagnostic.productMutationFailureNodeKind = proof.productMutationFailureNodeKind;
  }
  return diagnostic;
}
function chatGPTProductMutationHistogramDiagnostic(value) {
  try {
    const keysMatch = (object, keys) => object && typeof object === 'object' && !Array.isArray(object)
      && Object.keys(object).length === keys.length && keys.every(key => Object.hasOwn(object, key));
    if (!keysMatch(value, ['version', 'phase', 'capped', 'types', 'scopes', 'composerAttributes']) || value.version !== 1
      || !['none', 'prepared', 'send_claimed', 'verified', 'unknown'].includes(value.phase) || typeof value.capped !== 'boolean') return null;
    const result = { version: 1, phase: value.phase, capped: value.capped };
    for (const [name, keys] of [['types', ['attributes', 'childList', 'characterData', 'other']],
      ['scopes', ['trackedProduct', 'message', 'composer', 'other']], ['composerAttributes', ['class', 'style', 'other']]]) {
      const bucket = value[name];
      if (!keysMatch(bucket, keys) || !keys.every(key => Number.isInteger(bucket[key]) && bucket[key] >= 0 && bucket[key] <= 1_000)) return null;
      result[name] = Object.fromEntries(keys.map(key => [key, bucket[key]]));
    }
    return result;
  } catch { return null; }
}
function chatGPTInvalidateProductProof(proof, reason, counts = null) {
  if (!proof.invalidated) {
    proof.invalidationReason = reason;
    if (counts) {
      proof.productMutationRelevantCount = Math.min(counts.relevant, 1_000);
      proof.productMutationIgnoredCount = Math.min(counts.ignored, 1_000);
      if (counts.histogram) proof.productMutationHistogram = counts.histogram;
      if (reason === 'mutation_uninspectable' && counts.failure) {
        proof.productMutationFailureRule = counts.failure.rule;
        proof.productMutationFailureNodeKind = counts.failure.nodeKind;
      }
    }
  }
  proof.invalidated = true;
  return null;
}
function chatGPTControlExposed(node) {
  if (!node || typeof node.getBoundingClientRect !== 'function' || typeof document.elementFromPoint !== 'function') return false;
  const rect = node.getBoundingClientRect();
  if (![rect.left, rect.top, rect.width, rect.height].every(Number.isFinite) || rect.width <= 0 || rect.height <= 0) return false;
  const x = rect.left + rect.width / 2, y = rect.top + rect.height / 2;
  if (x < 0 || y < 0 || Number.isFinite(window.innerWidth) && x >= window.innerWidth
    || Number.isFinite(window.innerHeight) && y >= window.innerHeight || getComputedStyle(node).pointerEvents === 'none') return false;
  const hit = document.elementFromPoint(x, y);
  return hit === node || !!hit && node.contains(hit);
}
function chatGPTObserveProductMutations(proof, state, records) {
  if (proof.invalidated) return;
  const groups = proof.groups, works = proof.works;
  const limits = { relevant: 4_096, records: 8_192, visits: 16_384, children: 4_096, depth: 128 };
  let analysisFailure = null, analysisFailureDiagnostic = null, visits = 0;
  const nodeKind = node => {
    try {
      if (node == null) return 'missing';
      switch (node.nodeType) {
        case 1: return 'element'; case 3: return 'text'; case 8: return 'comment';
        case 9: return 'document'; case 11: return 'fragment'; default: return 'other';
      }
    } catch { return 'other'; }
  };
  const unavailable = (reason, rule = null, node = null) => {
    if (!analysisFailure) {
      analysisFailure = reason;
      // Finite first-cause metadata only: never retain the node or its content.
      if (reason === 'mutation_uninspectable') analysisFailureDiagnostic = { rule, nodeKind: nodeKind(node) };
    }
    return [];
  };
  const charge = () => ++visits <= limits.visits || (unavailable('mutation_scan_overflow'), false);
  const subtrees = new Map(), groupNames = new Map();
  const ancestry = new Map(), containments = new Map();
  const contains = (ancestor, node) => {
    if (!ancestor || !node) return false;
    const cached = containments.get(ancestor);
    if (cached?.has(node)) return cached.get(node);
    if (!charge()) return false;
    if (!ancestry.has(node)) {
      const chain = new Set(); let current = node;
      for (; current && chain.size <= limits.depth; current = current.parentElement) {
        if (!charge() || chain.has(current)) { unavailable('mutation_uninspectable', 'ancestry_cycle', current); return false; }
        chain.add(current);
      }
      if (current) { unavailable('mutation_scan_overflow'); return false; }
      ancestry.set(node, chain);
    }
    const result = ancestry.get(node).has(ancestor), values = cached || new Map();
    values.set(node, result); containments.set(ancestor, values); return result;
  };
  // A synchronous mutation batch has a fixed DOM. Index the actual children
  // once so a record target and its added subtree can share the same scan.
  // Removed subtrees outside the document get their own bounded inventory.
  const control = node => node?.nodeType === 1 && (node.tagName?.toLowerCase() === 'button'
    || ['button', 'radio', 'switch', 'checkbox'].includes(node.getAttribute('role')));
  const inventory = root => {
    if (analysisFailure) return null;
    if (subtrees.has(root)) return subtrees.get(root);
    const lists = { elements: [], labels: [], controls: [] };
    const stack = [{ node: root, depth: 0 }], open = [], seen = new Set();
    const offsets = () => ({ elements: lists.elements.length, labels: lists.labels.length, controls: lists.controls.length });
    const close = () => {
      const item = open.pop();
      item.end = offsets();
      subtrees.set(item.node, item);
    };
    try {
      while (stack.length) {
        const { node, depth } = stack.pop();
        while (open.length > depth) close();
        if (!charge()) return null;
        if (!node || seen.has(node) || ![1, 3, 8, 9, 11].includes(node.nodeType)) {
          unavailable('mutation_uninspectable', 'node_shape', node); return null;
        }
        if (depth > limits.depth) { unavailable('mutation_scan_overflow'); return null; }
        seen.add(node);
        open.push({ node, lists, start: offsets() });
        if (node.nodeType === 1) {
          lists.elements.push(node);
          if (node.getAttribute('aria-label') != null || node.getAttribute('aria-labelledby') != null) lists.labels.push(node);
          if (control(node)) lists.controls.push(node);
        }
        if (![1, 9, 11].includes(node.nodeType)) continue;
        const children = node.childNodes;
        if (!children || !Number.isInteger(children.length) || children.length < 0) {
          unavailable('mutation_uninspectable', 'children_shape', node); return null;
        }
        if (children.length > limits.children || stack.length + children.length > limits.visits - visits) {
          unavailable('mutation_scan_overflow'); return null;
        }
        for (let index = children.length - 1; index >= 0; index--) stack.push({ node: children[index], depth: depth + 1 });
      }
      while (open.length) close();
      return subtrees.get(root);
    } catch { unavailable('mutation_uninspectable', 'read_exception', root); return null; }
  };
  const candidates = (root, kind) => {
    const range = inventory(root);
    if (!range) return [];
    const list = range.lists[kind], start = range.start[kind], end = range.end[kind];
    if (start === end) return [];
    if (start === 0 && end === list.length) return list;
    // Account for each partial range we materialize, including repeated
    // historical edges. A cached physical scan cannot erase the work limit.
    visits += end - start;
    if (visits > limits.visits) return unavailable('mutation_scan_overflow');
    return list.slice(start, end);
  };
  const hasCandidate = (root, kind, match) => {
    for (const node of candidates(root, kind)) {
      if (!charge()) return false;
      if (match(node)) return true;
    }
    return false;
  };
  const elements = root => candidates(root, 'elements');
  let labelInventory = null;
  const labelData = () => {
    if (labelInventory) return labelInventory;
    const ids = new Map(), references = new Set(), referrers = new Map();
    for (const node of elements(document.documentElement)) {
      if (!charge()) break;
      const id = node.getAttribute('id');
      if (id) { const matches = ids.get(id) || []; matches.push(node); ids.set(id, matches); }
      const value = node.getAttribute('aria-labelledby');
      if (value != null) {
        if (value.length > 1_024 || value.trim().split(/\s+/).length > 32) { unavailable('mutation_uninspectable', 'label_bounds', node); break; }
        for (const token of value.trim().split(/\s+/)) if (token) {
          references.add(token); const referring = referrers.get(token) || new Set(); referring.add(node); referrers.set(token, referring);
        }
      }
    }
    labelInventory = { ids, references, referrers }; return labelInventory;
  };
  const labelledGroup = node => {
    if (!node || node.nodeType !== 1) return false;
    if (groupNames.has(node)) return groupNames.get(node);
    let named = false;
    const label = node.getAttribute('aria-label'), id = node.getAttribute('aria-labelledby');
    if (label != null) named = websiteModelNormalize(label) === 'Composer mode';
    else if (typeof id === 'string' && id && id.length <= 256 && !/\s/.test(id)) {
      const labels = labelData().ids.get(id) || [];
      named = labels.length === 1 && state.physical(labels[0]) && websiteModelNormalize(labels[0].textContent) === 'Composer mode';
    }
    groupNames.set(node, named); return named;
  };
  // Rendering a conversation is not a product-mode event. Tracked product
  // nodes take precedence even after moving into a message or detaching.
  const messageBoundary = '[data-message-author-role="user"], [data-message-author-role="assistant"], '
    + '[data-markdown-text-style="user-message"], [data-markdown-text-style="assistant-message"], '
    + 'article[data-turn="user"], article[data-turn="assistant"], [data-user-message-bubble]';
  const tracked = [...groups, ...works, ...(proof.forms || []), ...(proof.editors || [])];
  const touchesTracked = node => !!node && tracked.some(control => control === node
    || contains(control, node) || contains(node, control));
  const containsGroup = node => {
    if (node?.nodeType !== 1) return false;
    return hasCandidate(node, 'labels', labelledGroup) || !!analysisFailure;
  };
  const messageOnly = record => {
    // State transitions stay relevant until structural records establish which
    // controls belonged to a tracked group earlier in this mutation batch.
    if (record.type === 'attributes' && ['aria-pressed', 'aria-checked'].includes(record.attributeName)) return false;
    const element = record.target?.nodeType === 1 ? record.target : record.target?.parentElement;
    if (!element?.closest(messageBoundary) || touchesTracked(record.target)) return false;
    // A new/moved product group in a message is still relevant to provenance.
    for (let node = element; node; node = node.parentElement) {
      if (!charge() || labelledGroup(node)) return false;
    }
    if (record.type === 'attributes' && record.attributeName === 'aria-label' && record.oldValue === 'Composer mode') return false;
    return [...(record.addedNodes || []), ...(record.removedNodes || [])]
      .every(node => !touchesTracked(node) && !containsGroup(node));
  };
  // Only the exact current editor can qualify for this presentation exclusion.
  // It does not extend to ancestors, arbitrary page nodes or product controls.
  const composerCandidates = elements(document.documentElement).filter(node => {
    if (!charge()) return false;
    const editable = node.getAttribute('contenteditable') === 'true', textarea = node.tagName?.toLowerCase() === 'textarea';
    return node.getAttribute('id') === 'prompt-textarea' && (editable || textarea)
      || editable && (node.parentElement?.closest('#prompt-textarea') || node.getAttribute('aria-label') === 'Ask ChatGPT'
        || node.getAttribute('aria-label') === websiteChatTemporaryEditorLabel && websiteChatTemporaryEditorRequested()
        || node.getAttribute('aria-label') === chatGPTThreadLabel && chatGPTThreadRequested() && node.matches(chatGPTThreadEditor))
      || textarea && node.getAttribute('data-testid') === 'prompt-textarea';
  });
  const composer = proof.source === 'chat_composer_marker' && state.markerRecognized ? state.markedEditor
    : composerCandidates.length === 1 && composerCandidates[0]?.nodeType === 1
      && composerCandidates[0].isConnected ? composerCandidates[0] : null;
  const productNodes = [...tracked, ...(state.groups || []), state.work].filter(Boolean);
  const intersects = (left, right) => !!left && !!right && (left === right || contains(left, right) || contains(right, left));
  const emptyNodes = value => value == null || Number.isInteger(value.length) && value.length === 0;
  const observedAttributes = new Set(globalThis.__computaModelSignal?.attributeNames || []);
  const knownRecord = record => !!record && !!record.target
    && (record.type === 'attributes' && record.target.nodeType === 1 && typeof record.attributeName === 'string'
        && observedAttributes.has(record.attributeName)
        && emptyNodes(record.addedNodes) && emptyNodes(record.removedNodes)
      // Comment.data is also CharacterData. Keep these records in the same
      // bounded history analysis; accepting their shape does not ignore them.
      || record.type === 'characterData' && [3, 8].includes(record.target.nodeType)
      || record.type === 'childList' && record.target.nodeType === 1
        && record.addedNodes != null && record.removedNodes != null
        && Number.isInteger(record.addedNodes.length) && record.addedNodes.length >= 0
        && Number.isInteger(record.removedNodes.length) && record.removedNodes.length >= 0
        && typeof record.addedNodes[Symbol.iterator] === 'function' && typeof record.removedNodes[Symbol.iterator] === 'function');
  const presentationAttribute = record => knownRecord(record) && record.type === 'attributes'
    && record.target === composer && ['class', 'style'].includes(record.attributeName);
  const editorCanAffectReferencedLabel = () => {
    // An outside mode group may obtain its label through an editor-related ID.
    // Class/style can change that label's physical visibility without moving
    // either node. Bounded ID intersections suffice; no label text is read.
    const descendants = elements(composer).filter(node => node !== composer && node.getAttribute('id') != null);
    const references = elements(document.documentElement).filter(node => node.getAttribute('aria-labelledby') != null);
    if (descendants.length > 128 || references.length > 128) return true;
    const sources = [composer, ...descendants];
    let ancestor = composer.parentElement, depth = 0;
    for (; ancestor && depth < 64; ancestor = ancestor.parentElement, depth++) sources.push(ancestor);
    if (ancestor) return true;
    const ids = new Set(sources.map(node => node.getAttribute('id')).filter(id => typeof id === 'string' && id));
    for (const node of references) {
      const value = node.getAttribute('aria-labelledby');
      if (typeof value !== 'string' || value.length > 1_024) return true;
      const tokens = value.trim().split(/\s+/);
      if (tokens.length > 32 || tokens.some(id => ids.has(id))) return true;
    }
    return false;
  };
  const presentationBatchSafe = () => {
    if (records.length > 4_096 || !records.some(presentationAttribute)) return false;
    // A Chat marker lives on the editor's enclosing form. That relationship
    // does not make the exact editor's class/style presentation product state;
    // all marker, ancestry and editor-identity mutations stay relevant below.
    const presentationProductNodes = proof.source === 'chat_composer_marker' && state.markerRecognized
      && composer === state.markedEditor ? productNodes.filter(node => node !== state.markedForm && node !== composer) : productNodes;
    if (!composer || composer.closest(messageBoundary)
      || presentationProductNodes.some(node => intersects(node, composer)) || containsGroup(composer)
      || candidates(composer, 'controls').length
      || editorCanAffectReferencedLabel()) return false;
    for (const record of records) {
      if (!knownRecord(record)) return false;
      // Labels can be referenced from elsewhere. Their intermediate values and
      // structural/text replacements retain the existing conservative budget,
      // including replacements inside a message that labels an outside group.
      if (record.type === 'childList' || record.type === 'characterData' || record.type === 'attributes'
        && ['aria-label', 'aria-labelledby', 'id', 'role'].includes(record.attributeName)) return false;
      if (presentationAttribute(record) || messageOnly(record)) continue;
      if (record.type === 'attributes' && intersects(record.target, composer)) return false;
    }
    return true;
  };
  const ignorePresentation = presentationBatchSafe();
  // Metadata only, frozen at first invalidation. The phase comes from the
  // current private submission record, never the observer's older invocation.
  const submission = globalThis.__computaChatSubmissionState;
  const submissionRecord = submission?.pending || submission?.lastVerified;
  const phase = !submission ? 'none' : submission.document !== document || submission.owner !== proof.owner || submission.revoked
    ? 'unknown' : !submissionRecord ? 'none' : ['prepared', 'send_claimed', 'verified'].includes(submissionRecord.phase)
      ? submissionRecord.phase : 'unknown';
  const histogram = { version: 1, phase, capped: false,
    types: { attributes: 0, childList: 0, characterData: 0, other: 0 },
    scopes: { trackedProduct: 0, message: 0, composer: 0, other: 0 },
    composerAttributes: { class: 0, style: 0, other: 0 } };
  const increment = (bucket, key) => { if (bucket[key] < 1_000) bucket[key]++; else histogram.capped = true; };
  const countRecord = record => {
    const type = ['attributes', 'childList', 'characterData'].includes(record?.type) ? record.type : 'other';
    const target = record?.target, element = target?.nodeType === 1 ? target : target?.parentElement;
    const scope = productNodes.some(node => intersects(node, target)) ? 'trackedProduct'
      : element?.closest?.(messageBoundary) ? 'message' : element === composer && composer ? 'composer' : 'other';
    increment(histogram.types, type); increment(histogram.scopes, scope);
    if (scope === 'composer' && type === 'attributes')
      increment(histogram.composerAttributes, ['class', 'style'].includes(record.attributeName) ? record.attributeName : 'other');
  };
  const relevant = [];
  let ignored = 0;
  // Counts describe the examined prefix, stopping at the first over-budget
  // relevant record. Unrelated message rendering does not consume that budget.
  for (const record of records) {
    countRecord(record);
    if (!knownRecord(record)) { relevant.push(record); unavailable('mutation_uninspectable', 'record_shape', record?.target); break; }
    if (record.type === 'childList' && record.addedNodes.length + record.removedNodes.length > limits.children) {
      relevant.push(record); unavailable('mutation_scan_overflow'); break;
    }
    if (messageOnly(record) || ignorePresentation && presentationAttribute(record)) ignored++;
    else relevant.push(record);
    if (analysisFailure || relevant.length > limits.relevant || relevant.length + ignored >= limits.records) break;
  }
  Object.freeze(histogram.types); Object.freeze(histogram.scopes); Object.freeze(histogram.composerAttributes); Object.freeze(histogram);
  const counts = { relevant: relevant.length, ignored, histogram };
  const invalidate = reason => chatGPTInvalidateProductProof(proof, reason, { ...counts, failure: analysisFailureDiagnostic });
  if (analysisFailure) { invalidate(analysisFailure); return; }
  if (records.length > limits.records || relevant.length > limits.relevant) { invalidate('mutation_overflow'); return; }
  if (proof.source === 'chat_composer_marker') {
    // Keep the same bounded history scan for hidden/removed predecessors. A
    // temporary-page transition may mount a new Chat composer while retaining
    // its hidden predecessor; it cannot erase a Work/marker-loss transition.
    const forms = proof.forms, editors = proof.editors;
    const registerComposer = node => {
      for (const candidate of elements(node)) {
        if (!charge()) return;
        if (candidate.tagName?.toLowerCase() !== 'form'
          || candidate.getAttribute('data-chatgpt-composer') == null && candidate.getAttribute('data-thread-find-composer') == null
          || !state.outside(candidate) && !forms.has(candidate)) continue;
        if (!state.markerShape(candidate)) { unavailable('product_history_ambiguous'); return; }
        forms.add(candidate);
        if (forms.size > 64) { unavailable('mutation_scan_overflow'); return; }
      }
    };
    for (const record of relevant) if (record.type === 'childList') {
      if (!proof.temporaryRequested && [...record.removedNodes].some(node =>
        contains(node, proof.form) || contains(node, proof.editor))) {
        invalidate('product_history_ambiguous'); return;
      }
      for (const node of [...record.addedNodes, ...record.removedNodes]) registerComposer(node);
      if (analysisFailure) break;
    }
    if (analysisFailure) { invalidate(analysisFailure); return; }
    for (const record of relevant) if (record.type === 'attributes') {
      const node = record.target, name = record.attributeName;
      const markerAttribute = ['data-chatgpt-composer', 'data-thread-find-composer'].includes(name);
      if (markerAttribute && (forms.has(node) || node.tagName?.toLowerCase() === 'form'
        && state.outside(node) && (record.oldValue != null || node.getAttribute(name) != null))) {
        if (record.oldValue !== node.getAttribute(name) || !state.markerShape(node)) {
          invalidate('product_history_ambiguous'); return;
        }
      }
      if (forms.has(node) && name === 'data-composer-placement'
        && (!['home', 'thread'].includes(record.oldValue) || !state.markerShape(node))) {
        invalidate('product_history_ambiguous'); return;
      }
      if (editors.has(node) && ['contenteditable', 'role', 'aria-label'].includes(name)
        && record.oldValue !== node.getAttribute(name)) {
        // Only the active, Chat-marked editor may acquire the temporary name.
        if (name === 'aria-label' && node === state.markedEditor && websiteChatTemporaryEditorRequested()
          && record.oldValue === 'Ask ChatGPT' && node.getAttribute(name) === websiteChatTemporaryEditorLabel) continue;
        if (name === 'aria-label' && node === state.markedEditor && chatGPTThreadRequested()
          && record.oldValue === websiteChatTemporaryEditorLabel && node.matches(chatGPTThreadEditor)) continue;
        invalidate('product_history_ambiguous'); return;
      }
    }
    if (!state.markerRecognized || !proof.temporaryRequested
      && (!state.markerReady || state.markedForm !== proof.form || state.markedEditor !== proof.editor)) {
      invalidate('not_ready'); return;
    }
    forms.add(state.markedForm); editors.add(state.markedEditor);
    if (forms.size > 64 || editors.size > 64) { invalidate('mutation_scan_overflow'); return; }
  }
  const ownedControls = new Set(works);
  const historicallyOwnedNodes = new Set(works);
  const ownControl = node => { ownedControls.add(node); if (ownedControls.size > 128) unavailable('mutation_scan_overflow'); };
  const trackWork = (node, observedInTrackedGroup = false) => {
    const trackedGroup = observedInTrackedGroup || works.has(node) || [...groups].some(group => contains(group, node));
    if (!state.modeControl(node, trackedGroup)) return;
    works.add(node);
    if (works.size > 128) { unavailable('work_overflow'); return; }
    if (node.getAttribute('aria-pressed') === 'true' || node.getAttribute('aria-checked') === 'true') invalidate('work_selected');
  };
  const register = (node, allowNewGroups, historicalOutsideRoot = false) => {
    if (!node || node.nodeType !== 1) return;
    for (const candidate of candidates(node, 'labels')) {
      if (!charge()) return;
      if (historicalOutsideRoot && allowNewGroups && !groups.has(candidate)
        && labelledGroup(candidate) && !state.outside(candidate)
        && (candidate === node || !contains(node, candidate.closest(messageBoundary)))) {
        unavailable('product_history_ambiguous'); return;
      }
      if (allowNewGroups && state.outside(candidate) && labelledGroup(candidate)) {
        groups.add(candidate); if (groups.size > 64) { unavailable('group_overflow'); return; }
      }
    }
    const owned = groups.has(node) || [...groups].some(group => contains(group, node));
    if (owned) for (const candidate of candidates(node, 'controls')) {
      if (!charge()) return;
      ownControl(candidate); trackWork(candidate);
    }
  };
  if (state.group) groups.add(state.group);
  if (groups.size > 64 || works.size > 128) { invalidate(groups.size > 64 ? 'group_overflow' : 'work_overflow'); return; }
  if (state.work) trackWork(state.work);
  for (const group of groups) register(group, false);
  if (analysisFailure) { invalidate(analysisFailure); return; }
  // Process structural provenance before attribute records. A control can be
  // mounted, switched to Work, switched back and detached within one batch.
  for (const record of relevant) if (record.type === 'childList') {
    // A detached group authored in a message cannot become trusted just
    // because its final ancestry no longer contains that message boundary.
    const allowNewGroups = state.outside(record.target);
    register(record.target, allowNewGroups);
    const ownedTarget = groups.has(record.target) || [...groups].some(group => contains(group, record.target));
    if (record.addedNodes.length + record.removedNodes.length > limits.children) { unavailable('mutation_scan_overflow'); break; }
    for (const node of [...record.addedNodes, ...record.removedNodes]) {
      if (!charge() || !inventory(node)) break;
      register(node, allowNewGroups, true);
      if (ownedTarget) for (const descendant of elements(node)) {
        if (!charge()) break;
        historicallyOwnedNodes.add(descendant);
        if (historicallyOwnedNodes.size > limits.children) { unavailable('mutation_scan_overflow'); break; }
      }
      if (ownedTarget && node?.nodeType === 1) for (const candidate of candidates(node, 'controls')) {
        if (!charge()) break;
        ownControl(candidate); trackWork(candidate, true);
      }
      if (analysisFailure) break;
    }
    if (analysisFailure) break;
  }
  if (analysisFailure) { invalidate(analysisFailure); return; }
  if (groups.size > 64) { invalidate('group_overflow'); return; }
  if (works.size > 128) { invalidate('work_overflow'); return; }
  if (state.contradictory) { invalidate('contradictory_controls'); return; }
  // A later current label cannot explain a historical label or referenced-ID
  // transition. Keep that uncertainty negative instead of inventing provenance.
  const relevantRecords = new Set(relevant);
  const controlName = node => websiteModelNormalize(node.getAttribute('aria-label') || node.innerText || node.textContent);
  const potentialLabelHistory = relevant.some(record => record.type === 'characterData'
    ? ['Chat', 'Work', 'Composer mode'].includes(websiteModelNormalize(record.oldValue || ''))
    : record.type === 'attributes' && (record.attributeName === 'aria-label'
      && [record.oldValue, record.target.getAttribute('aria-label')].some(value => ['Chat', 'Work', 'Composer mode'].includes(websiteModelNormalize(value || '')))
      || ['aria-pressed', 'aria-checked'].includes(record.attributeName) && record.oldValue === 'true' && controlName(record.target) === 'Work'
      || record.attributeName === 'role' && ['button', 'radio', 'switch', 'checkbox'].includes(record.oldValue) && controlName(record.target) === 'Work'));
  const productReferrers = new Map();
  const potentialReferrer = node => {
    if (productReferrers.has(node)) return productReferrers.get(node);
    const potential = potentialLabelHistory || groups.has(node) || ownedControls.has(node)
      || hasCandidate(node, 'controls', candidate => candidate !== node && ['Chat', 'Work'].includes(controlName(candidate)));
    productReferrers.set(node, potential); return potential;
  };
  let productReferenceData = null;
  const referencedSources = () => {
    if (productReferenceData) return productReferenceData;
    const data = labelData(), sources = new Set(), ids = new Set();
    for (const [id, nodes] of data.referrers) if ([...nodes].some(potentialReferrer)) {
      ids.add(id); for (const node of data.ids.get(id) || []) sources.add(node);
    }
    productReferenceData = { sources, ids }; return productReferenceData;
  };
  for (const record of records) {
    const target = record.target?.nodeType === 1 ? record.target : record.target?.parentElement;
    if (!charge()) break;
    if (record.type === 'attributes') {
      const name = record.attributeName;
      if (relevantRecords.has(record) && (name === 'aria-labelledby' && potentialReferrer(target) || name === 'aria-label'
        && [record.oldValue, target.getAttribute('aria-label')].some(value => ['Composer mode', 'Work'].includes(websiteModelNormalize(value || '')))
        ) || name === 'id' && [record.oldValue, target.getAttribute('id')].some(value => value && referencedSources().ids.has(value))) {
        invalidate('product_history_ambiguous'); return;
      }
      if (name === 'role' && [record.oldValue, target.getAttribute('role')].some(value => ['button', 'radio', 'switch', 'checkbox'].includes(value))
        && (historicallyOwnedNodes.has(target) || ownedControls.has(target) || [...groups].some(group => contains(group, target)))) {
        invalidate('product_history_ambiguous'); return;
      }
    } else if (record.type === 'childList' || record.type === 'characterData') {
      if ([...ownedControls].some(node => node === target || contains(node, target))
        || [...referencedSources().sources].some(node => node === target || contains(node, target))) {
        invalidate('product_history_ambiguous'); return;
      }
    }
  }
  if (analysisFailure) { invalidate(analysisFailure); return; }
  if (relevant.some(record => record?.type === 'attributes'
    && ['aria-pressed', 'aria-checked'].includes(record.attributeName) && record.oldValue === 'true'
    && works.has(record.target))) invalidate('work_selected');
}
function chatGPTProductModeProof() {
  const started = chatGPTSyncWorkStart();
  try { return chatGPTProductModeProofUnprofiled(); }
  finally { chatGPTSyncWorkEnd(7, started); }
}
function chatGPTProductModeProofUnprofiled() {
  const proof = globalThis.__computaChatProductMode;
  const state = chatGPTProductModeState();
  if (!proof || proof.invalidated) return null;
  if (proof.owner !== globalThis.__computaModelOwner) return chatGPTInvalidateProductProof(proof, 'owner');
  if (proof.document !== document) return chatGPTInvalidateProductProof(proof, 'document');
  if (window !== window.top) return chatGPTInvalidateProductProof(proof, 'frame');
  if (location.origin !== 'https://chatgpt.com') return chatGPTInvalidateProductProof(proof, 'origin');
  if (!/^\/(?:c\/(?:[A-Za-z0-9-]+|local-chatgpt(?:%3[Aa]|:)[A-Za-z0-9-]+)\/?)?$/.test(new URL(document.URL).pathname))
    return chatGPTInvalidateProductProof(proof, 'route');
  if (state.contradictory) return chatGPTInvalidateProductProof(proof, 'contradictory_controls');
  if (proof.source === 'chat_composer_marker' && (!state.markerRecognized
    || state.groups.length > 0 && (!state.recognized || state.chatSelected !== true)
    || !proof.temporaryRequested && (!state.markerReady || state.markedForm !== proof.form || state.markedEditor !== proof.editor))) {
    return chatGPTInvalidateProductProof(proof, 'not_ready');
  }
  if (proof.source !== 'chat_composer_marker' && !proof.temporaryRequested && (!state.ready || state.chatSelected !== true)) {
    return chatGPTInvalidateProductProof(proof, 'not_ready');
  }
  // Only the private acknowledgement changes between these consecutive
  // checks; reuse this physical observation within this synchronous call.
  const renderedTemporary = chatGPTRenderedTemporary();
  if (proof.temporaryRequested && renderedTemporary) proof.temporaryAcknowledged = true;
  if (renderedTemporary && !proof.temporaryAcknowledged) return null;
  return { product: 'chatgpt', mode: 'chat', source: proof.source || 'composer_mode_control',
    temporaryTransition: proof.temporaryAcknowledged ? 'acknowledged' : 'not_requested' };
}
function chatGPTTemporaryVerified() {
  const started = chatGPTSyncWorkStart();
  try { return chatGPTTemporaryVerifiedUnprofiled(); }
  finally { chatGPTSyncWorkEnd(8, started); }
}
function chatGPTTemporaryVerifiedUnprofiled() {
  return chatGPTRenderedTemporary() && chatGPTProductModeProof()?.temporaryTransition === 'acknowledged';
}
function chatGPTProductModeAction(request) {
  const state = chatGPTProductModeState();
  const reject = () => ({ error: 'product_mode_unverified', productModeDiagnostic: chatGPTProductModeDiagnostic(chatGPTProductModeState()) });
  const fresh = chatGPTMessageRoots('user').length === 0 && chatGPTMessageRoots('assistant').length === 0
    && globalThis.__computaModelFirstSubmitted !== true && !globalThis.__computaModelFirstProof;
  const root = new URL(document.URL).pathname === '/' && !chatGPTRenderedTemporary()
    && new URL(document.URL).searchParams.get('temporary-chat') !== 'true';
  let proof = chatGPTProductModeProof();
  const markerAdmission = state.groups.length === 0 && state.markerReady;
  if (!proof && !globalThis.__computaChatProductMode && fresh && root
    && (state.ready && state.chatSelected === true || markerAdmission)) {
    // Pending mode mutations belong to the pre-proof phase. The next observed
    // mutation can revoke this proof even if Work immediately switches back.
    globalThis.__computaModelSignal?.observer?.takeRecords?.();
    globalThis.__computaChatProductMode = { owner: globalThis.__computaModelOwner, document,
      source: markerAdmission ? 'chat_composer_marker' : 'composer_mode_control',
      ...(markerAdmission ? { form: state.markedForm, editor: state.markedEditor, composerTools: !!state.composerTools,
        forms: new Set([state.markedForm]), editors: new Set([state.markedEditor]) } : {}),
      groups: new Set(state.group ? [state.group] : []), works: new Set(state.work ? [state.work] : []), invalidated: false,
      temporaryRequested: false, temporaryAcknowledged: false };
    proof = chatGPTProductModeProof();
  }
  const actionAvailable = !globalThis.__computaChatProductMode && fresh && root && state.ready && state.workSelected === true
    && globalThis.__computaChatModeClickClaimed !== true;
  if (request.action === 'ensureChatMode' && !proof) {
    if (!actionAvailable || !chatGPTControlExposed(state.chat)) return reject();
    globalThis.__computaChatModeClickClaimed = true;
    state.chat.click();
    return { chatModeReady: false, chatModeActionAvailable: false, pending: true };
  }
  if (proof) return { chatModeReady: true, chatModeActionAvailable: false, productModeEvidence: proof };
  if (request.action === 'inspect' && fresh && root && state.ready && state.workSelected === true
    && globalThis.__computaChatModeClickClaimed === true)
    return { chatModeReady: false, chatModeActionAvailable: false, pending: true };
  if (request.action === 'inspect' && fresh && root && actionAvailable)
    return { chatModeReady: false, chatModeActionAvailable: true };
  const disabledControl = node => node.disabled === true || node.getAttribute('aria-disabled') === 'true';
  if (request.action === 'inspect' && fresh && root && !globalThis.__computaChatProductMode
    && globalThis.__computaChatModeClickClaimed !== true && globalThis.__computaModelTemporaryRequested !== true
    && (state.recognized && state.visible(state.group) && state.visible(state.chat) && state.visible(state.work)
        && (disabledControl(state.chat) || disabledControl(state.work))
      || state.groups.length === 0 && state.markerRecognized
        && (disabledControl(state.markedEditor) || disabledControl(state.markedTrigger)))) {
    // The signed-in page briefly disables recognized mode controls or the
    // marked Chat composer while hydrating. This is only a bounded native
    // readiness wait; neither provenance nor any click is authorized yet.
    return { chatModeReady: false, chatModeActionAvailable: false, chatModeHydrating: true, pending: true };
  }
  if (request.action === 'inspect' && fresh && root && !state.group && !document.querySelectorAll('#prompt-textarea, [contenteditable="true"]').length)
    return { chatModeReady: false, chatModeActionAvailable: false };
  return reject();
}
// A missing DOM root is never ownership proof. This one-shot, read-only wait
// applies only after native and JS both adopted the exact first submission.
// It retains negative mutation history and the original native call cutoff;
// the ordinary full-body/model proof remains responsible for any successor.
let chatGPTUserRootGapDisposition = 'not_attempted';
let chatGPTInvocationUserRootGap = null;
function chatGPTUserRootGapCurrent(claim, requireDetached = true) {
  chatGPTDrainSignalRecords();
  websiteChatDrainPinnedMutations(claim.pin);
  const state = claim.state, record = claim.record, pin = globalThis.__computaChatPresetPin;
  if (Date.now() >= claim.deadline) { claim.outcome = 'expired'; return false; }
  if (!['waiting', 'returned'].includes(claim.outcome) || record.userRootGap !== claim
    || claim.document !== document || claim.invocation !== websiteChatInvocationLease
    || globalThis.__computaChatActiveInvocation !== claim.invocation
    || !chatGPTSubmissionContext(state) || state.pending != null || state.lastVerified !== record
    || record.phase !== 'verified' || record.sequence !== 1 || !chatGPTSubmissionPins(record)
    || record.document !== document || record.owner !== input.ownerToken
    || record.root !== claim.oldRoot || record.body !== claim.oldBody
    || requireDetached && (claim.oldRoot.isConnected || claim.oldBody.isConnected)
    || record.fingerprint !== input.expectedFirstUserFingerprint
    || input.submissionSequence !== 1 || input.submissionMarker !== record.marker
    || input.expectedFirstUserMarker !== record.marker || globalThis.__computaModelFirstMarker !== record.marker
    || globalThis.__computaModelFirstSubmitted !== true || globalThis.__computaModelLastSubmissionCount !== 0
    || globalThis.__computaModelFirstProof !== claim.firstProof
    || claim.firstProof?.fingerprint !== record.fingerprint || claim.firstProof.marker !== record.marker
    || globalThis.__computaModelFirstPrompt !== claim.prompt || record.canonical !== claim.canonical
    || !websiteModelChoiceEqual(input.expectedModelChoice, claim.modelChoice)
    || !websiteModelChoiceEqual(input.firstUserExpansionModelChoice, claim.modelChoice)
    || !websiteModelChoiceEqual(state.modelChoice, claim.modelChoice)
    || !pin || pin !== claim.pin || pin.invalidated === true || pin.owner !== input.ownerToken || pin.document !== document
    || pin.selection !== claim.selection || pin.headerTrigger !== claim.header
    || !websiteModelChoiceEqual(websiteChatPresetChoice(pin.selection?.family, pin.selection?.power), claim.modelChoice)) return false;
  const picker = websiteChatPickerState();
  return picker.trigger === claim.header && websiteChatClosedHeaderMatches(picker, pin.selection.power, pin)
    && !picker.duplicate && !picker.conflicting && !picker.indicatorInvalid
    && !picker.selectionAmbiguous && !picker.navigationAmbiguous;
}
async function chatGPTWaitForBoundUserRoot() {
  chatGPTUserRootGapDisposition = 'not_eligible';
  const state = globalThis.__computaChatSubmissionState, record = state?.lastVerified;
  const now = Date.now(), expiry = input.evaluationDeadlineEpochMilliseconds;
  if (input.action !== 'inspect' || input.submissionSequence !== 1
    || !Array.isArray(input.expectedUserCounts) || input.expectedUserCounts.length !== 1 || input.expectedUserCounts[0] !== 1
    || input.allowBoundFirstUserExpansion !== true || input.allowFirstUserBinding === true || input.allowFirstUserExpansion === true
    || input.allowProvisionalFirstUserExpansion === true || input.allowBoundFirstUserRemountRefresh === true
    || input.suppressFirstUserExpansionClaim === true || globalThis.__computaModelBoundFirstExpansion != null
    || !Number.isSafeInteger(expiry) || expiry <= now || expiry > now + 30_000
    || !record || record.userRootGap != null || record.replacement != null
    || !record.root || !record.body || record.root.isConnected !== false || record.body.isConnected !== false
    || !websiteModelChoiceValid(input.expectedModelChoice) || chatGPTMessageRoots('user').length !== 0) return false;
  const claim = { state, record, oldRoot: record.root, oldBody: record.body, document,
    invocation: websiteChatInvocationLease, firstProof: globalThis.__computaModelFirstProof,
    prompt: globalThis.__computaModelFirstPrompt, canonical: record.canonical,
    modelChoice: input.expectedModelChoice, pin: globalThis.__computaChatPresetPin,
    selection: globalThis.__computaChatPresetPin?.selection, header: globalThis.__computaChatPresetPin?.headerTrigger,
    deadline: Math.min(expiry, now + 1_800), outcome: 'waiting', records: 0, nodes: 0, successor: null };
  // Admission itself creates no recoverable claim. Temporarily associate it
  // only to evaluate the exact same predicates used on every awaited wake.
  record.userRootGap = claim;
  if (!chatGPTUserRootGapCurrent(claim)) { delete record.userRootGap; return false; }
  chatGPTInvocationUserRootGap = claim;
  chatGPTUserRootGapDisposition = 'waiting';
  const selectorAttributes = ['data-message-author-role', 'data-markdown-text-style', 'data-turn', 'data-user-message-bubble'];
  const isRoot = node => node?.nodeType === 1 && (node.getAttribute('data-message-author-role') === 'user'
    || node.getAttribute('data-markdown-text-style') === 'user-message'
    || node.tagName === 'ARTICLE' && node.getAttribute('data-turn') === 'user' || node.hasAttribute('data-user-message-bubble'));
  const remember = node => {
    let outer = node;
    for (let parent = node.parentElement; parent; parent = parent.parentElement) {
      if (++claim.nodes > 256) return false;
      if (isRoot(parent)) outer = parent;
    }
    if (outer === claim.oldRoot || outer === claim.oldBody || claim.successor && claim.successor !== outer) return false;
    claim.successor = outer;
    return true;
  };
  const ledger = records => {
    for (const mutation of records) {
      if (++claim.records > 64) return false;
      // Attribute history is deliberately negative-only: a root that acquired
      // and lost a selector in one batch cannot be erased by its final shape.
      if (mutation.type === 'attributes') {
        const name = mutation.attributeName, target = mutation.target;
        if (!selectorAttributes.includes(name) || target?.nodeType !== 1) return false;
        const valueIsUser = value => name === 'data-user-message-bubble' ? value != null
          : name === 'data-markdown-text-style' ? value === 'user-message'
            : name === 'data-turn' ? target.tagName === 'ARTICLE' && value === 'user' : value === 'user';
        if (valueIsUser(mutation.oldValue) || valueIsUser(target.getAttribute(name))) return false;
        for (let parent = target; parent; parent = parent.parentElement) {
          if (++claim.nodes > 256 || isRoot(parent)) return false;
        }
        continue;
      }
      if (mutation.type !== 'childList') return false;
      if (mutation.addedNodes.length + mutation.removedNodes.length + claim.nodes > 256) return false;
      const pending = [...mutation.addedNodes, ...mutation.removedNodes];
      while (pending.length) {
        if (++claim.nodes > 256) return false;
        const node = pending.pop();
        if (isRoot(node)) { if (!remember(node)) return false; }
        else if (node.nodeType === 1) {
          // An added nested body may already belong to the one outer root.
          let root = null;
          for (let parent = node.parentElement; parent; parent = parent.parentElement) {
            if (++claim.nodes > 256) return false;
            if (isRoot(parent)) root = parent;
          }
          if (root) { if (!remember(root)) return false; }
          else {
            if (pending.length + node.childNodes.length + claim.nodes > 256) return false;
            pending.push(...node.childNodes);
          }
        }
      }
    }
    return true;
  };
  await new Promise(resolve => {
    let finished = false, observer;
    const finish = outcome => {
      if (finished) return;
      finished = true; claim.outcome = outcome;
      observer?.disconnect?.(); resolve(null);
    };
    const check = records => {
      if (finished) return;
      try {
        if (!ledger(records || []) || !chatGPTUserRootGapCurrent(claim))
          return finish(claim.outcome === 'expired' ? 'expired' : 'rejected');
        const roots = chatGPTMessageRoots('user');
        if (roots.length > 1) return finish('rejected');
        if (roots.length === 1) {
          if (!remember(roots[0]) || !roots[0].isConnected) return finish('rejected');
          return finish('returned');
        }
      } catch { finish('rejected'); }
    };
    observer = new MutationObserver(check);
    observer.observe(document, { subtree: true, childList: true, attributes: true, attributeOldValue: true,
      attributeFilter: selectorAttributes });
    check([]);
    if (finished) return;
    const milliseconds = Math.max(0, claim.deadline - Date.now());
    const clockFinished = outcome => {
      if (!finished) finish(outcome);
      else if (!claim.readFinished && claim.outcome === 'returned') claim.outcome = outcome;
    };
    const clock = window.webkit?.messageHandlers?.computaModelClock;
    if (clock && typeof clock.postMessage === 'function') {
      try { Promise.resolve(clock.postMessage({ ownerToken: input.ownerToken, operationID: input.operationID, milliseconds }))
        .then(() => clockFinished('expired'), () => clockFinished('clock_failed')); }
      catch { clockFinished('clock_failed'); }
    } else setTimeout(() => clockFinished('expired'), milliseconds);
  });
  if (claim.outcome === 'returned' && !chatGPTUserRootGapCurrent(claim) && claim.outcome === 'returned') claim.outcome = 'rejected';
  chatGPTUserRootGapDisposition = claim.outcome;
  return claim.outcome === 'returned';
}
function chatGPTUserRootGapReadFailure() {
  const claim = chatGPTInvocationUserRootGap || (input.allowBoundFirstUserRemountRefresh === true
    ? globalThis.__computaModelBoundFirstExpansion?.userRootGap : null);
  if (!claim) return null;
  // After the existing certifier rebinds the nodes, its own full guard governs
  // identity. This invocation still cannot publish past its original cutoff.
  if (claim.outcome !== 'returned' || Date.now() >= claim.deadline
    || globalThis.__computaChatActiveInvocation !== websiteChatInvocationLease) {
    if (Date.now() >= claim.deadline) claim.outcome = 'expired';
    chatGPTUserRootGapDisposition = claim.outcome;
    return chatGPTUserCountFailure('entry', 0, chatGPTMessageRoots('user').length);
  }
  return null;
}
// Shape-only evidence at rejected branches; no diagnostic grants authority.
function chatGPTUserCountFailure(stage, entryCount, currentCount) {
  const failure = { error: 'conversation_changed', detail: 'user_count' };
  try {
    if (!['action_precheck', 'repeated_submit', 'entry', 'preparation_final_read', 'outer_final_read'].includes(stage)
      || !['inspect', 'prepare', 'insert', 'sendReady', 'submit', 'verifyModel', 'verifyProductMode',
        'ensureChatMode', 'enableTemporary', 'selectModel', 'discoverModels', 'modelDiagnostic', 'stop', 'cleanup'].includes(input.action))
      return failure;
    const finiteCount = value => Number.isSafeInteger(value) && value >= 0 && value <= 10_000 ? value : null;
    const expected = Array.isArray(input.expectedUserCounts) && input.expectedUserCounts.length >= 1
      && input.expectedUserCounts.length <= 2 && input.expectedUserCounts.every(value => finiteCount(value) !== null)
      && new Set(input.expectedUserCounts).size === input.expectedUserCounts.length ? [...input.expectedUserCounts] : null;
    failure.userCountDiagnostic = { kind: 'chatgpt_user_count_v1', stage, action: input.action,
      entryUserCount: finiteCount(entryCount), currentUserCount: finiteCount(currentCount), expectedUserCounts: expected,
      expectedCountMatches: expected !== null && finiteCount(currentCount) !== null && expected.includes(currentCount),
      topFrame: window === window.top, urlMatches: document.URL === input.expectedURL,
      originMatches: location.origin === 'https://chatgpt.com', ownerMatches: globalThis.__computaModelOwner === input.ownerToken };
    const record = globalThis.__computaChatSubmissionState?.lastVerified;
    Object.assign(failure.userCountDiagnostic, { boundRootPresent: !!record?.root, boundBodyPresent: !!record?.body,
      boundRootConnected: !!record?.root?.isConnected, boundBodyConnected: !!record?.body?.isConnected,
      gapDisposition: chatGPTUserRootGapDisposition });
  } catch { /* Diagnostics never replace the original fail-closed result. */ }
  return failure;
}
async function chatGPTGuardedPageAction(request, fingerprint = null) {
  const setupStarted = chatGPTPreparationNow();
  const product = chatGPTProductModeAction(request);
  chatGPTPreparationRecord('guardedSetupMs', setupStarted);
  if (product.error) return product;
  if (['ensureChatMode', 'verifyProductMode'].includes(request.action)) return { ...product, temporary: chatGPTTemporaryVerified() };
  if (!product.chatModeReady && request.action !== 'inspect') return { error: 'product_mode_unverified' };
  if (request.action === 'insert' && (request.submissionSequence != null || request.submissionMarker != null
    || globalThis.__computaChatSubmissionState != null)) {
    const beginStarted = chatGPTPreparationNow();
    let failure;
    try { failure = await chatGPTBeginSubmission(request); }
    finally { chatGPTPreparationRecord('beginSubmissionMs', beginStarted); }
    if (failure) return failure;
  }
  const result = await providerPageAction(request, fingerprint);
  chatGPTPreparationRecord('providerReturnMs', chatGPTProviderReturnStarted);
  const finalizationStarted = chatGPTPreparationNow();
  if (result.error) return result;
  const finalProduct = chatGPTProductModeAction({ ...request, action: 'verifyProductMode' });
  if (finalProduct.error && product.chatModeReady) return finalProduct;
  const finalized = { ...result, ...(finalProduct.error ? product : finalProduct), temporary: chatGPTTemporaryVerified() };
  chatGPTPreparationRecord('guardedFinalizationMs', finalizationStarted);
  return finalized;
}
function chatGPTStructure(visible) {
  const buttons = [...document.querySelectorAll('button')].filter(visible).filter(button =>
    ['Copy', 'Copy message'].includes(button.getAttribute('aria-label') || (button.textContent || '').trim()))
    .sort((a, b) => Number(a.getAttribute('aria-label') === 'Copy message') - Number(b.getAttribute('aria-label') === 'Copy message')).slice(0, 3);
  // Preserve the one diagnostic receipt until the assistant footer exists.
  if (!buttons.some(button => !button.disabled && button.getAttribute('aria-disabled') !== 'true'
    && (button.getAttribute('aria-label') || (button.textContent || '').trim()) === 'Copy')) return '';
  const safeRoles = ['article', 'button', 'group', 'main', 'textbox', 'list', 'listitem', 'presentation', 'none'];
  const ancestorsOf = start => {
    const ancestors = [];
    for (let node = start, depth = 0; node && depth < 20; node = node.parentElement, depth++) {
      const role = node.getAttribute('role'), turn = node.getAttribute('data-turn');
      const author = node.getAttribute('data-message-author-role'), style = node.getAttribute('data-markdown-text-style');
      const testId = node.getAttribute('data-testid');
      const metadata = { tag: /^[a-zA-Z0-9-]{1,24}$/.test(node.tagName) ? node.tagName.toLowerCase() : 'other',
        ...(safeRoles.includes(role) ? { role } : {}),
        ...(turn ? { turn: ['user', 'assistant'].includes(turn) ? turn : 'other' } : {}),
        ...(author ? { author: ['user', 'assistant'].includes(author) ? author : 'other' } : {}),
        ...(style ? { style: ['user-message', 'assistant-message'].includes(style) ? style : 'other' } : {}),
        ...(testId && /^[a-z0-9_-]{1,64}$/.test(testId) ? { testId } : {}),
        dataAttributes: [...node.attributes].map(attribute => attribute.name)
          .filter(name => /^data-[a-z0-9_-]{1,32}$/.test(name)).sort().slice(0, 8) };
      if (metadata.dataAttributes.length || role || turn || author || style || testId) ancestors.push(metadata);
    }
    return ancestors;
  };
  const replyBodies = [];
  if (typeof document.createTreeWalker === 'function') {
    const walker = document.createTreeWalker(document.body, 4);
    for (let textNode = walker.nextNode(); textNode; textNode = walker.nextNode()) {
      const text = (textNode.nodeValue || '').trim();
      const parent = textNode.parentElement;
      if (!parent || parent.closest('[data-user-message-bubble]') || text.length > 220_000 || !text.startsWith('{')) continue;
      let value; try { value = JSON.parse(text); } catch { continue; }
      if (!['tool_calls', 'message'].includes(value?.type)) continue;
      const ancestors = [];
      for (let node = parent, depth = 0; node && depth < 6; node = node.parentElement, depth++) {
        ancestors.push({ tag: node.tagName.toLowerCase(),
          classes: [...node.classList].filter(name => /^[a-zA-Z0-9_-]{1,48}$/.test(name)).slice(0, 4),
          dataAttributes: [...node.attributes].map(attribute => attribute.name)
            .filter(name => /^data-[a-z0-9_-]{1,32}$/.test(name)).sort().slice(0, 8) });
      }
      replyBodies.push({ kind: value.type, ancestors });
      break;
    }
  }
  const structure = { bodies: replyBodies,
    copies: buttons.slice(0, 1).map(button => ({ kind: 'response_copy', ancestors: ancestorsOf(button) })),
    articleCount: document.querySelectorAll('article').length,
    articleUsers: document.querySelectorAll('article[data-turn="user"]').length,
    articleAssistants: document.querySelectorAll('article[data-turn="assistant"]').length,
    markdownBodies: document.querySelectorAll('.markdown').length,
    preservedUserBodies: document.querySelectorAll('.whitespace-pre-wrap').length };
  // Always emit complete JSON, reducing only diagnostic ancestry if necessary.
  let serialized = JSON.stringify(structure);
  while (serialized.length > 8192) {
    const longest = [...structure.copies, ...structure.bodies].sort((a, b) => b.ancestors.length - a.ancestors.length)[0];
    if (!longest?.ancestors.length) return '';
    longest.ancestors.pop();
    serialized = JSON.stringify(structure);
  }
  return serialized;
}
function chatGPTAlertAsideLoadFailed(retry, main, visible) {
  const alert = retry.closest('aside');
  if (!alert || alert.getAttribute('role') !== 'alert' || !main || alert.closest('main') !== main
    || !visible(alert) || !visible(retry) || retry.disabled || retry.getAttribute('aria-disabled') === 'true'
    || alert.parentElement?.closest('aside')) return false;
  const protectedContent = '[data-message-author-role], [data-markdown-text-style], article[data-turn], [data-user-message-bubble], .markdown, pre, code, #prompt-textarea, [contenteditable], textarea, [role="menu"], [role="menubar"], [role="navigation"], [role="complementary"], nav';
  if (alert.closest(protectedContent) || alert.querySelector(protectedContent)) return false;
  const controlRoles = new Set(['button', 'checkbox', 'combobox', 'grid', 'gridcell', 'link', 'listbox',
    'menu', 'menubar', 'menuitem', 'menuitemcheckbox', 'menuitemradio', 'option', 'radio', 'radiogroup',
    'scrollbar', 'searchbox', 'slider', 'spinbutton', 'switch', 'tab', 'tablist', 'textbox', 'toolbar',
    'tree', 'treegrid', 'treeitem', 'navigation', 'complementary']);
  const controlTags = new Set(['BUTTON', 'INPUT', 'SELECT', 'TEXTAREA', 'SUMMARY', 'DETAILS', 'AUDIO', 'VIDEO', 'IFRAME', 'OBJECT', 'EMBED']);
  let ancestors = 0;
  for (let node = alert; node; node = node.parentElement) {
    if (++ancestors > 64 || (node.getAttribute('role') || '').trim().split(/\s+/).some(role => controlRoles.has(role))
      || controlTags.has(node.tagName) || node.getAttribute('contenteditable') !== null
      || (['A', 'AREA'].includes(node.tagName) && node.getAttribute('href') !== null)
      || (node.tagName === 'LABEL' && node.getAttribute('for') !== null)) return false;
  }
  // This is one finite semantic error widget, not a broad ancestor text search.
  // Visit all nodes, including hidden/empty branches, before accepting its label.
  const inertTags = new Set(['DIV', 'SPAN', 'P', 'STRONG', 'EM', 'B', 'I', 'SMALL']);
  const stack = [{ node: alert, depth: 0, inRetry: false }];
  let visited = 0, errorText = '', retryText = '';
  while (stack.length) {
    const { node, depth, inRetry } = stack.pop();
    if (++visited > 128 || depth > 16) return false;
    if (node.nodeType === 8) continue;
    if (node.nodeType === 3) {
      const text = node.textContent || '';
      if (text.length > 128 || text.trim() && !visible(node.parentElement)) return false;
      if (inRetry) retryText += text; else errorText += text;
      if (errorText.length > 128 || retryText.length > 128) return false;
      continue;
    }
    if (node.nodeType !== 1 || node !== alert && node !== retry && !inertTags.has(node.tagName)
      || node.getAttribute('contenteditable') !== null || node !== retry && node.getAttribute('tabindex') !== null) return false;
    const role = node.getAttribute('role');
    if (node !== alert && role !== null && ![node === retry ? 'button' : 'none', 'presentation'].includes(role)) return false;
    const children = [...node.childNodes];
    if (children.length > 128 || stack.length + children.length > 128) return false;
    for (let index = children.length - 1; index >= 0; index--)
      stack.push({ node: children[index], depth: depth + 1, inRetry: inRetry || node === retry });
  }
  return errorText.replace(/\s+/g, ' ').trim() === 'Load failed'
    && retryText.replace(/\s+/g, ' ').trim() === 'Retry';
}
// One invocation only; DOM references never enter the diagnostic projection.
let chatGPTInlineRendererState = null;
function chatGPTInlineRendererLoadFailed(visible) {
  const report = { reason: 'not_evaluated', subject: 'none', visitedNodeCount: 0,
    rawKnownLabel: null, trimmedKnownLabel: null, guardBodyIsExtractedAnswer: null,
    bodyIsRoot: null, knownScopedCopyOutsideDIL: null, rejectedDisplayContents: null };
  const state = { report, root: null, body: null, dil: null, portal: null };
  chatGPTInlineRendererState = state;
  const subject = node => {
    if (!node) return 'none';
    if (node === state.body) return 'body';
    if (node === state.root) return 'root';
    if (node.nodeType === 3) return 'text_leaf';
    try {
      const names = [];
      for (const name of node.classList || []) {
        if (names.length >= 16 || name.length > 64) return 'other';
        names.push(name);
      }
      const has = prefix => names.some(name => name.startsWith(prefix) && /^[A-Za-z0-9_-]{1,48}$/.test(name.slice(prefix.length)));
      if (has('DilRenderer-') && has('DilResponseRoot-')) return 'dil_pair';
      if (has('PortalBoundary-') && has('Renderer-')) return 'portal_pair';
    } catch { /* Diagnostic classification cannot change the original result. */ }
    return 'other';
  };
  const finish = (matched, reason, node = null) => {
    report.reason = reason; report.subject = subject(node);
    if (['root_not_visible', 'body_not_visible', 'node_not_visible', 'text_not_visible'].includes(reason)) {
      try {
        const style = getComputedStyle(node);
        if (typeof style.display === 'string') report.rejectedDisplayContents = style.display === 'contents';
      } catch { /* Unknown layout remains unknown. */ }
    }
    return matched;
  };
  // These finite facts explain the first decline. Only the exact visible
  // component/label conjunction below can establish this abort-only status.
  const root = chatGPTMessageRoots('assistant').at(-1); state.root = root || null;
  if (!root) return finish(false, 'root_missing');
  if (!visible(root)) return finish(false, 'root_not_visible', root);
  const foreignMessage = node => {
    const author = node.getAttribute('data-message-author-role'), turn = node.getAttribute('data-turn');
    const style = node.getAttribute('data-markdown-text-style');
    return author !== null && author !== 'assistant' || turn !== null && turn !== 'assistant'
      || style !== null && style !== 'assistant-message';
  };
  let inConversation = false;
  for (let node = root, depth = 0; node; node = node.parentElement) {
    if (++depth > 64) return finish(false, 'ancestor_budget', node);
    if (['PRE', 'CODE', 'BLOCKQUOTE', 'NAV', 'ASIDE', 'TEXTAREA'].includes(node.tagName)
      || ['menu', 'dialog'].includes(node.getAttribute('role')) || node.getAttribute('contenteditable') !== null
      || node.getAttribute('id') === 'prompt-textarea' || node.getAttribute('data-user-message-bubble') !== null)
      return finish(false, 'ancestor_excluded', node);
    if (foreignMessage(node)) return finish(false, 'ancestor_foreign_message', node);
    if (node.tagName === 'MAIN') { inConversation = true; break; }
  }
  if (!inConversation) return finish(false, 'conversation_boundary_missing', root);
  const body = root.getAttribute('data-markdown-text-style') === 'assistant-message' ? root
    : root.querySelector('[data-markdown-text-style="assistant-message"]') || root.querySelector('.markdown')
      || root.querySelector('[data-message-author-role="assistant"]')
      || (root.getAttribute('data-message-author-role') === 'assistant' ? root : null);
  state.body = body || null; report.bodyIsRoot = body ? body === root : null;
  if (!body) return finish(false, 'body_missing');
  if (!visible(body)) return finish(false, 'body_not_visible', body);
  if (!root.contains(body)) return finish(false, 'body_outside_root', body);
  for (let node = body, depth = 0; node; node = node.parentElement) {
    if (++depth > 16) return finish(false, 'body_ancestor_budget', node);
    if (['PRE', 'CODE', 'BLOCKQUOTE'].includes(node.tagName) || node.classList.contains('markdown'))
      return finish(false, 'body_quote_or_markdown', node);
    if (foreignMessage(node)) return finish(false, 'body_foreign_message', node);
    if (node === root) break;
  }
  const pairs = { dil: [], portal: [] }, stack = [{ node: body, depth: 0 }];
  let visited = 0, textParent = null;
  while (stack.length) {
    const { node, depth, emptyOnly = false } = stack.pop();
    report.visitedNodeCount = Math.min(++visited, 65);
    if (visited > 64) return finish(false, 'node_budget', node);
    if (depth > 8) return finish(false, 'tree_depth', node);
    if (node.nodeType === 8) {
      if (emptyOnly && (node.textContent || '') !== '') return finish(false, 'node_not_visible', node.parentElement);
      continue;
    }
    if (node.nodeType === 3) {
      const text = node.textContent || '';
      // A hidden decoration is exempt only after its entire bounded subtree
      // proves empty. Even whitespace or a hidden quoted label is unknown.
      if (emptyOnly) {
        if (text !== '') return finish(false, 'node_not_visible', node.parentElement);
        continue;
      }
      if (text.length > 128) {
        if (report.rawKnownLabel === null) report.rawKnownLabel = false;
        return finish(false, 'text_budget', node);
      }
      if (text.trim()) {
        // These flags describe the first examined nonempty leaf, not a scan
        // of arbitrary response text. Unexamined values remain null.
        if (report.rawKnownLabel === null) {
          report.rawKnownLabel = text === 'This response couldn’t load';
          report.trimmedKnownLabel = text.trim() === 'This response couldn’t load';
        }
        if (textParent) return finish(false, 'multiple_text_leaves', node);
        if (text !== 'This response couldn’t load') return finish(false, 'raw_label_differs', node);
        if (!visible(node.parentElement)) return finish(false, 'text_not_visible', node.parentElement);
        textParent = node.parentElement;
      }
      continue;
    }
    if (node.nodeType !== 1) return finish(false, 'non_element', node);
    if (node.tagName !== 'DIV') return finish(false, 'non_div_element', node);
    const nodeVisible = visible(node), emptySubtree = emptyOnly || !nodeVisible;
    if (emptySubtree) {
      // Missing layout boxes do not prove that descendants are empty.
      // Inspect every child under the original shared limits, and refuse
      // display:contents or generated CSS text rather than skipping either.
      let display;
      try { display = getComputedStyle(node).display; } catch { return finish(false, 'node_not_visible', node); }
      if (!node.isConnected || typeof display !== 'string' || display === 'contents')
        return finish(false, 'node_not_visible', node);
      for (const pseudo of ['::before', '::after']) {
        let content;
        try { content = getComputedStyle(node, pseudo).content; } catch { return finish(false, 'node_not_visible', node); }
        if (!['none', 'normal', '""', "''"].includes(content)) return finish(false, 'node_not_visible', node);
      }
      // This abort-only check never interprets DIV annotations as response,
      // ownership or action authority. Unknown metadata cannot hide its error.
    }
    if (node.getAttribute('contenteditable') !== null) return finish(false, 'interactive_metadata', node);
    if (node.classList.contains('markdown')) return finish(false, 'markdown_content', node);
    if (node !== body && (node.getAttribute('data-markdown-text-style') !== null
      || node.getAttribute('data-message-author-role') !== null || node.getAttribute('data-turn') !== null
      || node.getAttribute('data-user-message-bubble') !== null))
      return finish(false, 'nested_message', node);
    const classes = [];
    for (const name of node.classList) {
      if (classes.length >= 16 || name.length > 64) return finish(false, 'class_budget', node);
      classes.push(name);
    }
    const has = prefix => classes.some(name => name.startsWith(prefix) && /^[A-Za-z0-9_-]{1,48}$/.test(name.slice(prefix.length)));
    if (emptySubtree && classes.some(name => ['DilRenderer-', 'DilResponseRoot-', 'PortalBoundary-', 'Renderer-']
      .some(prefix => name.startsWith(prefix)))) return finish(false, 'node_not_visible', node);
    if (classes.some(name => name.startsWith('DilRenderer-') || name.startsWith('DilResponseRoot-'))) {
      if (!has('DilRenderer-') || !has('DilResponseRoot-')) return finish(false, 'dil_pair_incomplete', node);
      if (pairs.dil.length) { state.dil = null; return finish(false, 'dil_pair_multiple', node); }
      pairs.dil.push(node); state.dil = node;
    }
    if (classes.some(name => name.startsWith('PortalBoundary-') || name.startsWith('Renderer-'))) {
      if (!has('PortalBoundary-') || !has('Renderer-')) return finish(false, 'portal_pair_incomplete', node);
      if (pairs.portal.length) { state.portal = null; return finish(false, 'portal_pair_multiple', node); }
      pairs.portal.push(node); state.portal = node;
    }
    const children = node.childNodes;
    if (children.length > 32 || stack.length + children.length > 64) return finish(false, 'children_budget', node);
    for (let index = children.length - 1; index >= 0; index--)
      stack.push({ node: children[index], depth: depth + 1, emptyOnly: emptySubtree });
  }
  const dil = pairs.dil[0], portal = pairs.portal[0];
  if (textParent) for (const _ of textParent.classList) return finish(false, 'leaf_classed', textParent);
  if (pairs.dil.length !== 1 || pairs.portal.length !== 1) return finish(false, 'components_missing', body);
  if (!textParent) return finish(false, 'label_missing', body);
  if (dil.parentElement !== portal) return finish(false, 'portal_not_direct_parent', dil);
  if (textParent.parentElement !== dil) return finish(false, 'leaf_not_direct_child', textParent);
  if (textParent.childElementCount !== 0) return finish(false, 'leaf_has_elements', textParent);
  if (dil.childElementCount !== 1) return finish(false, 'dil_has_other_children', dil);
  if (!body.contains(portal) || !portal.contains(dil)) return finish(false, 'component_scope_changed', body);
  return finish(true, 'matched', textParent);
}
function chatGPTInlineRendererGuardStructure(answer, enabledScopedCopies) {
  const state = chatGPTInlineRendererState;
  if (!state) return null;
  const sameBody = state.body ? state.body === answer : null;
  const knownDIL = sameBody === true && state.dil && state.portal && state.dil.parentElement === state.portal
    && state.body.contains(state.portal) && state.portal.contains(state.dil);
  return { ...state.report, guardBodyIsExtractedAnswer: sameBody,
    knownScopedCopyOutsideDIL: knownDIL ? enabledScopedCopies.some(copy => !state.dil.contains(copy)) : null };
}
function chatGPTResponseLoadFailed(visible) {
  return chatGPTResponseFailureKind(visible) !== null;
}
function chatGPTResponseFailureKind(visible) {
  if (chatGPTInlineRendererLoadFailed(visible)) return 'renderer';
  // Abort-only website error evidence from this admitted read. A single small
  // direct widget can use plain text or nested labels, including in a dialog.
  // Never widen the search to main or another ancestor, accept an answer, or Retry.
  const protectedContent = '[data-message-author-role], [data-markdown-text-style], article[data-turn], [data-user-message-bubble], .markdown, pre, code, #prompt-textarea, [contenteditable], textarea, [role="menu"], [role="menubar"], [role="navigation"], [role="complementary"], nav, aside';
  const retries = [...document.querySelectorAll('main button')].filter(node => visible(node)
    && (node.getAttribute('aria-label') || node.innerText || '').trim() === 'Retry');
  if (retries.length !== 1) return null;
  const retry = retries[0], region = retry.parentElement, main = retry.closest('main');
  if (chatGPTAlertAsideLoadFailed(retry, main, visible)) return 'load';
  if (retry.disabled || retry.getAttribute('aria-disabled') === 'true' || retry.closest(protectedContent)
    || !region || !main || region === main || !visible(region)
    || ['MAIN', 'BODY', 'HTML'].includes(region.tagName) || region.closest('main') !== main
    || region.childElementCount > 4 || region.querySelectorAll('*').length > 128
    || region.querySelector(protectedContent + ', input, select, a[href], [role="dialog"], dialog')) return null;
  const buttons = [...region.querySelectorAll('button')].filter(visible);
  if (buttons.length !== 1 || buttons[0] !== retry) return null;
  const interactiveRoles = new Set(['button', 'checkbox', 'combobox', 'grid', 'gridcell', 'link', 'listbox',
    'menu', 'menubar', 'menuitem', 'menuitemcheckbox', 'menuitemradio', 'option', 'radio', 'radiogroup',
    'scrollbar', 'searchbox', 'slider', 'spinbutton', 'switch', 'tab', 'tablist', 'textbox', 'toolbar',
    'tree', 'treegrid', 'treeitem', 'navigation', 'complementary']);
  const nonLabelControl = (node, labelBranch = true) => (node.getAttribute('role') || '').trim().split(/\s+/).some(role => interactiveRoles.has(role))
    || (labelBranch && node.getAttribute('tabindex') !== null) || node.getAttribute('contenteditable') !== null
    || ['BUTTON', 'INPUT', 'SELECT', 'TEXTAREA', 'SUMMARY', 'DETAILS', 'AUDIO', 'VIDEO', 'IFRAME', 'OBJECT', 'EMBED'].includes(node.tagName)
    || (['A', 'AREA'].includes(node.tagName) && node.getAttribute('href') !== null)
    || (node.tagName === 'LABEL' && node.getAttribute('for') !== null);
  for (let ancestor = region; ancestor; ancestor = ancestor.parentElement) {
    if (nonLabelControl(ancestor, false)) return null;
    if (ancestor === main) break;
  }
  let knownLabels = 0;
  for (const node of region.childNodes) {
    if (node === retry || node.nodeType === 8) continue;
    if (node.nodeType !== 1 && node.nodeType !== 3) return null;
    if (node.nodeType === 1 && !visible(node)) continue;
    if (node.nodeType === 1 && [node, ...node.querySelectorAll('*')].some(child => nonLabelControl(child))) return null;
    if (node.nodeType === 1 && [...node.querySelectorAll('*')].some(child => !visible(child) && (child.textContent || '').trim())) return null;
    const text = node.textContent || '';
    if (text.length > 128) return null;
    const label = text.replace(/\s+/g, ' ').trim();
    if (!label) continue;
    if (label !== 'Load failed') return null;
    knownLabels += 1;
  }
  return knownLabels === 1 ? 'load' : null;
}
// Diagnostic relationship facts only. This never classifies a response as failed,
// changes readiness/ownership, clicks Retry or supplies completion evidence.
function chatGPTResponseNoticeDiagnostic(visible) {
  const contentSelector = '[data-message-author-role], [data-markdown-text-style], article[data-turn], [data-user-message-bubble], .markdown, pre, code, #prompt-textarea, [contenteditable="true"], textarea';
  const contentExcluded = node => !!node.closest(contentSelector);
  const labelExcluded = node => contentExcluded(node) || !!node.closest('[role="menu"], nav, aside')
    || !!node.querySelector(contentSelector + ', [role="menu"], nav, aside');
  const excludedAncestor = node => {
    // An inner dialog cannot hide any enclosing navigation/menu boundary.
    const blocked = node.closest('[role="menu"], nav, aside');
    if (blocked) return blocked.getAttribute('role') === 'menu' ? 'menu' : blocked.tagName === 'NAV' ? 'nav' : 'aside';
    return node.closest('[role="dialog"]') ? 'dialog' : 'none';
  };
  const smallWidget = (region, retry, main) => !!region && region !== main
    && !['MAIN', 'BODY', 'HTML'].includes(region.tagName) && region.childElementCount <= 4
    && region.closest('main') === main && visible(region)
    && !region.querySelector(contentSelector + ', input, select, [role="menu"], nav, aside')
    && [...region.querySelectorAll('button')].filter(visible).length === 1
    && [...region.querySelectorAll('button')].filter(visible)[0] === retry;
  const retries = [...document.querySelectorAll('main button')].filter(node => visible(node)
    && (node.getAttribute('aria-label') || node.innerText || '').trim() === 'Retry').slice(0, 10_001);
  const observations = retries.slice(0, 2).map(retry => {
    const excluded = contentExcluded(retry), ancestor = excludedAncestor(retry), main = retry.closest('main');
    const base = { excludedAncestor: ancestor, contentExcluded: excluded,
      retryEnabled: !retry.disabled && retry.getAttribute('aria-disabled') !== 'true',
      noticeRole: 'none', pairing: 'none', sameWidget: false,
      knownError: 'none', labelStructure: 'none', labelScanTruncated: false };
    // Payloads and navigation/menu controls cannot become provider-status facts.
    // Dialog ancestry is observed only; it does not relax response error policy.
    if (excluded || ['menu', 'nav', 'aside'].includes(ancestor) || !main) return base;
    let notice = retry.closest('[role="alert"], [role="status"]');
    if (notice && (!visible(notice) || contentExcluded(notice) || notice.closest('main') !== main)) notice = null;
    if (notice) {
      if (notice === main) return base;
      // Semantic status ancestry alone does not bind two unrelated branches.
      if (retry.parentElement !== notice || !smallWidget(notice, retry, main)
        || notice.querySelector('[role="alert"], [role="status"]')) return { ...base, pairing: 'ambiguous' };
      base.pairing = 'ancestor';
    } else {
      const parent = retry.parentElement;
      if (!smallWidget(parent, retry, main)) return base;
      const notices = [...parent.querySelectorAll('[role="alert"], [role="status"]')]
        .filter(node => node.parentElement === parent && visible(node) && !contentExcluded(node));
      if (notices.length > 1) return { ...base, pairing: 'ambiguous' };
      if (notices.length !== 1) return base;
      notice = notices[0]; base.pairing = 'shared_parent';
    }
    const candidates = [notice, ...notice.querySelectorAll('span, p, div')];
    const scanned = candidates.slice(0, 128);
    const matches = scanned.filter(node => visible(node) && !labelExcluded(node)
      && (node.textContent || '').length <= 128 && (node.textContent || '').replace(/\s+/g, ' ').trim() === 'Load failed');
    const physical = matches.filter(node => !matches.some(other => other !== node && node.contains(other)));
    const truncated = candidates.length > 128;
    return { ...base, noticeRole: notice.getAttribute('role'), sameWidget: true,
      knownError: !truncated && physical.length ? 'load_failed' : 'unknown',
      labelStructure: truncated || !physical.length ? 'none' : physical.length > 1 ? 'multiple'
        : physical[0].childElementCount ? 'nested' : 'leaf', labelScanTruncated: truncated };
  });
  return { kind: 'chatgpt_response_notice_v1', retryCount: Math.min(10_000, retries.length),
    observationsTruncated: retries.length > 2, observations };
}
function chatGPTResourceTimingDiagnostic(phase) {
  // Resource entries are observations of ended fetches, not upload sizes or
  // dispatch/acceptance proof. Missing entries remain explicitly inconclusive.
  try {
    const claim = globalThis.__computaChatResourceTimingClaim;
    if (!claim || claim.document !== document || claim.owner !== input.ownerToken
      || globalThis.__computaModelOwner !== input.ownerToken
      || claim.userCount !== globalThis.__computaModelLastSubmissionCount
      || !Number.isInteger(claim.sequence) || claim.sequence !== claim.userCount + 1
      || claim.sequence < 1 || claim.sequence > 10_000) return null;
    const scripts = phase === 'failure' ? { count: 0, unknownStatusCount: 0, httpFailureCount: 0,
      failuresTruncated: false, failures: [] } : null;
    const result = { kind: scripts ? 'chatgpt_resource_timing_v3' : 'chatgpt_resource_timing_v2', phase, sequence: claim.sequence,
      available: false, sendMarkAvailable: false, scanTruncated: false, scannedCount: 0,
      conversationCount: 0, preparationCount: 0, observations: [], observationsTruncated: false,
      absenceInconclusive: true, ...(scripts ? { scriptResources: scripts } : {}) };
    const timing = window.performance;
    if (!timing || typeof timing.now !== 'function' || typeof timing.getEntriesByType !== 'function') return result;
    const now = timing.now();
    if (!Number.isFinite(now) || now < 0) return result;
    result.available = true;
    if (!Number.isFinite(claim.mark) || claim.mark < 0 || claim.mark > now) return result;
    result.sendMarkAvailable = true;
    const entries = timing.getEntriesByType('resource');
    if (!Array.isArray(entries)) { result.available = false; return result; }
    result.scanTruncated = entries.length > 256;
    const scanned = entries.slice(-256); result.scannedCount = scanned.length;
    const byteCount = value => typeof value === 'number' && Number.isInteger(value) && value >= 0 && value <= 2_147_483_647;
    for (const entry of scanned) {
      if (!entry || typeof entry.name !== 'string' || entry.name.length > 2_048
        || !Number.isFinite(entry.startTime) || entry.startTime < claim.mark || entry.startTime > now
        || !Number.isFinite(entry.responseEnd) || entry.responseEnd <= 0
        || entry.responseEnd < entry.startTime || entry.responseEnd > now
        || !Number.isFinite(entry.duration) || entry.duration < 0 || entry.duration > 3_600_000
        || entry.startTime - claim.mark > 3_600_000
        || !byteCount(entry.transferSize) || !byteCount(entry.encodedBodySize) || !byteCount(entry.decodedBodySize)) continue;
      let endpoint, asset = null;
      try {
        const url = new URL(entry.name);
        if (url.origin !== 'https://chatgpt.com' || url.username || url.password) continue;
        endpoint = url.pathname === '/backend-api/f/conversation' ? 'conversation'
          : url.pathname === '/backend-api/f/conversation/prepare' ? 'preparation' : null;
        // A public chunk basename is the only retained resource identifier.
        // Reject aliases, queries and fragments instead of normalizing them.
        // Current renderer chunks live under async/ and modulepreload entries
        // use the link initiator. Neither observation proves module execution.
        if (scripts && ['script', 'link'].includes(entry.initiatorType) && entry.name === url.origin + url.pathname) {
          asset = /^\/cdn\/assets\/(?:async\/)?([0-9]{1,6}\.[0-9a-f]{10}\.js)$/.exec(url.pathname)?.[1] || null;
        }
      } catch { continue; }
      if (asset) {
        const status = entry.responseStatus;
        if (status !== undefined && (typeof status !== 'number' || !Number.isInteger(status)
          || (status !== 0 && (status < 100 || status > 599)))) continue;
        scripts.count++;
        if (status === undefined || status === 0) scripts.unknownStatusCount++;
        else if (status >= 400) {
          scripts.httpFailureCount++;
          scripts.failures.push({ asset, responseStatus: status,
            startOffsetMs: Math.floor(entry.startTime - claim.mark), durationMs: Math.floor(entry.duration) });
          if (scripts.failures.length > 2) scripts.failures.shift();
          scripts.failuresTruncated = scripts.httpFailureCount > 2;
        }
        // Zero transfer/body bytes can mean cache or unavailable metadata.
        // Only a positive HTTP error status contributes failure evidence.
        continue;
      }
      if (!endpoint) continue;
      const responseStatusAvailable = typeof entry.responseStatus === 'number';
      if (responseStatusAvailable && (!Number.isInteger(entry.responseStatus) || entry.responseStatus < 0 || entry.responseStatus > 599)) continue;
      // Public Resource Timing values may be absent or zero when unavailable.
      // Keep unknown distinct from zero and never infer headers from duration.
      const offset = value => typeof value === 'number' && Number.isFinite(value) && value > 0
        && value >= entry.startTime && value <= entry.responseEnd && value - claim.mark <= 3_600_000
        ? Math.floor(value - claim.mark) : null;
      let requestStartOffsetMs = offset(entry.requestStart), responseStartOffsetMs = offset(entry.responseStart);
      if (requestStartOffsetMs !== null && responseStartOffsetMs !== null && entry.requestStart > entry.responseStart) {
        requestStartOffsetMs = null; responseStartOffsetMs = null;
      }
      const responseEndOffsetMs = offset(entry.responseEnd);
      if (endpoint === 'conversation') result.conversationCount++; else result.preparationCount++;
      result.observations.push({ endpoint,
        initiator: ['fetch', 'xmlhttprequest'].includes(entry.initiatorType) ? entry.initiatorType : 'other',
        startOffsetMs: Math.floor(entry.startTime - claim.mark), durationMs: Math.floor(entry.duration),
        requestStartOffsetMs, responseStartOffsetMs, responseEndOffsetMs,
        transferBytes: entry.transferSize, encodedBodyBytes: entry.encodedBodySize, decodedBodyBytes: entry.decodedBodySize,
        responseStatusAvailable, responseStatus: responseStatusAvailable ? entry.responseStatus : null });
    }
    result.observationsTruncated = result.observations.length > 4;
    result.observations = result.observations.slice(-4);
    return result;
  } catch { return null; }
}
function chatGPTFailedPageDiagnostic() {
  // A deadline observation is deliberately independent of model menus,
  // first-message hashing and response extraction. It reads only this owned
  // document and never grants readiness, completion or cleanup authority.
  const visible = node => !!node && node.isConnected && node.getClientRects().length > 0
    && getComputedStyle(node).visibility !== 'hidden' && !node.closest('[inert], [aria-hidden="true"]');
  const enabled = node => visible(node) && !node.disabled && node.getAttribute('aria-disabled') !== 'true';
  const nodes = selector => [...document.querySelectorAll(selector)].slice(0, 10_001);
  const roots = selector => {
    const found = nodes(selector).filter(node => node.isConnected);
    const physical = found.filter(node => !found.some(other => other !== node && other.contains(node)));
    return { connected: Math.min(10_000, physical.length), visible: Math.min(10_000, physical.filter(visible).length) };
  };
  const content = node => !!node.closest('[data-message-author-role], [data-markdown-text-style], article[data-turn], [data-user-message-bubble], .markdown, pre, code, #prompt-textarea, [contenteditable="true"], textarea, [role="menu"], [role="dialog"], nav, aside');
  const notices = role => nodes(`main [role="${role}"]`).filter(node => visible(node) && !content(node))
    .filter((node, _, found) => !found.some(other => other !== node && other.contains(node)));
  const alertNodes = notices('alert'), statusNodes = notices('status');
  const lengths = found => found.slice(0, 8).map(node => Math.min(220_001, (node.textContent || '').length));
  const composer = nodes(websiteChatEditorSelectors().join(', ')).find(visible);
  const stop = nodes('button[data-testid="stop-button"], button[aria-label="Stop streaming"], button[aria-label="Stop generating"], button[aria-label="Stop"]').find(visible);
  const retries = nodes('main button').filter(node => visible(node)
    && (node.getAttribute('aria-label') || node.innerText || '').trim() === 'Retry');
  const answers = chatGPTMessageRoots('assistant').filter(visible);
  const answer = answers.at(-1);
  const copyScope = chatGPTAnswerCopyScope(answer, answers, chatGPTMessageRoots('user'), visible, enabled);
  const copyPresent = copyScope.copies.length > 0, copyEnabled = copyScope.enabledCopies.length > 0;
  const signIn = !composer && nodes('a, button').some(node => visible(node) && !content(node)
    && /^(?:Log in|Sign in)(?:\s|$)/i.test((node.getAttribute('aria-label') || node.innerText || '').trim()));
  const loadFailed = chatGPTResponseLoadFailed(visible);
  const path = new URL(document.URL).pathname;
  const route = /^\/$/.test(path) ? 'root'
    : /^\/c\/local-chatgpt(?:%3[Aa]|:)[A-Za-z0-9-]+\/?$/.test(path) ? 'local_conversation'
    : /^\/c\/[A-Za-z0-9-]+\/?$/.test(path) ? 'server_conversation' : 'other';
  const temporaryRendered = chatGPTRenderedTemporary(), productProof = globalThis.__computaChatProductMode;
  // Project an already-acknowledged proof without acknowledging a transition
  // or invalidating a latch. Ordinary inference/cleanup still validate it.
  const temporaryVerified = temporaryRendered && route !== 'other'
    && productProof?.owner === input.ownerToken && productProof?.document === document
    && productProof.temporaryRequested === true && productProof.temporaryAcknowledged === true
    && !productProof.invalidated && !chatGPTProductModeState().contradictory;
  const size = globalThis.__computaChatSubmissionSize;
  const sizeCurrent = size?.document === document && size.owner === input.ownerToken
    && size.userCount === globalThis.__computaModelLastSubmissionCount
    && Number.isInteger(size.utf16Count) && size.utf16Count >= 0 && size.utf16Count <= 180_200
    && Number.isInteger(size.utf8Count) && size.utf8Count >= size.utf16Count
    && size.utf8Count <= 720_800 && size.utf8Count <= 3 * size.utf16Count;
  return { kind: 'chatgpt_failed_page_v1', route,
    outboundUTF16Count: sizeCurrent ? size.utf16Count : null,
    outboundUTF8Count: sizeCurrent ? size.utf8Count : null,
    responseNoticeDiagnostic: chatGPTResponseNoticeDiagnostic(visible),
    errorCategory: loadFailed ? 'load_failed' : signIn ? 'sign_in_required'
      : alertNodes.length || statusNodes.length ? 'unrecognized_notice' : 'none',
    modernUsers: roots('[data-markdown-text-style="user-message"]'),
    legacyUsers: roots('[data-message-author-role="user"], article[data-turn="user"], [data-user-message-bubble]'),
    modernAssistants: roots('[data-markdown-text-style="assistant-message"]'),
    legacyAssistants: roots('[data-message-author-role="assistant"], article[data-turn="assistant"]'),
    stopPresent: !!stop, composerPresent: !!composer, composerEnabled: enabled(composer), copyPresent, copyEnabled,
    retryPresent: retries.length > 0,
    retryInsideUserMessage: retries.some(node => !!node.closest('[data-message-author-role="user"], [data-markdown-text-style="user-message"], article[data-turn="user"], [data-user-message-bubble]')),
    retryInsideAssistantMessage: retries.some(node => !!node.closest('[data-message-author-role="assistant"], [data-markdown-text-style="assistant-message"], article[data-turn="assistant"], .markdown')),
    retryInsideCodeOrEditor: retries.some(node => !!node.closest('pre, code, #prompt-textarea, [contenteditable="true"], textarea')),
    retryInsideMenuOrNavigation: retries.some(node => !!node.closest('[role="menu"], [role="dialog"], nav, aside')),
    retryOutsideExcludedContent: retries.some(node => !content(node)),
    temporaryRendered, temporaryVerified,
    alertCount: Math.min(10_000, alertNodes.length), statusCount: Math.min(10_000, statusNodes.length),
    alertTextLengths: lengths(alertNodes), statusTextLengths: lengths(statusNodes),
    noticesTruncated: alertNodes.length > 8 || statusNodes.length > 8 };
}
function chatGPTFreshInstantInsert(request) {
  const state = globalThis.__computaChatSubmissionState, pending = state?.pending;
  return request.prepareFirstInstantInInsert === true && request.action === 'insert'
    && request.expectedModelChoice?.key === 'chat/latest/instant'
    && request.submissionSequence === 1 && request.submissionMarker === request.expectedFirstUserMarker
    && Array.isArray(request.expectedUserCounts) && request.expectedUserCounts.length === 1 && request.expectedUserCounts[0] === 0
    && Array.isArray(request.expectedSubmissionProofs) && request.expectedSubmissionProofs.length === 0
    && request.expectedFirstUserFingerprint == null && request.expectedConversation == null
    && window === window.top && location.origin === 'https://chatgpt.com'
    && document.URL === request.expectedURL && new URL(document.URL).pathname === '/'
    && globalThis.__computaModelOwner === request.ownerToken
    && websiteChatInvocationLease != null && globalThis.__computaChatActiveInvocation === websiteChatInvocationLease
    && globalThis.__computaModelFirstSubmitted !== true && !globalThis.__computaModelFirstProof
    && chatGPTMessageRoots('user').length === 0 && chatGPTMessageRoots('assistant').length === 0
    && state && chatGPTSubmissionContext(state) && state.lastVerified == null
    && pending?.sequence === 1 && pending.marker === request.submissionMarker && pending.phase === 'prepared'
    && pending.root === null && pending.body === null && !pending.expansionAttempted
    && pending.canonical === chatGPTSubmissionCanonical(request.prompt);
}
function chatGPTFirstInstantReadinessFinalGuard(request) {
  // Reuse the existing fresh prepared-submission predicate without performing
  // insertion. Readiness is read-only and its unchanged final guard still
  // proves the current full model before any observation can be admitted.
  return request.firstInstantReadinessFinalGuardOnly === true && request.action === 'sendReady'
    && request.prepareFirstInstantInInsert !== true && request.deferModelVerification !== true
    && chatGPTFreshInstantInsert({ ...request, action: 'insert', prepareFirstInstantInInsert: true });
}
let chatGPTFirstChatReadinessSnapshot = null;
function chatGPTFirstChatReadinessFinalGuard(request) {
  // The other current Chat powers share only this read-only duplicate-proof
  // consolidation. Instant insertion and prepared-verification grants stay separate.
  const state = globalThis.__computaChatSubmissionState, pending = state?.pending;
  return request.firstChatReadinessFinalGuardOnly === true && request.action === 'sendReady'
    && request.firstInstantReadinessFinalGuardOnly !== true
    && request.prepareFirstInstantInInsert !== true && request.deferModelVerification !== true
    && websiteModelChoiceValid(request.expectedModelChoice)
    && [['chat/latest/medium', 'Medium'], ['chat/latest/high', 'High'],
      ['chat/latest/extra-high', 'Extra High'], ['chat/latest/pro', 'Pro']]
      .some(([key, label]) => request.expectedModelChoice.key === key && request.expectedModelChoice.label === label)
    && request.submissionSequence === 1 && request.submissionMarker === request.expectedFirstUserMarker
    && Array.isArray(request.expectedUserCounts) && request.expectedUserCounts.length === 1 && request.expectedUserCounts[0] === 0
    && Array.isArray(request.expectedSubmissionProofs) && request.expectedSubmissionProofs.length === 0
    && request.expectedFirstUserFingerprint == null && request.expectedConversation == null
    && window === window.top && location.origin === 'https://chatgpt.com'
    && document.URL === request.expectedURL && new URL(document.URL).pathname === '/'
    && globalThis.__computaModelOwner === request.ownerToken
    && websiteChatInvocationLease != null && globalThis.__computaChatActiveInvocation === websiteChatInvocationLease
    && globalThis.__computaModelFirstSubmitted !== true && !globalThis.__computaModelFirstProof
    && chatGPTMessageRoots('user').length === 0 && chatGPTMessageRoots('assistant').length === 0
    && state && chatGPTSubmissionContext(state) && state.lastVerified == null
    && pending?.sequence === 1 && pending.marker === request.submissionMarker && pending.phase === 'prepared'
    && pending.root === null && pending.body === null && !pending.expansionAttempted
    && pending.canonical === chatGPTSubmissionCanonical(request.prompt);
}
function chatGPTFirstChatReadinessResult(observed) {
  if (input.firstChatReadinessFinalGuardOnly !== true || observed.error) return observed;
  const saved = chatGPTFirstChatReadinessSnapshot, state = globalThis.__computaChatSubmissionState;
  if (!saved || !chatGPTFirstChatReadinessFinalGuard(input) || saved.document !== document
    || state !== saved.state || state.pending !== saved.record
    || saved.record.canonical !== saved.canonical || saved.record.fingerprint !== saved.fingerprint)
    return { error: 'not_fresh' };
  const visible = node => !!node && node.isConnected && node.getClientRects().length > 0
    && getComputedStyle(node).visibility !== 'hidden' && !node.closest('[inert], [aria-hidden="true"]');
  const editors = [...new Set(document.querySelectorAll(websiteChatEditorSelectors().join(', ')))].filter(visible);
  const composer = saved.composer;
  if (editors.length !== 1 || editors[0] !== composer || composer.disabled || composer.getAttribute('aria-disabled') === 'true')
    return { error: 'composer_unavailable' };
  const value = composer instanceof HTMLTextAreaElement ? composer.value : composer.innerText;
  if (value !== saved.value || !chatGPTExactSubmitDraft(composer, value, input.prompt))
    return { error: 'prompt_not_inserted' };
  if (observed.sendReady === true) {
    const sends = [...new Set(document.querySelectorAll('button[data-testid="send-button"], button[aria-label="Send prompt"], '
      + 'button[aria-label="Send message"], button[aria-label="Send"]'))].filter(visible);
    if (sends.length !== 1 || sends[0] !== saved.send || saved.send.disabled || saved.send.getAttribute('aria-disabled') === 'true')
      return { ...observed, sendReady: false };
  }
  return observed;
}
function chatGPTProcessSignalRecords(signal, records) {
  const observerStarted = chatGPTSyncWorkStart();
  try {
    websiteChatObservePinnedMutations(records);
    const productProof = globalThis.__computaChatProductMode;
    const mode = productProof ? chatGPTProductModeState() : null;
    if (productProof) chatGPTObserveProductMutations(productProof, mode, records);
    if (!records.some(record => !websiteModelIgnoreOwnPickerMutation(record))) return;
    if (window !== window.top || location.origin !== 'https://chatgpt.com'
      || globalThis.__computaModelOwner !== signal.ownerToken) return;
  }
  finally { chatGPTSyncWorkEnd(0, observerStarted); }
  // Notification only: draining before input retains the ordinary observer's
  // negative-history processing and native notification semantics.
  try { window.webkit?.messageHandlers?.computaChatGPTSignal?.postMessage({ ownerToken: signal.ownerToken, kind: 'dom_changed' }); }
  catch { }
}
function chatGPTDrainSignalRecords() {
  const signal = globalThis.__computaModelSignal;
  const records = signal?.observer?.takeRecords?.() || [];
  if (records.length) chatGPTProcessSignalRecords(signal, records);
  return records;
}
function chatGPTFocusModelActivity(records, trigger, previousControls) {
  const controlIDs = new Set([previousControls, trigger.getAttribute('aria-controls'),
    ...records.filter(record => record.type === 'attributes' && record.target === trigger
      && record.attributeName === 'aria-controls').map(record => record.oldValue)]
    .filter(value => typeof value === 'string' && value.length <= 256).flatMap(value => value.split(/\s+/)).filter(Boolean));
  const triggerID = trigger.getAttribute('id');
  const associated = node => node?.nodeType === 1 && node.getAttribute('role') === 'menu'
    && !node.closest('[data-message-author-role], [data-markdown-text-style], [data-turn], [data-user-message-bubble], [role="tooltip"]')
    && (controlIDs.has(node.getAttribute('id')) || typeof triggerID === 'string' && triggerID.length > 0
      && (node.getAttribute('aria-labelledby') || '').split(/\s+/).includes(triggerID));
  return records.some(record => record.type === 'attributes' && record.target === trigger
      && record.attributeName === 'aria-expanded' && (record.oldValue === 'true' || trigger.getAttribute('aria-expanded') === 'true')
    || record.type === 'childList' && [...(record.addedNodes || []), ...(record.removedNodes || [])]
      .some(node => associated(node) || node?.nodeType === 1 && [...node.querySelectorAll('[role="menu"]')].some(associated)));
}
async function providerPageAction(input, readLineageFingerprint = null) {
  const entryStarted = chatGPTPreparationNow();
  websiteModelDiagnosticPhase('page_action');
  const quietCandidate = chatGPTQuietCompletionPrecheck(input);
  if (quietCandidate?.error) return quietCandidate;
  if (quietCandidate === false) input.deferModelVerification = true;
  const modelState = websiteModelPickerState('chatgpt');
  if (['discoverModels', 'selectModel', 'modelDiagnostic'].includes(input.action)) {
    const result = await websiteModelPickerAction(modelState, input, ownedUserCount === 0
      && globalThis.__computaModelFirstSubmitted !== true
      && chatGPTMessageRoots('assistant').length === 0, (requireTemporary = true) => window === window.top
        && input.provider === 'chatgpt' && location.origin === 'https://chatgpt.com'
        && document.URL === input.expectedURL && globalThis.__computaModelOwner === input.ownerToken
        && globalThis.__computaModelFirstSubmitted !== true && !globalThis.__computaModelFirstProof
        && input.expectedFirstUserFingerprint == null && ownedUserCount === 0
        && Array.isArray(input.expectedUserCounts) && input.expectedUserCounts.length === 1 && input.expectedUserCounts[0] === 0
        && chatGPTMessageRoots('user').length === 0 && chatGPTMessageRoots('assistant').length === 0
        && (!requireTemporary || chatGPTTemporaryVerified()));
    return result;
  }
  const focusFirstInstantInInsert = input.prepareFirstInstantInInsert === true;
  if (focusFirstInstantInInsert && !chatGPTFreshInstantInsert(input)) return { error: 'not_fresh' };
  const instantReadinessFinalGuardOnly = input.firstInstantReadinessFinalGuardOnly === true;
  if (instantReadinessFinalGuardOnly && !chatGPTFirstInstantReadinessFinalGuard(input)) return { error: 'not_fresh' };
  const chatReadinessFinalGuardOnly = input.firstChatReadinessFinalGuardOnly === true;
  if (chatReadinessFinalGuardOnly && !chatGPTFirstChatReadinessFinalGuard(input)) return { error: 'not_fresh' };
  const readinessFinalGuardOnly = instantReadinessFinalGuardOnly || chatReadinessFinalGuardOnly;
  chatGPTPreparationRecord('providerEntryMs', entryStarted);
  let setupStarted = null, recoveredSubmitSend = null;
  // Focus-only preparation, model-only verification and scoped read-only
  // first-Instant readiness need the full final proof. Mutating editor and
  // response actions retain their proof before and after the action.
  if (!['stop', 'prepare', 'verifyModel'].includes(input.action) && input.expectedModelChoice != null
    && !readinessFinalGuardOnly) {
    const context = { scope: 'action_precheck', action: input.action };
    if (input.action === 'submit') context.recordRecoveredSubmitSend = send => { recoveredSubmitSend = send; };
    const proof = await websiteModelReadEvidence('chatgpt', input.expectedModelChoice, null, context);
    setupStarted = chatGPTPreparationNow();
    if (proof.error) return proof;
    if (!chatGPTProductModeProof()) return { error: 'product_mode_unverified' };
    // Reading a freshly mounted picker yields. Before any editor mutation,
    // recheck the same native ownership and first-message snapshot again.
    const currentCount = chatGPTMessageRoots('user').length;
    if (window !== window.top || document.URL !== input.expectedURL || globalThis.__computaModelOwner !== input.ownerToken
      || currentCount !== ownedUserCount) return websiteModelAcknowledgedUserAppend(input, ownedUserCount, currentCount,
        firstSnapshot ? { snapshotIntact: snapshotUnchanged(true), fingerprint: readLineageFingerprint } : null, chatGPTTemporaryVerified())
        || chatGPTUserCountFailure('action_precheck', ownedUserCount, currentCount);
    if (firstSnapshot && !snapshotUnchanged()) return await chatGPTFirstReplacementObservation(input, ownedUserCount, firstSnapshot,
      { roots: () => chatGPTMessageRoots('user'), body: chatGPTUserBody, text: normalizedFirstBody,
        identity: () => null, temporary: chatGPTTemporaryVerified })
      || chatGPTFirstUserFailure('snapshot_after_action', 'model_precheck', {}, false, readLineageFingerprint);
    modelState.evidence = proof.modelEvidence;
    modelState.modelVerificationPending = proof.modelVerificationPending === true;
  }
  if (input.action === 'verifyModel') return modelState.modelVerificationPending
    ? { modelVerificationPending: true } : { modelEvidence: modelState.evidence };
  if (setupStarted === null) setupStarted = chatGPTPreparationNow();

  const { provider, action, expectedConversation, expectedConversationIdentity, expectedUserCounts, expectedFirstUserMarker,
    expectedFirstUserIdentity, expectedFirstUserFingerprint, expectedURL, prompt } = input;
  if (window !== window.top || document.URL !== expectedURL) return { error: "document_changed", detail: "document_url" };
  const origin = ({ chatgpt: "https://chatgpt.com", gemini: "https://gemini.google.com", claude: "https://claude.ai" })[provider];
  if (location.origin !== origin) return { error: "sign_in_required" };
  // Foundation's URL.path decodes the colon in ChatGPT's local-chatgpt%3A ID.
  // Compare that same canonical path while document.URL remains exact above.
  const cleanURL = location.origin + decodeURIComponent(location.pathname).replace(/\/$/, "");
  if (expectedConversation && cleanURL !== expectedConversation) return { error: "conversation_changed", detail: "conversation_route" };
  const visible = node => !!node && node.isConnected && node.getClientRects().length > 0
    && getComputedStyle(node).visibility !== "hidden" && !node.closest('[inert], [aria-hidden="true"]');
  const conversationIdentities = provider === "chatgpt" ? [...new Set([...document.querySelectorAll("[data-chatgpt-selection-conversation-id]")]
    .filter(visible).map(node => node.getAttribute("data-chatgpt-selection-conversation-id")).filter(Boolean))] : [];
  const conversationIdentity = conversationIdentities.length === 1 ? conversationIdentities[0] : null;
  if (expectedConversationIdentity && conversationIdentity !== expectedConversationIdentity) return { error: "conversation_changed", detail: "conversation_identity" };
  const enabled = node => visible(node) && !node.disabled && node.getAttribute("aria-disabled") !== "true";
  let responseFailureKind = action === 'inspect' ? chatGPTResponseFailureKind(visible) : null;
  const responseLoadFailed = responseFailureKind !== null;
  const responseNoticeDiagnostic = action === 'inspect' ? chatGPTResponseNoticeDiagnostic(visible) : null;
  const find = selectors => selectors.flatMap(selector => [...document.querySelectorAll(selector)]).find(visible);
  const labelled = (nodes, expression) => [...nodes].filter(visible).find(node => expression.test(
    [node.getAttribute("aria-label"), node.getAttribute("data-testid"), node.getAttribute("title"), node.innerText].filter(Boolean).join(" ").trim()));
  const chatEditor = () => {
    const editors = [...document.querySelectorAll(websiteChatEditorSelectors().join(', '))].filter(visible);
    if (editors.length !== 1 || editors[0].closest(websiteChatPickerBoundary + ', [role="dialog"], [role="menu"]')) return null;
    return editors[0];
  };
  const composer = provider === "chatgpt" ? chatEditor()
    : provider === "claude" ? find(['[data-testid="chat-input"][contenteditable="true"][role="textbox"]'])
    : find(['rich-textarea [contenteditable="true"]', 'div.ql-editor[contenteditable="true"]']);
  const modernChatGPTAnswers = [...document.querySelectorAll('[data-markdown-text-style="assistant-message"]')].filter(visible);
  const responseNodes = provider === "chatgpt"
    ? chatGPTMessageRoots('assistant').map(node => node.getAttribute('data-markdown-text-style') === 'assistant-message' ? node
      : node.querySelector('[data-markdown-text-style="assistant-message"]') || node.querySelector('.markdown')
        || node.querySelector('[data-message-author-role="assistant"]')
        || (node.getAttribute('data-message-author-role') === 'assistant' ? node : null)).filter(visible)
    : provider === "claude" ? [...document.querySelectorAll('[data-testid="assistant-message"] [data-perf-reply-text]')].filter(visible)
    : [...document.querySelectorAll(".model-response-text, model-response .markdown")].filter(visible);
  // Avoid duplicate Gemini descendants when the provider adds a wrapper class.
  const answers = responseNodes.filter(node => !responseNodes.some(other => other !== node && other.contains(node)));
  const claudeUsers = provider === "claude" ? [...document.querySelectorAll('[data-testid="user-message"]')] : [];
  const userCount = provider === "chatgpt" ? chatGPTMessageRoots('user').length
    : provider === "claude" ? claudeUsers.length
    : document.querySelectorAll("user-query").length;
  if (provider === "claude" && (!Array.isArray(expectedUserCounts) || !expectedUserCounts.includes(userCount)))
    return { error: "conversation_changed" };
  let firstUserIdentity = null, firstUserFingerprint = null, firstUserMarkerVerified = false;
  if (provider === "claude" && userCount > 0) {
    const firstUser = claudeUsers[0];
    const owner = firstUser.closest("[id]");
    const normalizedBody = (firstUser.innerText || firstUser.textContent || "").replace(/\r\n?/g, "\n").normalize("NFC").trim();
    firstUserIdentity = owner?.getAttribute("id");
    firstUserMarkerVerified = typeof expectedFirstUserMarker === "string" && expectedFirstUserMarker.length > 0
      && normalizedBody.split("\n").some(line => line.trim() === `Computa session marker: ${expectedFirstUserMarker}`);
    if (!firstUserMarkerVerified || typeof firstUserIdentity !== "string" || firstUserIdentity.length === 0
      || firstUserIdentity.length > 256 || normalizedBody.length > 180_200
      || expectedFirstUserIdentity && firstUserIdentity !== expectedFirstUserIdentity
      || !expectedFirstUserFingerprint && ["prepare", "submit"].includes(action)) return { error: "conversation_changed" };
    websiteModelDiagnosticPhase('first_user_hash');
    const digest = await crypto.subtle.digest("SHA-256", new TextEncoder().encode(normalizedBody));
    firstUserFingerprint = [...new Uint8Array(digest)].map(byte => byte.toString(16).padStart(2, "0")).join("");
    // Digesting yields the event loop. Recheck the same first DOM message and
    // rendered body before reading an answer or performing any mutation.
    const currentUsers = [...document.querySelectorAll('[data-testid="user-message"]')];
    if (document.URL !== expectedURL || !firstUser.isConnected || currentUsers.length !== userCount || currentUsers[0] !== firstUser
      || firstUser.closest("[id]") !== owner || owner.getAttribute("id") !== firstUserIdentity
      || (firstUser.innerText || firstUser.textContent || "").replace(/\r\n?/g, "\n").normalize("NFC").trim() !== normalizedBody
      || expectedFirstUserFingerprint && firstUserFingerprint !== expectedFirstUserFingerprint) return { error: "conversation_changed" };
  }
  const stop = provider === "chatgpt" ? find(['button[data-testid="stop-button"]', 'button[aria-label="Stop streaming"]', 'button[aria-label="Stop generating"]', 'button[aria-label="Stop"]'])
    : provider === "claude" ? find(['button[aria-label="Stop response"]'])
    : find(['button[aria-label="Stop response"]', 'button[aria-label="Stop generating"]', 'button[aria-label="Stop"]', 'button.stop-button']);
  const claudeStatus = provider === "claude" ? find(['[data-testid="response-status-announcer"][role="status"]']) : null;
  const interrupted = !!claudeStatus && (claudeStatus.textContent || "").trim().replace(/’/g, "'") === "Claude's response was interrupted.";
  const claudeStreaming = provider === "claude" && [...document.querySelectorAll('[data-testid="assistant-message"][data-is-streaming="true"]')].some(visible);
  const answer = answers.at(-1);
  // Only the exact classified body selected by response extraction can grant
  // the renderer-specific recovery path. The logged structure is diagnostic
  // only; a different selected body keeps the ordinary terminal load error.
  if (responseFailureKind === 'renderer' && chatGPTInlineRendererState?.body !== answer)
    responseFailureKind = 'load';
  let responseExtraction; const extractionStarted = chatGPTSyncWorkStart();
  try { responseExtraction = modelResponseExtraction(answer); }
  finally { chatGPTSyncWorkEnd(1, extractionStarted); }
  const answerText = modelResponseText(answer, responseExtraction);
  let answerComplete = false;
  let rendererScopedCopies = [];
  const completionEvidence = { codeStructure: modelResponseStructure(answer, responseExtraction), modernMarkers: modernChatGPTAnswers.length, logicalAnswers: answers.length,
    scopedCopies: 0, enabledCopies: 0, depth: -1 };
  if (provider === "chatgpt" && answer) {
    const scope = chatGPTAnswerCopyScope(answer, answers, chatGPTMessageRoots('user'), visible, enabled);
    completionEvidence.scopedCopies = scope.copies.length;
    completionEvidence.enabledCopies = scope.enabledCopies.length;
    completionEvidence.depth = scope.depth;
    completionEvidence.footerAssociation = scope.association ? 'paired_turn' : scope.footer ? 'assistant_ancestor' : 'none';
    rendererScopedCopies = scope.enabledCopies; answerComplete = scope.enabledCopies.length > 0;
  } else if (provider === "claude" && answer) {
    const message = answer.closest('[data-testid="assistant-message"]');
    const article = answer.closest('[role="article"]');
    const copy = article?.querySelector('[data-testid="message-actions"] button[data-testid="action-bar-copy"][aria-label="Copy"]');
    answerComplete = !interrupted && message?.getAttribute("data-is-streaming") === "false"
      && article?.querySelectorAll('[data-testid="assistant-message"]').length === 1 && enabled(copy);
  } else if (answer) {
    answerComplete = !!answer.closest("model-response")?.querySelector('button[aria-label*="Good response"], button[aria-label*="Copy"], button[data-test-id="copy-button"]');
  }
  const rendererGuard = chatGPTInlineRendererGuardStructure(answer, rendererScopedCopies);
  if (rendererGuard) completionEvidence.codeStructure.rendererGuard = rendererGuard;
  const claudeExit = provider === "claude" ? find(['button[aria-label="Exit incognito"]']) : null;
  const claudeIncognitoBadge = claudeExit && new URL(document.URL).searchParams.has("incognito")
    && [...document.querySelectorAll(".animate-incognito-header-in span")].find(node => visible(node)
      && (node.textContent || "").trim() === "Incognito chat");
  const temporary = provider === "claude" ? !!claudeIncognitoBadge : provider === "chatgpt"
    ? chatGPTTemporaryVerified()
    : !!find(['button[aria-label="Turn off temporary chat"]', 'button[aria-label="Exit temporary chat"]'])
      || [...document.querySelectorAll('h1, h2, span.info-text')].some(node => visible(node)
        && !node.closest('button, [role="menu"], [role="tooltip"], model-response, user-query')
        && ["Just stopping by?", "Temporary Chat"].includes((node.textContent || "").trim()));
  const temporaryActionAvailable = enabled(provider === "claude" ? find(['button[aria-label="Use incognito"]'])
    : find(['button[aria-label="Temporary chat"]']));
  const state = { ...(modelState.modelVerificationPending ? { modelVerificationPending: true } : { modelEvidence: modelState.evidence }), url: document.URL, temporary, temporaryActionAvailable, conversationIdentity, composer: !!composer, responseCount: answers.length, userCount,
    firstUserIdentity, firstUserFingerprint, firstUserMarkerVerified,
    busy: !!stop || claudeStreaming, interrupted, responseLoadFailed, responseFailureKind, responseNoticeDiagnostic,
    ...(provider === 'chatgpt' ? { answerScopeDiagnostic: chatGPTAnswerScopeDiagnostic(answer) } : {}),
    text: answerText.slice(0, 220_001), answerComplete, completionEvidence };
  chatGPTPreparationRecord('providerSetupMs', setupStarted);
  if (action === "inspect") {
    const signIn = !composer && !!labelled(document.querySelectorAll('a, button'), /^(?:Log in|Sign in)(?:\s|$)/i);
    // A renderer error may still have Copy controls, or no completion controls
    // at all. Keep its finite ended-resource facts on this already-owned read;
    // they never authorize a response or trigger a second inspection/retry.
    const resourceTimingDiagnostic = responseLoadFailed ? chatGPTResourceTimingDiagnostic('failure')
      : answerComplete ? chatGPTResourceTimingDiagnostic('completion') : null;
    // Native can decline this generic diagnostic on an established reply.
    // Keep fresh/empty shapes observable and preserve every proof above.
    const includeDebugStructure = input.requestDebugStructure !== false || userCount === 0 || answers.length === 0;
    let debugStructure;
    if (includeDebugStructure) {
      const structureStarted = chatGPTSyncWorkStart();
      try { debugStructure = chatGPTStructure(visible); } finally { chatGPTSyncWorkEnd(2, structureStarted); }
    }
    // A private cold-start observation. It proves only an empty, untouched editor in
    // this document and cannot authorize mode changes, insertion or Send.
    let untouchedInitialRoot;
    if (input.checkUntouchedChatRoot === true) {
      const editors = document.querySelectorAll(websiteChatEditorSelectors().join(', '));
      const matches = editors.length <= 8 ? Array.from(editors).filter(visible) : [];
      const p = composer?.childNodes.length === 1 ? composer.firstChild : null;
      const br = p?.childNodes.length === 1 ? p.firstChild : null;
      const blank = composer instanceof HTMLTextAreaElement ? composer.value === ''
        : composer?.isContentEditable && composer.classList.contains('ProseMirror') && (composer.childNodes.length === 0 ||
            p?.tagName === 'P' && !p.attributes.length && (p.childNodes.length === 0 ||
              br?.tagName === 'BR' && br.attributes.length === 1 && br.getAttribute('class') === 'ProseMirror-trailingBreak' && !br.childNodes.length));
      untouchedInitialRoot = document.URL === 'https://chatgpt.com/' && !signIn && !temporary && matches.length === 1
        && matches[0] === composer && enabled(composer) && !!blank && !stop && !interrupted && !responseLoadFailed && !conversationIdentity
        && userCount === 0 && answers.length === 0 && !globalThis.__computaModelFirstSubmitted && !globalThis.__computaModelTemporaryRequested;
    }
    return { ...state, signIn, ...(untouchedInitialRoot === undefined ? {} : { untouchedInitialRoot }), ...(includeDebugStructure ? { debugStructure } : {}),
      ...(resourceTimingDiagnostic ? { resourceTimingDiagnostic } : {}) };
  }
  if (action === "enableTemporary") {
    if (temporary) return { ...state, enabled: true };
    if (userCount || answers.length) return { error: "not_fresh" };
    if (globalThis.__computaModelTemporaryRequested) return { error: "temporary_mode_unverified" };
    const toggle = provider === "claude" ? find(['button[aria-label="Use incognito"]'])
      : find(['button[aria-label="Temporary chat"]']);
    if (!enabled(toggle)) return { error: "temporary_mode_unavailable" };
    if (!chatGPTControlExposed(toggle)) return { error: "temporary_mode_unavailable" };
    const mode = chatGPTProductModeProof();
    if (!mode || mode.temporaryTransition !== 'not_requested') return { error: 'product_mode_unverified' };
    globalThis.__computaModelTemporaryRequested = true;
    globalThis.__computaChatProductMode.temporaryRequested = true;
    toggle.click(); return { ...state, enabled: false };
  }
  if (["prepare", "insert", "sendReady", "submit", "stop"].includes(action) && !temporary)
    return { error: "temporary_mode_unverified" };
  if (action === "insert") {
    const preFocusStarted = chatGPTPreparationNow();
    if (!chatGPTProductModeProof()) return { error: 'product_mode_unverified' };
    if (!enabled(composer) || stop) return { error: "composer_unavailable" };
    const value = composer instanceof HTMLTextAreaElement ? composer.value : composer.innerText;
    if (value?.trim() || typeof prompt !== "string" || prompt.length > 180000)
      return { error: "composer_not_empty" };
    if (userCount === 0) {
      if (globalThis.__computaModelFirstSubmitted || typeof expectedFirstUserMarker !== "string"
        || !/^[a-f0-9-]{36}$/i.test(expectedFirstUserMarker)
        || !prompt.endsWith(`\n\nComputa session marker: ${expectedFirstUserMarker}`))
        return chatGPTFirstUserFailure('first_insert', 'first_insert', { rendered: prompt });
      // This is insertion data, not ownership proof. The marker becomes
      // authoritative only at the exact-text check immediately before Send.
      globalThis.__computaModelFirstPrompt = prompt;
    }
    const focusPin = focusFirstInstantInInsert ? globalThis.__computaChatPresetPin : null;
    const focusSelection = focusPin?.selection, focusAttempt = globalThis.__computaModelSelection;
    const focusFamily = focusSelection?.family?.key;
    const currentEditors = () => [...new Set(document.querySelectorAll(websiteChatEditorSelectors().join(', ')))].filter(visible);
    if (focusFirstInstantInInsert && (!chatGPTFreshInstantInsert(input) || !focusPin || !focusAttempt?.completed
      || currentEditors().length !== 1 || currentEditors()[0] !== composer))
      return { error: 'not_fresh' };
    const previousFocusControls = focusPin?.headerTrigger?.getAttribute('aria-controls');
    if (focusFirstInstantInInsert) {
      chatGPTDrainSignalRecords();
      websiteChatDrainPinnedMutations(focusPin);
      if (focusPin.invalidated === true || !chatGPTProductModeProof()) return { error: 'model_unverified' };
    }
    chatGPTPreparationRecord('insertPreFocusMs', preFocusStarted);
    const focusStarted = chatGPTPreparationNow();
    try { composer.focus(); }
    finally { chatGPTPreparationRecord('editorFocusMs', focusStarted); }
    const postFocusStarted = chatGPTPreparationNow();
    if (focusFirstInstantInInsert) {
      const focusRecords = chatGPTDrainSignalRecords();
      if (!chatGPTProductModeProof()) return { error: 'product_mode_unverified' };
      if (!chatGPTTemporaryVerified()) return { error: 'temporary_mode_unverified' };
      if (document.activeElement !== composer && !composer.contains(document.activeElement)) return { error: 'composer_unavailable' };
      if (!chatGPTFreshInstantInsert(input)) return { error: 'not_fresh' };
      // The full precheck already ran. Focus handlers are synchronous: drain
      // their negative history and recheck this exact closed proof without
      // another picker opening or any yield before the single editor mutation.
      websiteChatDrainPinnedMutations(focusPin);
      const picker = websiteChatPickerState();
      if (chatGPTFocusModelActivity(focusRecords, focusPin.headerTrigger, previousFocusControls)
        || globalThis.__computaChatPresetPin !== focusPin || globalThis.__computaModelSelection !== focusAttempt
        || focusAttempt.completed !== true || focusPin.invalidated === true || focusPin.document !== document || focusPin.owner !== input.ownerToken
        || focusPin.selection !== focusSelection || focusSelection?.family?.key !== focusFamily || focusSelection?.power?.key !== 'instant'
        || !websiteModelChoiceEqual(input.expectedModelChoice, websiteChatPresetChoice(focusSelection.family, focusSelection.power))
        || picker.trigger !== focusPin.headerTrigger || !websiteChatClosedHeaderMatches(picker, focusPin.selection.power, focusPin)
        || picker.duplicate || picker.conflicting || picker.indicatorInvalid || picker.selectionAmbiguous || picker.navigationAmbiguous)
        return { error: 'model_unverified' };
      const editorsAfterFocus = currentEditors();
      if (!enabled(composer) || editorsAfterFocus.length !== 1 || editorsAfterFocus[0] !== composer
        || (composer instanceof HTMLTextAreaElement ? composer.value : composer.innerText)?.trim()
        || find(['button[data-testid="stop-button"]', 'button[aria-label="Stop streaming"]', 'button[aria-label="Stop generating"]', 'button[aria-label="Stop"]']))
        return { error: 'composer_unavailable' };
    }
    chatGPTPreparationRecord('insertPostFocusMs', postFocusStarted);
    const mutationStarted = chatGPTPreparationNow();
    const dispatchInput = () => {
      chatGPTPreparationRecord('editorMutationMs', mutationStarted);
      const dispatchStarted = chatGPTPreparationNow();
      try { composer.dispatchEvent(new InputEvent("input", { bubbles: true, inputType: "insertText", data: prompt })); }
      finally { chatGPTPreparationRecord('inputDispatchMs', dispatchStarted); }
    };
    if (composer instanceof HTMLTextAreaElement) {
      Object.getOwnPropertyDescriptor(HTMLTextAreaElement.prototype, "value").set.call(composer, prompt);
      dispatchInput();
    } else {
      // A background WebKit editor can have focus without an editing caret.
      // Select only this empty, owned composer before the single insertion.
      const selection = window.getSelection();
      if (!selection) return { error: "caret_unavailable" };
      const range = document.createRange();
      range.selectNodeContents(composer);
      range.collapse(false);
      selection.removeAllRanges();
      selection.addRange(range);
      if (!composer.contains(selection.anchorNode) || !composer.contains(selection.focusNode))
        return { error: "caret_unavailable" };
      if (composer.classList.contains("ProseMirror")) {
        // Native editing commands can apply macOS text substitutions. Build one
        // literal paragraph with hard line breaks and let the editor observe it.
        const paragraph = document.createElement("p");
        prompt.split("\n").forEach((line, index) => {
          if (index) paragraph.appendChild(document.createElement("br"));
          paragraph.appendChild(document.createTextNode(line));
        });
        composer.replaceChildren(paragraph);
        range.selectNodeContents(paragraph);
        range.collapse(false);
        selection.removeAllRanges();
        selection.addRange(range);
        dispatchInput();
      } else {
        // execCommand includes its browser-dispatched input handlers; this
        // fallback cannot split mutation from reaction without changing it.
        if (!document.execCommand("insertText", false, prompt)) return { error: "insert_command_rejected" };
        chatGPTPreparationRecord('editorMutationMs', mutationStarted);
      }
    }
    chatGPTProviderReturnStarted = chatGPTPreparationNow();
    return { ...state, inserted: true };
  }
  if (action === "prepare") {
    if (!chatGPTProductModeProof()) return { error: 'product_mode_unverified' };
    if (!enabled(composer) || stop || claudeStreaming) return { error: "composer_unavailable" };
    const value = composer instanceof HTMLTextAreaElement ? composer.value : composer.innerText;
    if (value?.trim()) return { error: "composer_not_empty" };
    const focusStarted = chatGPTPreparationNow();
    try { composer.focus(); }
    finally { chatGPTPreparationRecord('editorFocusMs', focusStarted); }
    return { ...state, prepared: document.activeElement === composer || composer.contains(document.activeElement) };
  }
  if (action === "submit" || action === "sendReady") {
    if (!chatGPTProductModeProof()) return { error: 'product_mode_unverified' };
    if (!enabled(composer) || stop || claudeStreaming) return { error: "composer_unavailable" };
    const value = composer instanceof HTMLTextAreaElement ? composer.value : composer.innerText;
    const actual = (value || "").replace(/\r\n/g, "\n").trim();
    const expected = prompt.trim();
    if (actual !== expected) {
      // Report shape only, never prompt or page text.
      const detail = !actual ? "editor_empty"
        : actual.replace(/\n+/g, "\n") === expected.replace(/\n+/g, "\n") ? "line_break_expansion"
        : actual.replace(/\u00a0/g, " ") === expected ? "nonbreaking_spaces" : "text_difference";
      return { error: "prompt_not_inserted", detail, ...modelEditorDifference(actual, expected), actualLength: actual.length,
        expectedLength: expected.length, actualLines: actual.split("\n").length, expectedLines: expected.split("\n").length };
    }
    if (chatReadinessFinalGuardOnly && !chatGPTExactSubmitDraft(composer, value, prompt))
      return { error: "prompt_not_inserted" };
    const send = provider === "chatgpt" ? find(['button[data-testid="send-button"]', 'button[aria-label="Send prompt"]', 'button[aria-label="Send message"]', 'button[aria-label="Send"]'])
      : provider === "claude" ? find(['button[data-testid="chat-input-send"][aria-label="Send message"]'])
      : find(['button[aria-label="Send message"]', 'button[aria-label="Send"]', 'button.send-button']);
    if (action === "sendReady") {
      const ready = enabled(send), pending = globalThis.__computaChatSubmissionState?.pending;
      if (chatReadinessFinalGuardOnly) {
        const state = globalThis.__computaChatSubmissionState;
        chatGPTFirstChatReadinessSnapshot = { document, state, record: pending, composer, value, send, ready,
          canonical: pending.canonical, fingerprint: pending.fingerprint };
      }
      if (ready) chatGPTRecordSubmitReadiness(pending, composer, value, prompt, input.submissionSequence, input.submissionMarker);
      return { ...state, sendReady: ready };
    }
    if (!enabled(send)) return { error: "send_unavailable" };
    if (globalThis.__computaModelLastSubmissionCount !== undefined
      && userCount <= globalThis.__computaModelLastSubmissionCount)
      return chatGPTUserCountFailure('repeated_submit', ownedUserCount, userCount);
    const recoveredSendCurrent = recoveredSubmitSend && (() => send === recoveredSubmitSend
      && websiteChatSameVisibleSend(send, visible, enabled));
    if (recoveredSendCurrent && !recoveredSendCurrent()) return { error: 'send_unavailable' };
    if (userCount === 0) {
      if (globalThis.__computaModelFirstSubmitted || globalThis.__computaModelFirstPrompt !== prompt
        || !prompt.endsWith(`\n\nComputa session marker: ${expectedFirstUserMarker}`))
        return chatGPTFirstUserFailure('first_submit', 'first_submit', { rendered: prompt });
      globalThis.__computaModelFirstMarker = expectedFirstUserMarker;
      globalThis.__computaModelFirstSubmitted = true;
    }
    const submissionFailure = chatGPTClaimSubmission(input, prompt, userCount);
    if (submissionFailure) return submissionFailure;
    globalThis.__computaModelLastSubmissionCount = userCount;
    // Diagnostic metadata only: claim counts once beside the existing Send
    // claim, without retaining another prompt or granting observation authority.
    try {
      globalThis.__computaChatSubmissionSize = Object.freeze({ document, owner: input.ownerToken, userCount,
        utf16Count: prompt.length, utf8Count: new TextEncoder().encode(prompt).length });
    } catch { /* Measurement failure cannot change the existing Send behavior. */ }
    try {
      const mark = typeof window.performance?.now === 'function' ? window.performance.now() : null;
      globalThis.__computaChatResourceTimingClaim = Object.freeze({ document, owner: input.ownerToken,
        userCount, sequence: userCount + 1, mark: Number.isFinite(mark) && mark >= 0 ? mark : null });
    } catch { /* A missing clock cannot alter submission behavior. */ }
    if (recoveredSendCurrent && !recoveredSendCurrent()) return { error: 'send_unavailable' };
    send.click();
    const resourceTimingDiagnostic = chatGPTResourceTimingDiagnostic('send');
    return { submitted: true, ...(resourceTimingDiagnostic ? { resourceTimingDiagnostic } : {}) };
  }
  if (action === "stop") { if (enabled(stop)) stop.click(); return { stopped: !!stop }; }
  return { error: "unknown_action" };
}

if (window !== window.top || location.origin !== "https://chatgpt.com" || document.URL !== input.expectedURL)
  return { error: "document_changed", detail: "document_url" };
// This read may evict an unused standby only. It never binds an owner, clicks,
// or supplies evidence to the next Start. Ambiguous pages keep the normal checks.
if (input.action === 'discardUnmarkedStandby') {
  if (document.URL !== 'https://chatgpt.com/' || input.provider !== 'chatgpt' || input.bindOwner || input.ownerToken
    || globalThis.__computaModelOwner !== undefined || globalThis.__computaChatProductMode
    || globalThis.__computaChatSubmissionState || globalThis.__computaModelFirstSubmitted
    || chatGPTMessageRoots('user').length || chatGPTMessageRoots('assistant').length) return false;
  const mode = chatGPTProductModeState();
  return !mode.groups.length && !mode.markerCandidateOverflow && mode.markerActiveForms === 1
    && mode.markedForm.getAttribute('data-chatgpt-composer') !== ''
    && mode.visible(mode.markedEditor) && mode.visible(mode.markedTrigger)
    && !mode.markedEditor.textContent.trim();
}
if (input.action === 'failedPageDiagnostic' && (input.provider !== 'chatgpt' || input.bindOwner === true
  || typeof input.ownerToken !== 'string' || !/^[a-f0-9-]{36}$/i.test(input.ownerToken)))
  return { error: 'document_changed', detail: 'owner_token' };
if (globalThis.__computaModelOwner !== input.ownerToken) {
  if (input.bindOwner && globalThis.__computaModelOwner === undefined)
    globalThis.__computaModelOwner = input.ownerToken;
  else return { error: "document_changed", detail: "owner_token" };
}
if (globalThis.__computaChatSubmissionState == null && input.expectedSubmissionProofs != null
  && (!Array.isArray(input.expectedSubmissionProofs) || input.expectedSubmissionProofs.length > 0))
  return chatGPTSubmissionFailure(null);
if (input.action === 'failedPageDiagnostic') {
  const resourceTimingDiagnostic = chatGPTResourceTimingDiagnostic('failure');
  return chatGPTObservationDiagnosticResult({ failureDiagnostic: chatGPTFailedPageDiagnostic(), ...(resourceTimingDiagnostic ? { resourceTimingDiagnostic } : {}) });
}
if (globalThis.__computaModelSignal?.ownerToken !== input.ownerToken) {
  const signal = { ownerToken: input.ownerToken, observer: null,
    attributeNames: ["disabled", "aria-disabled", "aria-hidden", "aria-busy", "aria-label", "class", "style", "id",
      "aria-checked", "aria-pressed", "aria-selected", "aria-valuenow", "aria-valuemin", "aria-valuemax", "aria-controls", "aria-labelledby", "aria-expanded", "title", "hidden", "inert", "contenteditable", "data-testid", "data-is-streaming",
      "data-message-author-role", "data-markdown-text-style", "data-chatgpt-selection-conversation-id", "data-turn",
      "data-chatgpt-composer", "data-thread-find-composer", "data-composer-placement",
      "data-user-message-bubble", "data-talvt-turn-state", "data-content-search-turn-key",
      "data-chatgpt-selection-message-id", "data-tool-call-id", "role"] };
  signal.observer = new MutationObserver(records => chatGPTProcessSignalRecords(signal, records));
  // Observe the document so replacement and the new subtree remain visible.
  signal.observer.observe(document, {
    subtree: true, childList: true, characterData: true, attributes: true, attributeOldValue: true,
    attributeFilter: signal.attributeNames
  });
  globalThis.__computaModelSignal = signal;
}
// Diagnostic-only observation does not await, mutate the page, or grant proof.
if (input.action === 'insert' && input.matchedBenchmarkProbe != null) {
  try { computaInstallMatchedBenchmarkProbe(input.matchedBenchmarkProbe); } catch { /* inference unchanged */ }
}
if (input.action === 'insert' && input.matchedObservationDiagnostic != null && input.matchedBenchmarkProbe != null
  && input.expectedModelChoice?.key === 'chat/latest/instant' && input.submissionSequence === 1) {
  try {
    const fields = ['schemaVersion', 'nonce', 'expectedSHA256', 'expectedCanonicalSHA256', 'expectedUTF8Bytes'];
    if (fields.every(name => input.matchedObservationDiagnostic[name] === input.matchedBenchmarkProbe[name])
      && typeof computaInstallObservationDiagnostic === 'function')
      computaInstallObservationDiagnostic(input.matchedObservationDiagnostic);
  } catch { /* diagnostic failure leaves inference unchanged */ }
}
let ownedMessages = chatGPTMessageRoots('user');
const priorGap = globalThis.__computaChatSubmissionState?.lastVerified?.userRootGap;
if (priorGap?.outcome === 'returned' && priorGap.readFinished !== true) priorGap.outcome = 'rejected';
if (priorGap && ['rejected', 'expired', 'clock_failed', 'waiting'].includes(priorGap.outcome)) {
  chatGPTUserRootGapDisposition = priorGap.outcome;
  return chatGPTUserCountFailure('entry', ownedMessages.length, ownedMessages.length);
}
if (ownedMessages.length === 0 && Array.isArray(input.expectedUserCounts)
  && input.expectedUserCounts.length === 1 && input.expectedUserCounts[0] === 1) {
  if (await chatGPTWaitForBoundUserRoot()) ownedMessages = chatGPTMessageRoots('user');
  else return chatGPTUserCountFailure('entry', 0, chatGPTMessageRoots('user').length);
  // Awaited observation does not bypass the original entry guards.
  if (window !== window.top || location.origin !== 'https://chatgpt.com' || document.URL !== input.expectedURL
    || globalThis.__computaModelOwner !== input.ownerToken
    || globalThis.__computaChatActiveInvocation !== websiteChatInvocationLease)
    return { error: 'document_changed', detail: 'document_url' };
}
const ownedUserCount = ownedMessages.length;
if (!Array.isArray(input.expectedUserCounts) || !input.expectedUserCounts.includes(ownedUserCount))
  return chatGPTUserCountFailure('entry', ownedUserCount, ownedUserCount);
let firstUserVerified = false;
let firstUserFingerprint = null;
let firstSnapshot = null;
let firstUserRejectionDiagnostic;
let chatGPTFinalResponseSnapshot = null;
const normalizedFirstBody = node => {
  const bodyStarted = chatGPTSyncWorkStart();
  try { return chatGPTSubmissionBodyText(node) || ''; }
  finally { chatGPTSyncWorkEnd(3, bodyStarted); }
};
function chatGPTFirstUserExpandControls(root, roots, maxDepth = 3) {
  const controls = new Set(), assistants = chatGPTMessageRoots('assistant');
  const physical = node => node.isConnected && node.getClientRects().length > 0
    && getComputedStyle(node).visibility !== 'hidden' && !node.closest('[inert], [aria-hidden="true"]');
  for (let scope = root, depth = 0; scope && depth <= maxDepth; scope = scope.parentElement, depth++) {
    if (depth > 0 && !['DIV', 'SECTION', 'ARTICLE'].includes(scope.tagName)) break;
    if (depth > 0 && (['main', 'navigation', 'complementary'].includes(scope.getAttribute('role'))
      || scope.querySelector('form, textarea, [contenteditable="true"], nav, aside, [role="navigation"], [role="complementary"]'))) break;
    if (roots.filter(node => scope === node || scope.contains(node)).length !== 1
      || assistants.some(node => scope === node || scope.contains(node))) break;
    for (const control of [...scope.querySelectorAll('button, [role="button"], summary')].slice(0, 1_001)) {
      if (!physical(control)) continue;
      const label = control.getAttribute('aria-label') || control.innerText || control.textContent;
      if (typeof label !== 'string' || label.length > 64) continue;
      if (/^(?:show more|view more|read more|expand)$/i.test(label.trim().replace(/\s+/g, ' '))) controls.add(control);
    }
  }
  return [...controls];
}
// Invocation-local rejection facts only; no claim, retry or ownership comes
// from this diagnostic. In particular a pre-claim context failure must not be
// lost merely because the expansion was correctly refused.
let chatGPTFirstUserExpansionAdmissionFailure = null;
let chatGPTInitialRouteRecovery = null;
function chatGPTFirstUserExpansionRouteStart(candidate) {
  const edges = input.firstUserExpansionRouteContinuation;
  const valid = !!candidate && Array.isArray(edges) && edges.length >= 1 && edges.length <= 2
    && Object.keys(edges).join(',') === (edges.length === 1 ? '0' : '0,1')
    && edges.every((edge, index) => edge && !Array.isArray(edge) && typeof edge === 'object'
      && Object.keys(edge).sort().join(',') === 'fromURL,toURL'
      && typeof edge.fromURL === 'string' && typeof edge.toURL === 'string' && edge.fromURL !== edge.toURL
      && (index === 0 || edges[index - 1].toURL === edge.fromURL))
    && new Set([edges[0].fromURL, ...edges.map(edge => edge.toURL)]).size === edges.length + 1
    && edges.at(-1).toURL === input.expectedURL && document.URL === input.expectedURL;
  const starts = valid ? edges.flatMap((edge, index) => edge.fromURL === candidate.routeURL ? [index] : []) : [];
  return starts.length === 1 ? starts[0] : -1;
}
function chatGPTBoundFirstUserExpansionPins(candidate) {
  const state = candidate.state, record = candidate.record, pinned = globalThis.__computaModelFirstProof;
  const check = (rule, value) => {
    // Observe the original operand once, preserving short-circuit order and
    // truthiness. Diagnostics cannot turn a failure into admission.
    try {
      if (!value && candidate.boundPinsRuleInvocation !== websiteChatInvocationLease) {
        candidate.boundPinsRule = rule; candidate.boundPinsRuleInvocation = websiteChatInvocationLease;
      }
    } catch { }
    return value;
  };
  return check('action', input.action === 'inspect') && check('suppressed', input.suppressFirstUserExpansionClaim !== true)
    && (candidate.provisional || candidate.initialRoute
      ? check('provisional_permission', input.allowProvisionalFirstUserExpansion === true)
        && check('bound_permission_disabled', input.allowBoundFirstUserExpansion !== true)
        && check('binding_permission', input.allowFirstUserBinding === true)
        && check('expansion_permission', input.allowFirstUserExpansion === true)
        && check('native_pin_absent', input.expectedFirstUserFingerprint == null)
        && check('provisional_remount', candidate.initialRoute || candidate.remount === true)
        && check('native_pin_unadopted', record?.nativeFirstPinned !== true)
        && check('refresh_permission_disabled', input.allowBoundFirstUserRemountRefresh !== true)
      : check('bound_permission', input.allowBoundFirstUserExpansion === true)
        && check('provisional_permission_disabled', input.allowProvisionalFirstUserExpansion !== true)
        && check('binding_disabled', input.allowFirstUserBinding !== true)
        && check('expansion_disabled', input.allowFirstUserExpansion !== true))
    && check('state_current', state === globalThis.__computaChatSubmissionState)
    && check('submission_context', chatGPTSubmissionContext(state))
    && check('record_sequence', record?.sequence === 1)
    && (candidate.initialRoute || candidate.pendingPrivate
      ? check('pending_identity', state.pending === record) && check('last_verified_absent', state.lastVerified == null)
        && check('record_pending_phase', record.phase === 'send_claimed')
        && check('pending_root_absent', record.root == null) && check('pending_body_absent', record.body == null)
        && (candidate.pendingPrivate ? check('private_marker', pinned?.marker === candidate.marker)
          && check('private_fingerprint', pinned.fingerprint === record.fingerprint) : check('private_pin_absent', pinned == null))
        && check('predecessor_present', candidate.predecessor != null)
        && check('predecessor_current', candidate.predecessor === globalThis.__computaModelFirstExpansion)
        && check('predecessor_expanded', candidate.predecessor.outcome === 'expanded')
        && check('predecessor_context', candidate.predecessor.contextFailure == null)
        && check('predecessor_clicked', candidate.predecessor.clicked === true)
        && check('predecessor_canonical', candidate.predecessor.expandedText === record.canonical)
        && check('predecessor_document', candidate.predecessor.document === document)
        && check('predecessor_owner', candidate.predecessor.owner === input.ownerToken)
        && check('predecessor_prompt', candidate.predecessor.prompt === candidate.prompt)
        && check('predecessor_marker', candidate.predecessor.marker === candidate.marker)
        && check('predecessor_root', candidate.predecessor.root === candidate.oldRoot)
        && check('predecessor_body', candidate.predecessor.body === candidate.oldBody)
        && check('deadline_same', candidate.deadline === candidate.predecessor.deadline)
        && check('deadline_finite', Number.isFinite(candidate.deadline)) && check('deadline_live', Date.now() <= candidate.deadline)
        && check('predecessor_route', !candidate.pendingPrivate || chatGPTFirstUserExpansionRouteStart(candidate.predecessor) >= 0)
      : check('pending_absent', state.pending == null) && check('verified_identity', state.lastVerified === record)
        && check('verified_phase', record.phase === 'verified'))
    && check('record_document', record.document === document) && check('record_owner', record.owner === input.ownerToken)
    && (candidate.awaitingNativeRefresh === true ? check('receipt_remount', candidate.remount === true)
      && check('receipt_retained', record.replacement === candidate.replacementReceipt)
      && check('receipt_present', candidate.replacementReceipt != null) : check('receipt_absent', record.replacement == null))
    && check('submission_sequence', input.submissionSequence === 1) && check('submission_marker', input.submissionMarker === record.marker)
    && (candidate.remount ? check('old_record_nodes', candidate.initialRoute || candidate.pendingPrivate || record.root === candidate.oldRoot && record.body === candidate.oldBody)
      && check('old_root_detached', candidate.oldRoot?.isConnected === false) && check('old_body_detached', candidate.oldBody?.isConnected === false)
      && check('root_replaced', candidate.root !== candidate.oldRoot) && check('body_replaced', candidate.body !== candidate.oldBody)
      : candidate.initialRoute ? check('initial_root_same', candidate.oldRoot === candidate.root) && check('initial_body_same', candidate.oldBody === candidate.body)
        : check('record_root_same', record.root === candidate.root) && check('record_body_same', record.body === candidate.body))
    && check('record_marker', record.marker === candidate.marker) && check('record_canonical', record.canonical === candidate.canonical)
    && check('record_fingerprint_format', typeof record.fingerprint === 'string' && /^[a-f0-9]{64}$/.test(record.fingerprint))
    && check('record_fingerprint', record.fingerprint === candidate.fingerprint)
    && check('native_fingerprint', candidate.provisional || candidate.initialRoute || record.fingerprint === input.expectedFirstUserFingerprint)
    && check('first_pin', candidate.initialRoute || pinned?.marker === candidate.marker && pinned.fingerprint === record.fingerprint)
    && check('submission_pins', chatGPTSubmissionPins(record))
    && check('state_model', websiteModelChoiceEqual(state.modelChoice, candidate.modelChoice))
    && check('expansion_model', websiteModelChoiceEqual(input.firstUserExpansionModelChoice, candidate.modelChoice));
}
const chatGPTBoundPinDiagnosticRules = Object.freeze([
  "not_checked", "action", "suppressed", "provisional_permission",
  "bound_permission_disabled", "binding_permission", "expansion_permission", "native_pin_absent",
  "provisional_remount", "native_pin_unadopted", "refresh_permission_disabled", "bound_permission",
  "provisional_permission_disabled", "binding_disabled", "expansion_disabled", "state_current",
  "submission_context", "record_sequence", "pending_identity", "last_verified_absent",
  "record_pending_phase", "pending_root_absent", "pending_body_absent", "private_marker",
  "private_fingerprint", "private_pin_absent", "predecessor_present", "predecessor_current",
  "predecessor_expanded", "predecessor_context", "predecessor_clicked", "predecessor_canonical",
  "predecessor_document", "predecessor_owner", "predecessor_prompt", "predecessor_marker",
  "predecessor_root", "predecessor_body", "deadline_same", "deadline_finite",
  "deadline_live", "predecessor_route", "pending_absent", "verified_identity",
  "verified_phase", "record_document", "record_owner", "receipt_remount",
  "receipt_retained", "receipt_present", "receipt_absent", "submission_sequence",
  "submission_marker", "old_record_nodes", "old_root_detached", "old_body_detached",
  "root_replaced", "body_replaced", "initial_root_same", "initial_body_same",
  "record_root_same", "record_body_same", "record_marker", "record_canonical",
  "record_fingerprint_format", "record_fingerprint", "native_fingerprint", "first_pin",
  "submission_pins", "state_model", "expansion_model"
]);

async function chatGPTRecaptureInitialRoute(predecessor) {
  // A native-certified first route can cross a successful display expansion
  // before either first-message pin exists. Identity still comes from the
  // dispatched canonical request and native outbound hash, never the prefix.
  if (globalThis.__computaModelBoundFirstExpansion != null || input.allowBoundFirstUserRemountRefresh === true
    || input.suppressFirstUserExpansionClaim === true
    || predecessor.outcome !== 'expanded' || predecessor.contextFailure != null
    || predecessor.clicked !== true || predecessor.expandedText !== predecessor.canonical
    || !Number.isFinite(predecessor.deadline) || Date.now() > predecessor.deadline) return false;
  const state = globalThis.__computaChatSubmissionState, record = state?.pending;
  const roots = chatGPTMessageRoots('user'), root = roots[0], body = root && chatGPTUserBody(root);
  const rendered = body && normalizedFirstBody(body), canonical = predecessor.canonical;
  if (roots.length !== 1 || typeof canonical !== 'string' || !rendered || rendered.length >= canonical.length
    || !canonical.startsWith(rendered) || rendered.includes(`Computa session marker: ${predecessor.marker}`)) return false;
  const candidate = { bound: true, initialRoute: true, predecessor, state, record, fingerprint: record?.fingerprint,
    remount: predecessor.root !== root || predecessor.body !== body, oldRoot: predecessor.root, oldBody: predecessor.body,
    root, body, rendered, prompt: predecessor.prompt, canonical, marker: predecessor.marker,
    clicked: false, outcome: 'claimed', deadline: predecessor.deadline,
    document, owner: input.ownerToken, routeURL: input.expectedURL, modelChoice: input.firstUserExpansionModelChoice };
  if (!chatGPTFirstUserExpansionContext(candidate)) return false;
  chatGPTInitialRouteRecovery = candidate;
  return await chatGPTExpandFirstUser(candidate);
}
function chatGPTBoundFirstUserExpansionCandidate(root, body, rendered) {
  const reject = reason => { chatGPTFirstUserExpansionAdmissionFailure = reason; return null; };
  if (input.suppressFirstUserExpansionClaim === true) return reject('suppressed');
  if (input.action !== 'inspect') return reject('action');
  if (input.allowBoundFirstUserExpansion !== true && input.allowProvisionalFirstUserExpansion !== true) return reject('binding');
  if (input.allowBoundFirstUserRemountRefresh === true) return reject('binding');
  if (globalThis.__computaModelBoundFirstExpansion != null) return reject('claim_spent');
  const state = globalThis.__computaChatSubmissionState;
  const pendingPrivate = input.allowProvisionalFirstUserExpansion === true
    && state?.pending?.sequence === 1 && state.pending.phase === 'send_claimed' && state.lastVerified == null;
  const record = pendingPrivate ? state.pending : state?.lastVerified;
  const predecessor = pendingPrivate ? globalThis.__computaModelFirstExpansion : null;
  const oldRoot = pendingPrivate ? predecessor?.root : record?.root, oldBody = pendingPrivate ? predecessor?.body : record?.body;
  const prompt = globalThis.__computaModelFirstPrompt, marker = input.expectedFirstUserMarker;
  if (typeof marker !== 'string' || !/^[a-f0-9-]{36}$/i.test(marker)) return reject('marker');
  if (typeof prompt !== 'string' || prompt.length > 180_000
    || !prompt.endsWith(`\n\nComputa session marker: ${marker}`)) return reject('prompt');
  if (!websiteModelChoiceValid(input.firstUserExpansionModelChoice)) return reject('model_choice');
  const canonical = chatGPTSubmissionCanonical(prompt);
  if (!rendered || rendered.length >= canonical.length || !canonical.startsWith(rendered)
    || rendered.includes(`Computa session marker: ${marker}`)) return reject('text_prefix');
  // A private first proof may finish before native adopts it, then its display
  // can remount. Native's pending outbound hash and the private verified hash
  // must agree; this shares the same recovery budget with the bound phase.
  // If submission finalization crossed the first route, its pending record has
  // no physical pin yet. Only the successful initial display's detached nodes,
  // native-certified route and original live deadline can supply that witness.
  const candidate = { bound: true, provisional: input.allowProvisionalFirstUserExpansion === true,
    state, record, pendingPrivate, predecessor, userRootGap: chatGPTInvocationUserRootGap,
    deadline: chatGPTInvocationUserRootGap?.deadline ?? (pendingPrivate ? predecessor?.deadline : undefined), fingerprint: record?.fingerprint,
    remount: pendingPrivate || !!record && (record.root !== root || record.body !== body), oldRoot, oldBody,
    root, body, rendered, prompt, canonical, marker, clicked: false, outcome: 'claimed',
    document, owner: input.ownerToken, routeURL: input.expectedURL, modelChoice: input.firstUserExpansionModelChoice };
  const failure = chatGPTFirstUserExpansionContextFailure(candidate);
  return failure === null ? candidate : reject(failure);
}
let chatGPTFirstRouteModelFailureRule = 'none';
let chatGPTFirstRouteModelFailurePin = null;
let chatGPTFirstRouteModelFailureState = null;
let chatGPTFirstRouteModelFailurePicker = null;
function chatGPTFirstRouteModelPins(candidate) {
  // Preserve negative model history and physical picker continuity when URL
  // drift discarded a read. This is not fresh model evidence; the continued
  // invocation still performs the ordinary complete model proof.
  chatGPTFirstRouteModelFailureRule = 'none';
  const reject = (rule, value) => {
    if (value && chatGPTFirstRouteModelFailureRule === 'none') chatGPTFirstRouteModelFailureRule = rule;
    return value;
  };
  const pin = globalThis.__computaChatPresetPin;
  if (chatGPTComposerChoice(candidate.modelChoice)) return !!chatGPTComposerEvidence(candidate.modelChoice).modelEvidence;
  chatGPTFirstRouteModelFailurePin = pin;
  websiteChatDrainPinnedMutations(pin);
  const picker = websiteChatPickerState(), selected = pin && websiteChatPresetChoice(pin.selection?.family, pin.selection?.power);
  chatGPTFirstRouteModelFailurePicker = picker;
  chatGPTFirstRouteModelFailureState = Object.freeze({ triggerPresent: !!picker.trigger,
    triggerCount: picker.triggerCount, triggerCandidateCount: picker.triggerCandidates.length, pinHeaderPresent: !!pin?.headerTrigger });
  if (reject('model_pin_missing', !pin)
    || reject('model_pin_owner', pin.owner !== candidate.owner)
    || reject('model_pin_document', pin.document !== document)
    || reject('model_pin_invalidated', pin.invalidated === true)
    || reject('model_selection_missing', !selected)
    || reject('model_selection_key', selected.key !== candidate.modelChoice.key)
    || reject('model_trigger_identity', picker.trigger !== pin.headerTrigger)
    || reject('model_trigger_missing', !picker.trigger)
    || reject('model_trigger_disabled', !picker.enabled(picker.trigger))
    || reject('model_duplicate', picker.duplicate)
    || reject('model_conflicting', picker.conflicting)
    || reject('model_indicator', picker.indicatorInvalid)
    || reject('model_selection_ambiguous', picker.selectionAmbiguous)
    || reject('model_navigation_ambiguous', picker.navigationAmbiguous)
    || reject('model_header_power', picker.headerPower && picker.headerPower.key !== pin.selection.power.key)
    || reject('model_slider_power', picker.semanticSlider && picker.semanticSlider.getAttribute('aria-valuenow')
      !== String(websiteChatPowers.findIndex(power => power.key === pin.selection.power.key)))
    || reject('model_checked_family', picker.checkedFamily && picker.checkedFamily.key !== pin.selection.family.key)) return false;
  return true;
}
function chatGPTFirstRouteModelRemount(candidate) {
  const pin = chatGPTFirstRouteModelFailurePin, picker = chatGPTFirstRouteModelFailurePicker;
  const diagnostic = {};
  const fail = rule => { chatGPTFirstRouteModelFailureRule = rule; return null; };
  if (chatGPTFirstRouteModelFailureRule !== 'model_trigger_identity') return null;
  if (globalThis.__computaChatPresetPin !== pin) return fail('model_remount_pin_changed');
  if (candidate.routeModelRemount && !chatGPTBoundRouteModelRemountIntact(candidate))
    return fail('model_remount_pending_replaced');
  // Retain negative history of this exact successor. Only the existing fresh
  // full model read can transfer the original header pin.
  if (!websiteChatClaimProvisionalHeader(pin, picker, diagnostic))
    return fail(diagnostic.rule === 'pending_invalidated' ? 'model_pin_invalidated' : 'model_remount_' + diagnostic.rule);
  return { pin, pending: pin.provisionalHeader };
}
// While native's first submission is pending, its dispatched outbound hash
// can retain a completed display across the second route edge. Either no
// first-message pin exists yet, or the existing private pin must match that
// same hash. This witness grants no proof, response or extra display attempt.
function chatGPTPendingFirstRouteDiscard(candidate, fingerprint, stage) {
  const state = candidate?.state, record = candidate?.record, predecessor = candidate?.predecessor;
  const pinned = globalThis.__computaModelFirstProof;
  let initialModeRule = null, pendingModeRule = null;
  const modeCheck = (mode, rule, value) => {
    if (!value) { if (mode === 'initial' && !initialModeRule) initialModeRule = rule; if (mode === 'pending' && !pendingModeRule) pendingModeRule = rule; }
    return value;
  };
  const initial = modeCheck('initial', 'initial_candidate', candidate === chatGPTInitialRouteRecovery)
    && modeCheck('initial', 'initial_flag', candidate?.initialRoute === true)
    && modeCheck('initial', 'initial_provisional', candidate.provisional !== true)
    && modeCheck('initial', 'initial_pending_private', candidate.pendingPrivate !== true)
    && modeCheck('initial', 'initial_private_pin', pinned == null);
  const pendingPrivate = modeCheck('pending', 'pending_flag', candidate?.pendingPrivate === true)
    && modeCheck('pending', 'pending_provisional', candidate.provisional === true)
    && modeCheck('pending', 'pending_initial_route', candidate.initialRoute !== true)
    && modeCheck('pending', 'pending_remount', candidate.remount === true)
    && modeCheck('pending', 'pending_private_marker', pinned?.marker === candidate.marker)
    && modeCheck('pending', 'pending_private_fingerprint', pinned?.fingerprint === fingerprint);
  const reject = (rule, value) => {
    try {
      if (value && candidate && candidate.pendingRouteRuleInvocation !== websiteChatInvocationLease) {
        candidate.pendingRouteRule = rule; candidate.pendingRouteRuleInvocation = websiteChatInvocationLease;
      }
    } catch { }
    return value;
  };
  if (reject('candidate_absent', !candidate)
    || reject('candidate_current', candidate !== globalThis.__computaModelBoundFirstExpansion)
    || reject('candidate_bound', !candidate.bound)
    || reject(candidate.pendingPrivate === true ? pendingModeRule : initialModeRule, !(initial || pendingPrivate))
    || reject('candidate_verified', candidate.verified === true)
    || reject('route_discard_present', candidate.routeDiscard) || reject('route_edges_present', candidate.routeContinuationEdges)
    || reject('context_failure_present', candidate.contextFailure) || reject('model_failure_present', candidate.modelFailure)
    || reject('candidate_outcome', candidate.outcome !== 'expanded') || reject('candidate_clicked', candidate.clicked !== true)
    || reject('action', input.action !== 'inspect') || reject('binding_permission', input.allowFirstUserBinding !== true)
    || reject('expansion_permission', input.allowFirstUserExpansion !== true)
    || reject('provisional_permission', input.allowProvisionalFirstUserExpansion !== true)
    || reject('bound_permission', input.allowBoundFirstUserExpansion === true)
    || reject('refresh_permission', input.allowBoundFirstUserRemountRefresh === true)
    || reject('suppressed', input.suppressFirstUserExpansionClaim === true)
    || reject('native_first_pin', input.expectedFirstUserFingerprint != null)) return null;
  chatGPTSubmissionContext(state);
  const context = chatGPTSubmissionContextFailure, edges = input.firstUserExpansionRouteContinuation;
  if (reject('state_absent', !state) || reject('context_state', context?.state !== state)
    || reject('context_url', context.checks.urlMatches !== false)
    || reject('context_non_url', !chatGPTSubmissionContextCheckKeys.slice(0, chatGPTSubmissionContextCheckKeys.indexOf('urlMatches'))
      .every(key => context.checks[key] === true))
    || reject('url_unchanged', document.URL === input.expectedURL) || reject('from_url', candidate.routeURL !== input.expectedURL)
    || reject('document', candidate.document !== document) || reject('owner', candidate.owner !== input.ownerToken)
    || reject('pending_record', state.pending !== record) || reject('last_verified', state.lastVerified != null)
    || reject('pending_phase', record?.phase !== 'send_claimed') || reject('record_sequence', record.sequence !== 1)
    || reject('native_adopted', record.nativeFirstPinned === true) || reject('record_root', record.root != null)
    || reject('record_body', record.body != null) || reject('record_replacement', record.replacement != null)
    || reject('record_document', record.document !== document) || reject('record_owner', record.owner !== candidate.owner)
    || reject('state_marker', state.firstMarker !== candidate.marker) || reject('submission_sequence', input.submissionSequence !== 1)
    || reject('submission_marker', input.submissionMarker !== candidate.marker) || reject('record_marker', record.marker !== candidate.marker)
    || reject('expected_marker', input.expectedFirstUserMarker !== candidate.marker)
    || reject('private_marker', globalThis.__computaModelFirstMarker !== candidate.marker)
    || reject('submitted', globalThis.__computaModelFirstSubmitted !== true) || reject('submission_count', globalThis.__computaModelLastSubmissionCount !== 0)
    || reject('prompt', globalThis.__computaModelFirstPrompt !== candidate.prompt) || reject('record_canonical', record.canonical !== candidate.canonical)
    || reject('expanded_canonical', candidate.expandedText !== candidate.canonical) || reject('candidate_fingerprint', candidate.fingerprint !== fingerprint)
    || reject('record_fingerprint', record.fingerprint !== fingerprint) || reject('submission_pins', !chatGPTSubmissionPins(record))
    || reject('predecessor_absent', !predecessor) || reject('predecessor_current', predecessor !== globalThis.__computaModelFirstExpansion)
    || reject('predecessor_context', predecessor.contextFailure) || reject('predecessor_model', predecessor.modelFailure)
    || reject('predecessor_outcome', predecessor.outcome !== 'expanded') || reject('predecessor_clicked', predecessor.clicked !== true)
    || reject('predecessor_expanded_canonical', predecessor.expandedText !== candidate.canonical)
    || reject('predecessor_canonical', predecessor.canonical !== candidate.canonical) || reject('predecessor_prompt', predecessor.prompt !== candidate.prompt)
    || reject('predecessor_marker', predecessor.marker !== candidate.marker) || reject('predecessor_document', predecessor.document !== document)
    || reject('predecessor_owner', predecessor.owner !== candidate.owner) || reject('old_root', candidate.oldRoot !== predecessor.root)
    || reject('old_body', candidate.oldBody !== predecessor.body) || reject('deadline_same', candidate.deadline !== predecessor.deadline)
    || reject('deadline_finite', !Number.isFinite(candidate.deadline)) || reject('deadline_expired', Date.now() > candidate.deadline)
    || reject('edges_array', !Array.isArray(edges)) || reject('edges_count', edges.length !== 1)
    || reject('edges_keys', Object.keys(edges).join(',') !== '0') || reject('edge_absent', !edges[0])
    || reject('edge_array', Array.isArray(edges[0])) || reject('edge_keys', Object.keys(edges[0]).sort().join(',') !== 'fromURL,toURL')
    || reject('edge_from', edges[0].fromURL !== predecessor.routeURL) || reject('edge_to', edges[0].toURL !== candidate.routeURL)
    || reject('edge_unchanged', edges[0].fromURL === edges[0].toURL) || reject('conversation_identity', input.expectedConversationIdentity)
    || reject('conversation_route', input.expectedConversation) || reject('state_model', !websiteModelChoiceEqual(state.modelChoice, candidate.modelChoice))
    || reject('predecessor_model_choice', !websiteModelChoiceEqual(predecessor.modelChoice, candidate.modelChoice))
    || reject('expected_model', !websiteModelChoiceEqual(input.expectedModelChoice, candidate.modelChoice))
    || reject('expansion_model', !websiteModelChoiceEqual(input.firstUserExpansionModelChoice, candidate.modelChoice))
    || reject('product', !chatGPTProductModeProof()) || reject('temporary', !chatGPTTemporaryVerified())) return null;
  const modelPins = chatGPTFirstRouteModelPins(candidate);
  if (reject('model_pins', !modelPins && (!(initial || pendingPrivate) || chatGPTFirstRouteModelFailureRule !== 'model_trigger_identity'))) return null;
  const roots = chatGPTMessageRoots('user'), root = roots[0], body = root && chatGPTUserBody(root);
  try { candidate.pendingRouteNodes = { invocation: websiteChatInvocationLease, currentNodesObserved: true,
    currentRootMatches: root === candidate.root, currentBodyMatches: body === candidate.body }; } catch { }
  if (reject('user_count', roots.length !== 1) || reject('current_root', root !== candidate.root) || reject('current_body', body !== candidate.body)
    || reject('root_connected', !root?.isConnected) || reject('body_connected', !body?.isConnected)
    || reject('body_canonical', normalizedFirstBody(body) !== candidate.canonical)
    || (candidate.remount ? reject('old_root_detached', candidate.oldRoot?.isConnected !== false)
      || reject('old_body_detached', candidate.oldBody?.isConnected !== false) || reject('root_replaced', root === candidate.oldRoot)
      || reject('body_replaced', body === candidate.oldBody)
      : reject('root_same', root !== candidate.oldRoot) || reject('body_same', body !== candidate.oldBody))) return null;
  // Neither admitted pending mode has accepted submission proof yet. Complete
  // every body/route check before retaining the same bounded header witness.
  if (!modelPins) {
    const remount = chatGPTFirstRouteModelRemount(candidate);
    if (reject('model_pins', !remount)) return null;
    candidate.routeModelPin = remount.pin;
    candidate.routeModelRemount = remount.pending;
  }
  // Retain the already certified first edge; the existing continuation consumes
  // only its second edge. Neither the two-edge budget nor deadline is renewed.
  candidate.routeContinuationEdges = edges.map(edge => Object.freeze({ ...edge }));
  candidate.routeDiscard = Object.freeze({ fromURL: input.expectedURL, toURL: document.URL, stage });
  return chatGPTWithRecoveryLifecycle({ error: 'document_changed', detail: 'model_read_context' });
}
const chatGPTPendingRouteDiagnosticRules = Object.freeze([
  "not_checked", "candidate_absent", "candidate_current", "candidate_bound",
  "candidate_verified", "route_discard_present", "route_edges_present", "context_failure_present",
  "model_failure_present", "candidate_outcome", "candidate_clicked", "action",
  "binding_permission", "expansion_permission", "provisional_permission", "bound_permission",
  "refresh_permission", "suppressed", "native_first_pin", "state_absent",
  "context_state", "context_url", "context_non_url", "url_unchanged",
  "from_url", "document", "owner", "pending_record",
  "last_verified", "pending_phase", "record_sequence", "native_adopted",
  "record_root", "record_body", "record_replacement", "record_document",
  "record_owner", "state_marker", "submission_sequence", "submission_marker",
  "record_marker", "expected_marker", "private_marker", "submitted",
  "submission_count", "prompt", "record_canonical", "expanded_canonical",
  "candidate_fingerprint", "record_fingerprint", "submission_pins", "predecessor_absent",
  "predecessor_current", "predecessor_context", "predecessor_model", "predecessor_outcome",
  "predecessor_clicked", "predecessor_expanded_canonical", "predecessor_canonical", "predecessor_prompt",
  "predecessor_marker", "predecessor_document", "predecessor_owner", "old_root",
  "old_body", "deadline_same", "deadline_finite", "deadline_expired",
  "edges_array", "edges_count", "edges_keys", "edge_absent",
  "edge_array", "edge_keys", "edge_from", "edge_to",
  "edge_unchanged", "conversation_identity", "conversation_route", "state_model",
  "predecessor_model_choice", "expected_model", "expansion_model", "product",
  "temporary", "model_pins", "user_count", "current_root",
  "current_body", "root_connected", "body_connected", "body_canonical",
  "old_root_detached", "old_body_detached", "root_replaced", "body_replaced",
  "root_same", "body_same", "initial_candidate", "initial_flag",
  "initial_provisional", "initial_pending_private", "initial_private_pin", "pending_flag",
  "pending_provisional", "pending_initial_route", "pending_remount", "pending_private_marker",
  "pending_private_fingerprint"
]);

// A route crossing after display completion is a discarded read, not a new
// display attempt. Retain only an exact, native-bound physical candidate. This
// witness grants no response, replacement receipt, or retry; the next call must
// present the native-certified route edge and repeat the complete proof.
// First rejected operand only; diagnostics never supply ownership authority.
let chatGPTBoundRouteFailureRule = 'not_attempted';
let chatGPTBoundRouteFailureStage = null, chatGPTBoundRouteFailureCandidate = null;
// A privately verified first record can precede native adoption. Its original
// physical pins remain authoritative until the replacement's fresh full read.
function chatGPTProvisionalRecoveryRecord(candidate, state) {
  const record = candidate?.record;
  return candidate?.provisional === true && candidate.pendingPrivate !== true
    && candidate.remount === true && candidate.awaitingNativeRefresh !== true
    && state?.pending == null && state?.lastVerified === record
    && record?.phase === 'verified' && record.replacement == null
    && record.root === candidate.oldRoot && record.body === candidate.oldBody
    && candidate.oldRoot?.isConnected === false && candidate.oldBody?.isConnected === false;
}
function chatGPTProvisionalRoutePrefix(candidate) {
  const edges = input.firstUserExpansionRouteContinuation, first = globalThis.__computaModelFirstExpansion;
  return Array.isArray(edges) && edges.length === 1 && Object.keys(edges).join(',') === '0'
    && edges[0] && typeof edges[0] === 'object' && !Array.isArray(edges[0])
    && Object.keys(edges[0]).sort().join(',') === 'fromURL,toURL'
    && typeof edges[0].fromURL === 'string' && typeof edges[0].toURL === 'string'
    && edges[0].fromURL !== edges[0].toURL && edges[0].fromURL !== document.URL
    && edges[0].toURL === input.expectedURL && edges[0].toURL === candidate.routeURL
    && first?.outcome === 'expanded' && first.contextFailure == null && first.clicked === true
    && first.routeURL === edges[0].fromURL && first.document === document && first.owner === candidate.owner
    && first.prompt === candidate.prompt && first.canonical === candidate.canonical
    && first.expandedText === candidate.canonical && first.marker === candidate.marker
    && first.root === candidate.oldRoot && first.body === candidate.oldBody;
}
function chatGPTBoundFirstRouteDiscard(candidate, fingerprint, stage, certifiedDiscard = null) {
  chatGPTBoundRouteFailureRule = 'none';
  chatGPTBoundRouteFailureStage = stage; chatGPTBoundRouteFailureCandidate = candidate;
  const reject = (rule, value) => {
    if (value && chatGPTBoundRouteFailureRule === 'none') chatGPTBoundRouteFailureRule = rule;
    return value;
  };
  let receiptRule = 'none';
  const receiptCheck = (rule, value) => { if (!value && receiptRule === 'none') receiptRule = rule; return value; };
  const state = candidate?.state, record = candidate?.record, pinned = globalThis.__computaModelFirstProof;
  const provisional = candidate?.provisional === true;
  // The replacement helper may install its one certificate just before this
  // caller resumes on a promoted URL. Preserve that exact unclaimed receipt
  // for native's existing fresh-read handoff, never manufacture another one.
  const returningReceipt = receiptCheck('return_result', certifiedDiscard?.error === 'first_user_observation_replaced')
    && receiptCheck('return_remount', candidate?.remount === true)
    && receiptCheck('return_awaiting', candidate.awaitingNativeRefresh === true)
    && receiptCheck('return_unclaimed', candidate.refreshClaimed !== true)
    && receiptCheck('return_grant', input.allowBoundFirstUserRemountRefresh !== true)
    && receiptCheck('return_receipt', candidate.replacementReceipt != null)
    && receiptCheck('return_retained', record?.replacement === candidate.replacementReceipt)
    && receiptCheck('return_document', candidate.replacementReceipt.document === document)
    && receiptCheck('return_owner', candidate.replacementReceipt.owner === candidate.owner)
    && receiptCheck('return_root', candidate.replacementReceipt.root === candidate.root)
    && receiptCheck('return_body', candidate.replacementReceipt.body === candidate.body)
    && receiptCheck('return_old_root', candidate.replacementReceipt.oldRoot === candidate.oldRoot)
    && receiptCheck('return_old_body', candidate.replacementReceipt.oldBody === candidate.oldBody);
  if (certifiedDiscard != null && !returningReceipt) { chatGPTBoundRouteFailureRule = receiptRule; return null; }
  const roots = chatGPTMessageRoots('user');
  const root = roots[0], body = root && chatGPTUserBody(root);
  // Display recovery can start on the originally verified nodes, then cross
  // the route either before or during their one physical replacement. This
  // witness retains no response or replacement authority. The native route
  // edge and the next full read must still hash the exact current body; a
  // replacement additionally needs the ordinary certificate and fresh read.
  const sameNodeRecovery = candidate?.remount === false
    && candidate.root === record?.root && candidate.body === record?.body
    && candidate.oldRoot === record?.root && candidate.oldBody === record?.body;
  const lateRemount = sameNodeRecovery && candidate.root?.isConnected === false
    && candidate.body?.isConnected === false && root !== candidate.root && body !== candidate.body;
  let bodyRule = 'none';
  const bodyCheck = (rule, value) => { if (!value && bodyRule === 'none') bodyRule = rule; return value; };
  const currentBodyIntact = bodyCheck('body_count', roots.length === 1)
    && bodyCheck('body_root_connected', root?.isConnected === true)
    && bodyCheck('body_connected', body?.isConnected === true)
    && bodyCheck('body_identity', lateRemount || root === candidate?.root && body === candidate?.body)
    && bodyCheck('body_canonical', normalizedFirstBody(body) === candidate?.canonical);
  if (reject('candidate_missing', !candidate)
    || reject('candidate_current', candidate !== globalThis.__computaModelBoundFirstExpansion)
    || reject('bound', !candidate.bound)
    || reject('provisional', provisional && !chatGPTProvisionalRecoveryRecord(candidate, state))
    || reject('initial_route', candidate.initialRoute)
    || reject('pending_private', candidate.pendingPrivate)
    || reject('recovery_shape', !candidate.remount && !sameNodeRecovery)
    || reject('unconsumed_route', candidate.routeDiscard && candidate.routeDiscardConsumed !== candidate.routeDiscard)
    || reject('route_budget', (candidate.routeContinuationEdges?.length || 0) >= 2
      || provisional && (candidate.routeContinuationEdges != null || !chatGPTProvisionalRoutePrefix(candidate)))
    || reject('model_failure', candidate.modelFailure)
    || reject('context_failure', candidate.contextFailure)
    || reject('outcome', candidate.outcome !== 'expanded')
    || reject('clicked', candidate.clicked !== true)
    || reject('deadline_finite', !Number.isFinite(candidate.deadline))
    || reject('deadline_expired', Date.now() > candidate.deadline)
    || reject('action', input.action !== 'inspect')
    || reject('bound_permission', provisional ? input.allowBoundFirstUserExpansion === true : input.allowBoundFirstUserExpansion !== true)
    || reject('refresh_permission', !returningReceipt && (input.allowBoundFirstUserRemountRefresh === true) !== (candidate.awaitingNativeRefresh === true))
    || reject('suppressed', input.suppressFirstUserExpansionClaim === true)
    || reject('binding_permission', provisional ? input.allowFirstUserBinding !== true : input.allowFirstUserBinding !== false)
    || reject('expansion_permission', provisional ? input.allowFirstUserExpansion !== true : input.allowFirstUserExpansion === true)
    || reject('provisional_permission', provisional ? input.allowProvisionalFirstUserExpansion !== true : input.allowProvisionalFirstUserExpansion === true)
    || reject('frame', window !== window.top)
    || reject('provider', input.provider !== 'chatgpt')
    || reject('origin', location.origin !== 'https://chatgpt.com')
    || reject('document', candidate.document !== document)
    || reject('owner', candidate.owner !== input.ownerToken)
    || reject('global_owner', globalThis.__computaModelOwner !== candidate.owner)
    || reject('lease_missing', websiteChatInvocationLease == null)
    || reject('lease_current', globalThis.__computaChatActiveInvocation !== websiteChatInvocationLease)
    || reject('from_url', candidate.routeURL !== input.expectedURL)
    || reject('url_unchanged', document.URL === input.expectedURL)
    || reject('state_missing', !state)
    || reject('state_current', state !== globalThis.__computaChatSubmissionState)
    || reject('state_revoked', state.revoked)
    || reject('state_document', state.document !== document)
    || reject('state_owner', state.owner !== candidate.owner)
    || reject('state_marker', state.firstMarker !== candidate.marker)
    || reject('pending', state.pending != null)
    || reject('last_verified', state.lastVerified !== record)
    || reject('record_phase', record?.phase !== 'verified')
    || reject('record_sequence', record.sequence !== 1)
    || reject('record_document', record.document !== document)
    || reject('record_owner', record.owner !== candidate.owner)
    || (candidate.awaitingNativeRefresh === true
      ? reject('receipt_claim', !candidate.refreshClaimed && !returningReceipt)
        || reject('receipt_identity', record.replacement !== candidate.replacementReceipt)
        || reject('receipt_missing', !candidate.replacementReceipt)
      : reject('receipt_unexpected', record.replacement != null))
    || reject('old_root_pin', record.root !== candidate.oldRoot)
    || reject('old_body_pin', record.body !== candidate.oldBody)
    || (candidate.remount && (reject('old_root_connected', candidate.oldRoot?.isConnected !== false)
      || reject('old_body_connected', candidate.oldBody?.isConnected !== false)
      || reject('new_root_identity', candidate.root === candidate.oldRoot)
      || reject('new_body_identity', candidate.body === candidate.oldBody)))
    || reject(bodyRule, !currentBodyIntact)
    || reject('submitted', globalThis.__computaModelFirstSubmitted !== true)
    || reject('submission_count', globalThis.__computaModelLastSubmissionCount !== 0)
    || reject('prompt', globalThis.__computaModelFirstPrompt !== candidate.prompt)
    || reject('marker', globalThis.__computaModelFirstMarker !== candidate.marker)
    || reject('expanded_text', candidate.expandedText !== candidate.canonical)
    || reject('record_canonical', record.canonical !== candidate.canonical)
    || reject('record_fingerprint', record.fingerprint !== fingerprint)
    || reject('candidate_fingerprint', candidate.fingerprint !== fingerprint)
    || reject('native_fingerprint', provisional
      ? input.expectedFirstUserFingerprint != null || record.nativeFirstPinned === true
      : input.expectedFirstUserFingerprint !== fingerprint)
    || reject('private_fingerprint', pinned?.fingerprint !== fingerprint)
    || reject('private_marker', pinned.marker !== candidate.marker)
    || reject('native_marker', input.expectedFirstUserMarker !== candidate.marker)
    || reject('submission_sequence', input.submissionSequence !== 1)
    || reject('submission_marker', input.submissionMarker !== record.marker)
    || reject('record_marker', record.marker !== candidate.marker)
    || reject('submission_pins', !chatGPTSubmissionPins(record))
    || reject('state_model', !websiteModelChoiceEqual(state.modelChoice, candidate.modelChoice))
    || reject('expected_model', !websiteModelChoiceEqual(input.expectedModelChoice, candidate.modelChoice))
    || reject('expansion_model', !websiteModelChoiceEqual(input.firstUserExpansionModelChoice, candidate.modelChoice))
    || reject('product', !chatGPTProductModeProof())
    || reject('temporary', !chatGPTTemporaryVerified())) return null;
  if (provisional) {
    chatGPTSubmissionContext(state);
    const context = chatGPTSubmissionContextFailure;
    if (reject('context_failure', context?.state !== state || context.checks.urlMatches !== false
      || !chatGPTSubmissionContextCheckKeys.slice(0, chatGPTSubmissionContextCheckKeys.indexOf('urlMatches'))
        .every(key => context.checks[key] === true))) return null;
  }
  let modelRemount = null;
  if (!chatGPTFirstRouteModelPins(candidate)) {
    modelRemount = chatGPTFirstRouteModelRemount(candidate);
    if (!modelRemount) { reject(chatGPTFirstRouteModelFailureRule, true); return null; }
  }
  // Any non-route conversation identity remains a hard boundary. Route-only
  // lineage is independently checked against the original URL by native.
  if (reject('conversation_identity', input.expectedConversationIdentity)) return null;
  if (input.expectedConversation) {
    try {
      const old = new URL(input.expectedURL);
      if (reject('conversation_route', input.expectedConversation !== old.origin + decodeURIComponent(old.pathname).replace(/\/$/, ''))) return null;
    } catch { chatGPTBoundRouteFailureRule = 'conversation_url'; return null; }
  }
  if (lateRemount) {
    // Retain only this observed successor to both detached original nodes.
    // Do not change the verified record, create a certificate, mark recovery
    // verified, repeat expansion, or renew its existing deadline.
    candidate.remount = true;
    candidate.root = root; candidate.body = body;
  }
  if (modelRemount) {
    candidate.routeModelPin = modelRemount.pin;
    candidate.routeModelRemount = modelRemount.pending;
    // A completed display is not proof of its replacement header. Keep the
    // original deadline and full-model requirement through the fresh read.
    if (provisional) candidate.verified = false;
  }
  // No new witness or claim: native already knows how to carry this discarded
  // certificate across its bounded route chain and require a fresh full proof.
  if (returningReceipt) return certifiedDiscard;
  if (provisional) candidate.routeContinuationEdges = input.firstUserExpansionRouteContinuation.map(edge => Object.freeze({ ...edge }));
  candidate.routeDiscard = Object.freeze({ fromURL: input.expectedURL, toURL: document.URL, stage });
  return chatGPTWithRecoveryLifecycle({ error: 'document_changed', detail: 'model_read_context' });
}
// Both a discarded certification and a completed replacement receipt consume
// the same native-certified route suffix. The two-edge navigation budget is
// independent of the one display click and one replacement-read handoff.
function chatGPTBoundRouteModelRemountIntact(candidate) {
  const pending = candidate?.routeModelRemount;
  if (!pending) return true;
  const pin = globalThis.__computaChatPresetPin;
  return pin === candidate.routeModelPin && pin?.provisionalHeader === pending
    && (!pending.completed || pin.headerTrigger === pending.header);
}
function chatGPTConsumeBoundFirstRoute(candidate, witness = null) {
  if (!chatGPTBoundRouteModelRemountIntact(candidate)) return false;
  const start = chatGPTFirstUserExpansionRouteStart(candidate), edges = input.firstUserExpansionRouteContinuation;
  // This provisional discard retained the first native edge. Its continuation
  // must carry that exact prefix and one second edge, without resetting either.
  if (candidate.provisional && candidate.routeContinuationEdges?.length === 1
    && (start !== 1 || edges?.length !== 2
      || edges[0].fromURL !== candidate.routeContinuationEdges[0].fromURL
      || edges[0].toURL !== candidate.routeContinuationEdges[0].toURL)) return false;
  if (start < 0 || (candidate.routeContinuationEdges?.length || 0) + edges.length - start > 2
    || witness && (edges[start].fromURL !== witness.fromURL || edges[start].toURL !== witness.toURL)) return false;
  candidate.routeContinuationEdges = [...(candidate.routeContinuationEdges || []), ...edges.slice(start)];
  candidate.routeURL = input.expectedURL;
  return true;
}
function chatGPTContinueBoundFirstRoute(candidate) {
  const witness = candidate.routeDiscard, unused = candidate.routeDiscardConsumed !== witness;
  candidate.routeDiscardConsumed = witness;
  if (!unused || !witness || candidate.verified === true || candidate.outcome !== 'expanded'
    || candidate.modelFailure || candidate.contextFailure
    || !Number.isFinite(candidate.deadline) || Date.now() > candidate.deadline
    || (input.allowBoundFirstUserRemountRefresh === true) !== (candidate.awaitingNativeRefresh === true)
    || !chatGPTFirstUserExpansionContext(candidate)
    || candidate.expandedText !== candidate.canonical || normalizedFirstBody(candidate.body) !== candidate.canonical) return false;
  return chatGPTConsumeBoundFirstRoute(candidate, witness);
}
async function chatGPTCertifyBoundFirstRemount(candidate, fingerprint) {
  // The former nodes were fully verified on the previous read. They remain
  // the record's authority until this exact replacement has complete bytes,
  // a current model proof, and the existing full-hash discard certificate.
  // A prefix authorizes only the bounded display click, never this receipt.
  chatGPTBoundRouteFailureRule = 'not_attempted';
  const model = await websiteModelReadEvidence('chatgpt', candidate.modelChoice, null,
    { scope: 'action_precheck', action: input.action });
  if (model.error) {
    const discarded = model.error === 'document_changed'
      ? chatGPTBoundFirstRouteDiscard(candidate, fingerprint, 'model_read') : null;
    if (discarded) return discarded;
    chatGPTLatchExpansionModelFailure(candidate, model);
    chatGPTLatchCertificateFailure(candidate, 'model_read', 'model_error', 'not_checked', model);
    return null;
  }
  const modelContext = chatGPTFirstUserExpansionContextFailure(candidate);
  if (modelContext !== null || normalizedFirstBody(candidate.body) !== candidate.canonical) {
    const result = chatGPTBoundFirstRouteDiscard(candidate, fingerprint, 'model_read');
    if (!result) chatGPTLatchCertificateFailure(candidate, 'model_context', modelContext !== null ? 'context' : 'body', modelContext);
    return result;
  }
  const discarded = await chatGPTFirstReplacementObservation({ ...input, expectedModelChoice: candidate.modelChoice }, 1,
    { root: candidate.oldRoot, body: candidate.oldBody, text: candidate.canonical },
    { roots: () => chatGPTMessageRoots('user'), body: chatGPTUserBody, text: normalizedFirstBody,
      identity: () => null, temporary: chatGPTTemporaryVerified });
  const receipt = candidate.record.replacement;
  let receiptFailure = 'none';
  const rejectReceipt = (rule, value) => { if (value && receiptFailure === 'none') receiptFailure = rule; return value; };
  if (rejectReceipt('replacement_result', discarded?.error !== 'first_user_observation_replaced')
    || rejectReceipt('receipt_absent', !receipt)
    || rejectReceipt('receipt_root', receipt.root !== candidate.root)
    || rejectReceipt('receipt_body', receipt.body !== candidate.body)
    || rejectReceipt('receipt_old_root', receipt.oldRoot !== candidate.oldRoot)
    || rejectReceipt('receipt_old_body', receipt.oldBody !== candidate.oldBody)) {
    const result = chatGPTBoundFirstRouteDiscard(candidate, fingerprint, 'replacement_hash');
    if (!result) chatGPTLatchCertificateFailure(candidate, 'replacement_observation', receiptFailure, 'not_checked', discarded);
    return result;
  }
  candidate.replacementReceipt = receipt;
  candidate.awaitingNativeRefresh = true;
  const receiptContext = chatGPTFirstUserExpansionContextFailure(candidate);
  if (receiptContext !== null || normalizedFirstBody(candidate.body) !== candidate.canonical) {
    const routeDiscard = chatGPTBoundFirstRouteDiscard(candidate, fingerprint, 'replacement_hash', discarded);
    if (routeDiscard) return routeDiscard;
    candidate.refreshClaimed = true;
    chatGPTLatchCertificateFailure(candidate, 'receipt_context', receiptContext !== null ? 'context' : 'body', receiptContext, discarded);
    return null;
  }
  // Return no response or ownership proof. Only native's specifically granted
  // fresh inspect can consume this exact receipt; it cannot expand again.
  return discarded;
}
function chatGPTFirstUserExpansionCandidate(root, body, rendered) {
  const prompt = globalThis.__computaModelFirstPrompt, marker = input.expectedFirstUserMarker;
  const reject = reason => { chatGPTFirstUserExpansionAdmissionFailure = reason; return null; };
  if (input.suppressFirstUserExpansionClaim === true) return reject('suppressed');
  if (input.action !== 'inspect') return reject('action');
  if (input.allowFirstUserExpansion !== true || input.allowFirstUserBinding !== true) return reject('binding');
  if (input.expectedFirstUserFingerprint != null) return reject('native_pin');
  if (globalThis.__computaModelFirstProof != null) return reject('private_pin');
  if (globalThis.__computaModelFirstExpansion != null) return reject('claim_spent');
  if (ownedUserCount !== 1) return reject('user_count');
  if (globalThis.__computaModelFirstSubmitted !== true) return reject('submission');
  if (globalThis.__computaModelLastSubmissionCount !== 0) return reject('submission_count');
  if (typeof marker !== 'string' || !/^[a-f0-9-]{36}$/i.test(marker)
    || globalThis.__computaModelFirstMarker !== marker) return reject('marker');
  if (typeof prompt !== 'string' || prompt.length > 180_000
    || !prompt.endsWith(`\n\nComputa session marker: ${marker}`)) return reject('prompt');
  if (!websiteModelChoiceValid(input.firstUserExpansionModelChoice)) return reject('model_choice');
  const canonical = prompt.replace(/\r\n?/g, '\n').normalize('NFC').trim();
  if (!rendered || rendered.length >= canonical.length || !canonical.startsWith(rendered)
    || rendered.includes(`Computa session marker: ${marker}`)) return reject('text_prefix');
  const candidate = { root, body, rendered, prompt, canonical, marker, clicked: false, outcome: 'claimed',
    document, owner: input.ownerToken, routeURL: input.expectedURL, modelChoice: input.firstUserExpansionModelChoice };
  const contextFailure = chatGPTFirstUserExpansionContextFailure(candidate);
  return contextFailure === null ? candidate : reject(contextFailure);
}
function chatGPTFirstUserExpansionContextFailure(candidate) {
  if (candidate.userRootGap && (candidate.userRootGap.outcome !== 'returned'
    || candidate.deadline !== candidate.userRootGap.deadline || Date.now() >= candidate.deadline
    || candidate.userRootGap.record.userRootGap !== candidate.userRootGap)) return 'deadline';
  const roots = chatGPTMessageRoots('user');
  if (window !== window.top || candidate.document !== document) return 'frame';
  if (input.provider !== 'chatgpt') return 'provider';
  if (location.origin !== 'https://chatgpt.com') return 'origin';
  if (globalThis.__computaModelOwner !== candidate.owner || input.ownerToken !== candidate.owner) return 'owner';
  if (roots.length !== 1) return 'user_count';
  if (globalThis.__computaModelFirstSubmitted !== true) return 'submission';
  if (globalThis.__computaModelLastSubmissionCount !== 0) return 'submission_count';
  if (globalThis.__computaModelFirstMarker !== candidate.marker) return 'marker';
  if (globalThis.__computaModelFirstPrompt !== candidate.prompt) return 'prompt';
  if (candidate.bound ? !chatGPTBoundFirstUserExpansionPins(candidate) : globalThis.__computaModelFirstProof != null) return 'private_pin';
  if (!chatGPTProductModeProof()) return 'product';
  if (!chatGPTTemporaryVerified()) return 'temporary';
  if (roots[0] !== candidate.root || !candidate.root.isConnected) return 'root';
  if (!candidate.body.isConnected || chatGPTUserBody(candidate.root) !== candidate.body) return 'body';
  const cleanURL = location.origin + decodeURIComponent(location.pathname).replace(/\/$/, '');
  if (input.expectedConversation && cleanURL !== input.expectedConversation) return 'conversation_route';
  if (input.expectedConversationIdentity) {
    const identities = [...new Set([...document.querySelectorAll('[data-chatgpt-selection-conversation-id]')]
      .filter(node => node.isConnected && node.getClientRects().length > 0
        && getComputedStyle(node).visibility !== 'hidden' && !node.closest('[inert], [aria-hidden="true"]'))
      .map(node => node.getAttribute('data-chatgpt-selection-conversation-id')).filter(Boolean))];
    if (identities.length !== 1 || identities[0] !== input.expectedConversationIdentity) return 'conversation_identity';
  }
  // URL-only failure is continuable only after every other predicate passes.
  // The native route classifier, never this page, certifies the specific edge.
  if (document.URL !== input.expectedURL) return 'url';
  return null;
}
function chatGPTFirstUserExpansionContext(candidate) { return chatGPTFirstUserExpansionContextFailure(candidate) === null; }
function chatGPTFirstUserExpansionTextFacts(candidate, text) {
  if (typeof text !== 'string' || text.length > 180_200 || typeof candidate.canonical !== 'string'
    || candidate.canonical.length > 180_200 || typeof candidate.rendered !== 'string' || candidate.rendered.length > 180_200) return null;
  // The full message already permits differences within ASCII whitespace
  // runs. Apply precisely that same policy to its previously captured prefix.
  // Every other character and every whitespace boundary remains significant.
  const runs = value => value.replace(/[ \t\n]+/g, ' ');
  const actual = runs(text), expected = runs(candidate.canonical), prefix = runs(candidate.rendered);
  const prefixMatches = actual.startsWith(prefix), promptMatches = actual === expected;
  const markerLine = `Computa session marker: ${candidate.marker}`;
  const complete = actual.length > prefix.length && prefixMatches && promptMatches
    && text.split('\n').at(-1) === markerLine && text.split(markerLine).length === 2;
  const compatible = complete || prefixMatches && !text.includes(markerLine) && expected.startsWith(actual);
  return { complete, compatible, expansionTextAnalyzed: true, expansionClicked: candidate.clicked === true,
    expansionExactPrefixMatches: text.startsWith(candidate.rendered), expansionASCIIPrefixMatches: prefixMatches,
    expansionASCIIPromptMatches: promptMatches, expansionASCIIRenderedLength: actual.length,
    expansionASCIIPrefixLength: prefix.length, expansionASCIIPromptLength: expected.length };
}
function chatGPTFramedPayloadDiagnostic(expected, rendered) {
  const result = { payloadExpectedFrameUnique: false, payloadRenderedFrameUnique: false,
    payloadExpectedParsed: false, payloadRenderedParsed: false, payloadOutsideFrameMatches: false,
    payloadCompared: false, payloadParsedJSONEqual: false, payloadObjectKeyOrderChanged: false, payloadUnavailableReason: 'missing_frame',
    payloadMismatchField: 'none', payloadMismatchKind: 'none', payloadExpectedType: 'none', payloadRenderedType: 'none' };
  try {
    const begin = 'COMPLETE_RESPONSES_REQUEST_JSON:\n', end = '\nEND_COMPLETE_RESPONSES_REQUEST_JSON.';
    if (typeof expected !== 'string' || typeof rendered !== 'string' || expected.length > 180_200 || rendered.length > 180_200) {
      result.payloadUnavailableReason = 'bounds'; return result;
    }
    const frame = value => {
      if (typeof value !== 'string' || value.length > 180_200) return null;
      const start = value.indexOf(begin), finish = value.indexOf(end);
      if (start < 0 || finish < start + begin.length || value.indexOf(begin, start + begin.length) !== -1
        || value.indexOf(end, finish + end.length) !== -1) return null;
      let payload = value.slice(start + begin.length, finish);
      if (payload.startsWith('```\n') && payload.endsWith('\n```') && !payload.slice(4, -4).includes('`')) payload = payload.slice(4, -4);
      return { payload, before: value.slice(0, start), after: value.slice(finish + end.length) };
    };
    const left = frame(expected), right = frame(rendered);
    result.payloadExpectedFrameUnique = left !== null; result.payloadRenderedFrameUnique = right !== null;
    if (!left || !right) return result;
    result.payloadOutsideFrameMatches = left.before === right.before && left.after === right.after;
    result.payloadUnavailableReason = 'parse_failure';
    let expectedValue, renderedValue;
    try { expectedValue = JSON.parse(left.payload); result.payloadExpectedParsed = true; } catch { }
    try { renderedValue = JSON.parse(right.payload); result.payloadRenderedParsed = true; } catch { }
    if (!result.payloadExpectedParsed || !result.payloadRenderedParsed) return result;
    result.payloadUnavailableReason = 'bounds';
    const type = value => value === null ? 'null' : Array.isArray(value) ? 'array' : typeof value;
    let nodes = 0;
    const validate = (value, depth) => {
      if (++nodes > 8_192 || depth > 64) throw new Error('bounded');
      if (typeof value === 'number' && (!Number.isFinite(value) || Number.isInteger(value) && !Number.isSafeInteger(value))) {
        result.payloadUnavailableReason = 'number_precision';
        throw new Error('bounded');
      }
      if (Array.isArray(value)) { for (const item of value) validate(item, depth + 1); }
      else if (value !== null && typeof value === 'object') {
        const keys = Object.keys(value); if (keys.length > 8_192) throw new Error('bounded');
        for (const key of keys) validate(value[key], depth + 1);
      }
    };
    validate(expectedValue, 0); validate(renderedValue, 0);
    let mismatch = null, orderChanged = false;
    const field = key => ['instructions', 'input', 'tools', 'metadata'].includes(key) ? key : 'other';
    const record = (top, kind, expectedType, renderedType) => {
      mismatch ||= { payloadMismatchField: top, payloadMismatchKind: kind, payloadExpectedType: expectedType, payloadRenderedType: renderedType };
    };
    const compare = (a, b, top = 'other', depth = 0) => {
      const at = type(a), bt = type(b);
      if (at !== bt) { record(top, ['array', 'object'].includes(at) || ['array', 'object'].includes(bt) ? 'container_type' : 'leaf_type', at, bt); return; }
      if (at === 'array') {
        if (a.length !== b.length) record(top, 'array_length', at, bt);
        for (let i = 0; i < Math.min(a.length, b.length); i++) compare(a[i], b[i], top, depth + 1);
      } else if (at === 'object') {
        const ak = Object.keys(a), bk = Object.keys(b), owns = (value, key) => Object.prototype.hasOwnProperty.call(value, key);
        const sameKeys = ak.length === bk.length && ak.every(key => owns(b, key));
        if (sameKeys && ak.some((key, i) => key !== bk[i])) orderChanged = true;
        for (const key of ak) {
          const child = depth === 0 ? field(key) : top;
          if (!owns(b, key)) record(child, 'object_keys', type(a[key]), 'missing');
          else compare(a[key], b[key], child, depth + 1);
        }
        for (const key of bk) if (!owns(a, key)) record(depth === 0 ? field(key) : top, 'object_keys', 'missing', type(b[key]));
      } else if (!Object.is(a, b)) record(top, 'leaf_value', at, bt);
    };
    compare(expectedValue, renderedValue);
    // Parsed JSON equivalence is diagnostic only: JSON.parse resolves duplicate
    // keys and numeric lexemes. It cannot replace the original ownership proof.
    result.payloadCompared = true; result.payloadParsedJSONEqual = mismatch === null;
    result.payloadObjectKeyOrderChanged = orderChanged; result.payloadUnavailableReason = 'none';
    if (mismatch) Object.assign(result, mismatch);
    return result;
  } catch { return result; }
}
function chatGPTLiteralDOMDiagnostic(candidate, rendered) {
  const result = { literalDOMAvailable: false, literalDOMMatchesPrompt: false, literalDOMMatchesRendered: false,
    literalDOMLength: 0, literalDOMNodeCount: 0, literalDOMMaxDepth: 0, literalDOMParagraphCount: 0, literalDOMBRCount: 0, literalDOMLinkCount: 0,
    literalDOMUnavailableReason: 'read_failure', literalDOMFrameUnique: false, literalDOMFrameParsed: false,
    literalDOMPayloadCompared: false, literalDOMParsedJSONEqual: false, literalDOMPayloadUnavailableReason: 'unavailable' };
  try {
    // A fixed text/BR/paragraph stream diagnoses presentation only. It is not
    // a replacement ownership extractor, and unsupported markup grants none.
    const root = candidate.body, parts = [], children = root.childNodes;
    // Keep the exact physical body and count/validate both nodes. Only one
    // immediate DIV with no text, whitespace or comment siblings is logical
    // content; this diagnostic never changes the original ownership reader.
    const logicalRoot = root.nodeType === 1 && root.tagName === 'DIV' && children.length === 1
      && children[0].nodeType === 1 && children[0].tagName === 'DIV' ? children[0] : root;
    const fail = reason => { result.literalDOMUnavailableReason = reason; throw new Error('unavailable'); };
    const failureNode = (node, rule, reason = 'unsupported_markup') => {
      const tags = ['div', 'span', 'p', 'pre', 'code', 'button', 'section', 'article', 'a', 'strong', 'em', 'ol', 'ul', 'li', 'br', 'input', 'textarea'];
      const tag = value => !value || value.nodeType !== 1 ? 'none'
        : tags.includes(value.tagName?.toLowerCase()) ? value.tagName.toLowerCase() : 'other';
      Object.assign(result, { literalDOMFailureNodeKind: node.nodeType === 1 ? 'element' : node.nodeType === 8 ? 'comment' : 'other',
        literalDOMFailureTag: tag(node), literalDOMFailureParentTag: tag(node.parentElement), literalDOMFailureRule: rule });
      fail(reason);
    };
    const append = text => {
      if (typeof text !== 'string') fail('read_failure');
      if (result.literalDOMLength + text.length > 180_200) {
        result.literalDOMLength = 180_201; fail('character_budget');
      }
      parts.push(text); result.literalDOMLength += text.length;
    };
    const walk = (node, depth) => {
      result.literalDOMNodeCount = Math.min(result.literalDOMNodeCount + 1, 8_193);
      result.literalDOMMaxDepth = Math.max(result.literalDOMMaxDepth, Math.min(depth, 65));
      if (result.literalDOMNodeCount > 8_192) fail('node_budget');
      if (depth > 64) fail('depth_budget');
      if (node.nodeType === 3) { append(node.data); return; }
      if (node.nodeType !== 1) failureNode(node, 'node_type');
      if (node.closest('[inert]')) fail('inert_markup');
      const style = getComputedStyle(node);
      if (node.hidden || node.closest('[hidden], [aria-hidden="true"]') || style.display === 'none'
        || ['hidden', 'collapse'].includes(style.visibility)
        || node.tagName !== 'BR' && node.getClientRects().length === 0) fail('hidden_markup');
      // Diagnose the literal text of the observed inline anchor only. Its URL
      // and action semantics are never read, and this stream grants no proof.
      const role = node.getAttribute('role');
      const inlineLink = node.tagName === 'A' && node.parentElement?.tagName === 'P'
        && node.parentElement.parentElement === logicalRoot && logicalRoot.tagName === 'DIV'
        && (role === null || role === 'link');
      if (!inlineLink && ['BUTTON', 'INPUT', 'TEXTAREA', 'SELECT', 'OPTION', 'A', 'SUMMARY'].includes(node.tagName)
        || ['button', 'textbox', 'link', 'menuitem', 'slider', 'combobox'].includes(role) && !(inlineLink && role === 'link')
        || node.closest('[contenteditable="true"]')) failureNode(node, 'control', 'control_markup');
      if (!inlineLink && !['DIV', 'SPAN', 'P', 'BR'].includes(node.tagName)) failureNode(node, 'tag');
      if (node !== root && node !== logicalRoot && node.tagName === 'DIV') failureNode(node, 'nested_div');
      if (node.tagName === 'P' && node !== root && (node.parentElement !== logicalRoot || logicalRoot.tagName !== 'DIV')) failureNode(node, 'paragraph_parent');
      if (node.tagName === 'BR') { result.literalDOMBRCount++; append('\n'); return; }
      if (inlineLink) result.literalDOMLinkCount++;
      if (node.tagName === 'P') {
        result.literalDOMParagraphCount++;
        if (node !== root && parts.length) append('\n');
      }
      for (const child of node.childNodes) walk(child, depth + 1);
    };
    walk(root, 0);
    const normalize = value => value.replace(/\r\n?/g, '\n').normalize('NFC').trim();
    const text = normalize(parts.join(''));
    const payload = chatGPTFramedPayloadDiagnostic(candidate.canonical, text);
    result.literalDOMAvailable = true; result.literalDOMUnavailableReason = 'none';
    result.literalDOMMatchesPrompt = text === candidate.canonical;
    result.literalDOMMatchesRendered = typeof rendered === 'string' && text === normalize(rendered);
    result.literalDOMFrameUnique = payload.payloadRenderedFrameUnique;
    result.literalDOMFrameParsed = payload.payloadRenderedParsed;
    result.literalDOMPayloadCompared = payload.payloadCompared;
    result.literalDOMParsedJSONEqual = payload.payloadParsedJSONEqual;
    result.literalDOMPayloadUnavailableReason = payload.payloadUnavailableReason;
    return result;
  } catch { return result; }
}
function chatGPTLatchExpansionTextDiagnostic(candidate, text) {
  if (candidate.textDiagnostic) return;
  try {
    const facts = chatGPTFirstUserExpansionTextFacts(candidate, text);
    const payload = chatGPTFramedPayloadDiagnostic(candidate.canonical, text);
    const literalDOM = chatGPTLiteralDOMDiagnostic(candidate, text);
    if (!facts) { candidate.textDiagnostic = { expansionTextAnalyzed: false, expansionClicked: candidate.clicked === true, ...payload, ...literalDOM }; return; }
    const { complete, compatible, ...diagnostic } = facts;
    const actual = text.replace(/[ \t\n]+/g, ' '), expected = candidate.canonical.replace(/[ \t\n]+/g, ' ');
    const count = (value, predicate) => Math.min([...value].filter(predicate).length, 1_000);
    const unicodeSpace = value => /\p{White_Space}/u.test(value) && !/[ \t\n]/.test(value);
    const format = value => /\p{Cf}/u.test(value);
    let offset = 0;
    while (offset < actual.length && offset < expected.length && actual.codePointAt(offset) === expected.codePointAt(offset))
      offset += actual.codePointAt(offset) > 0xFFFF ? 2 : 1;
    const scalar = value => offset < value.length ? String.fromCodePoint(value.codePointAt(offset)) : '';
    const left = scalar(actual), right = scalar(expected);
    // A finite syntax vocabulary distinguishes rendering changes without
    // logging arbitrary content scalars, letters, digits or text fragments.
    const character = value => offset >= value.length ? 'end' : ({
      32: 'ascii_space', 33: 'exclamation', 34: 'double_quote', 35: 'hash', 36: 'dollar',
      38: 'ampersand', 39: 'apostrophe', 40: 'left_parenthesis', 41: 'right_parenthesis',
      42: 'asterisk', 45: 'hyphen', 46: 'period', 47: 'slash', 58: 'colon',
      60: 'less_than', 62: 'greater_than', 91: 'left_bracket', 92: 'backslash',
      93: 'right_bracket', 95: 'underscore', 96: 'backtick', 123: 'left_brace',
      125: 'right_brace', 126: 'tilde', 160: 'no_break_space', 8203: 'zero_width_space',
      8288: 'word_joiner', 65279: 'byte_order_mark',
    })[value.codePointAt(offset)] || 'other';
    const mismatch = diagnostic.expansionASCIIPromptMatches ? 'none' : !left || !right ? 'end'
      : format(left) || format(right) ? 'format' : unicodeSpace(left) || unicodeSpace(right) ? 'unicode_space'
        : left === ' ' || right === ' ' ? 'ascii_space'
          : /\p{P}/u.test(left) || /\p{P}/u.test(right) ? 'punctuation' : 'content';
    Object.assign(diagnostic, {
      expansionUnicodeSpaceCount: count(text, unicodeSpace), expansionExpectedUnicodeSpaceCount: count(candidate.canonical, unicodeSpace),
      expansionFormatCount: count(text, format), expansionExpectedFormatCount: count(candidate.canonical, format),
      expansionFirstMismatchClass: mismatch,
      ...(diagnostic.expansionASCIIPromptMatches ? {} : {
        expansionFirstMismatchOffset: offset,
        expansionFirstActualCharacter: character(actual),
        expansionFirstExpectedCharacter: character(expected),
      }) });
    candidate.textDiagnostic = { ...diagnostic, ...payload, ...literalDOM };
  } catch { /* A diagnostic cannot change admission or the original error. */ }
}

function chatGPTRejectFirstUserExpansion(candidate, outcome, contextFailure = null) {
  if (outcome === 'text_mismatch') {
    try {
      const raw = candidate.body.innerText || candidate.body.textContent || '';
      chatGPTLatchExpansionTextDiagnostic(candidate, typeof raw === 'string' && raw.length <= 180_200
        ? raw.replace(/\r\n?/g, '\n').normalize('NFC').trim() : null);
    } catch { /* Preserve the original failure if the physical body vanished. */ }
  }
  if (contextFailure) candidate.contextFailure = contextFailure;
  candidate.outcome = outcome;
  return false;
}
const chatGPTExpansionModelErrors = Object.freeze(['model_unverified', 'model_unavailable', 'model_mismatch',
  'document_changed', 'conversation_changed', 'product_mode_unverified', 'temporary_mode_unverified']);
function chatGPTLatchExpansionModelFailure(candidate, model) {
  // The helper already projects a bounded, content-free picker diagnostic.
  // Retain its first finite cause without changing the expansion rejection.
  try {
    if (candidate.modelFailure || !chatGPTExpansionModelErrors.includes(model.error)) return;
    candidate.modelFailure = { error: model.error };
    if (model.modelDiagnostic?.kind === 'model_picker_structure' && model.modelDiagnostic.provider === 'chatgpt'
      && JSON.stringify(model.modelDiagnostic).length <= 8_192)
      candidate.modelFailure.modelDiagnostic = model.modelDiagnostic;
  } catch { /* A diagnostic cannot change admission or the original error. */ }
}
function chatGPTRejectFirstUserExpansionContext(candidate) {
  const failure = chatGPTFirstUserExpansionContextFailure(candidate);
  return chatGPTRejectFirstUserExpansion(candidate,
    failure ? ['root', 'body'].includes(failure) ? 'node_changed' : 'context_changed' : 'text_mismatch', failure);
}
async function chatGPTObserveFirstUserExpansion(candidate) {
  websiteModelDiagnosticPhase('first_user_expand');
  const reject = outcome => chatGPTRejectFirstUserExpansion(candidate, outcome);
  if (!Number.isFinite(candidate.deadline) || Date.now() > candidate.deadline)
    return chatGPTRejectFirstUserExpansion(candidate, 'timeout', 'deadline');
  const currentText = () => chatGPTSubmissionBodyText(candidate.body, candidate.canonical);
  const facts = () => chatGPTFirstUserExpansionTextFacts(candidate, currentText());
  const changed = await websiteModelWaitForChange(candidate.deadline, () => {
    if (!chatGPTFirstUserExpansionContext(candidate)) return true;
    const observed = facts();
    return !observed || observed.complete || !observed.compatible;
  }, 'first_user_expand_wait');
  const contextFailure = chatGPTFirstUserExpansionContextFailure(candidate);
  // A crossed route cannot hide a changed message and later revive it. Only
  // the same complete body or a still-compatible prefix is a URL-only failure.
  if (contextFailure === 'url' && facts()?.compatible !== true) return reject('text_mismatch');
  if (contextFailure) return chatGPTRejectFirstUserExpansionContext(candidate);
  if (!changed || Date.now() > candidate.deadline) return chatGPTRejectFirstUserExpansion(candidate, 'timeout', 'deadline');
  const expandedText = currentText();
  if (chatGPTFirstUserExpansionTextFacts(candidate, expandedText)?.complete !== true) return reject('text_mismatch');
  chatGPTLatchExpansionTextDiagnostic(candidate, expandedText);
  candidate.expandedText = expandedText;
  candidate.outcome = 'expanded';
  return true;
}
function chatGPTExposureSubmissionIntact(candidate, state, record, fingerprint) {
  return !!state && state === globalThis.__computaChatSubmissionState && !state.revoked
    && state.document === document && state.owner === candidate.owner && state.pending === record && state.lastVerified == null
    && record?.document === document && record.owner === candidate.owner && record.sequence === 1
    && record.phase === 'send_claimed' && record.root == null && record.body == null && record.replacement == null
    && record.nativeFirstPinned !== true && record.fingerprint === fingerprint && chatGPTSubmissionPins(record)
    && record.marker === candidate.marker && state.firstMarker === candidate.marker && record.canonical === candidate.canonical
    && input.submissionSequence === 1 && input.submissionMarker === candidate.marker
    && input.expectedFirstUserFingerprint == null && globalThis.__computaModelFirstProof == null
    && globalThis.__computaModelBoundFirstExpansion == null
    && websiteModelChoiceEqual(state.modelChoice, candidate.modelChoice)
    && websiteModelChoiceEqual(input.expectedModelChoice, candidate.modelChoice);
}
function chatGPTExposureRemountIntact(candidate, witness, expectedContext) {
  const roots = chatGPTMessageRoots('user'), root = roots[0], body = root && chatGPTUserBody(root);
  const controls = root ? chatGPTFirstUserExpandControls(root, [root], 0) : [], control = controls[0];
  return chatGPTExpansionLeaseCurrent() && candidate === globalThis.__computaModelFirstExpansion
    && !candidate.bound && candidate.clicked === false && !candidate.modelFailure
    && candidate.exposureResumed !== true && candidate.exposureRemountConsumed !== true
    && candidate.exposureDeadline === witness.deadline && Date.now() < witness.deadline
    && candidate.root === witness.oldRoot && candidate.body === witness.oldBody && candidate.exposureControl === witness.oldControl
    && !witness.oldRoot.isConnected && !witness.oldBody.isConnected && !witness.oldControl.isConnected
    && witness.oldRoot.contains(witness.oldBody) && witness.oldRoot.contains(witness.oldControl)
    && normalizedFirstBody(witness.oldBody) === candidate.rendered
    && roots.length === 1 && root === witness.root && body === witness.body
    && root !== witness.oldRoot && body !== witness.oldBody && root.isConnected && body.isConnected
    && normalizedFirstBody(body) === candidate.rendered
    && controls.length === 1 && control === witness.control && control !== witness.oldControl
    && (control.tagName === 'BUTTON' || control.getAttribute('role') === 'button')
    && !control.disabled && control.getAttribute('aria-disabled') !== 'true' && getComputedStyle(control).pointerEvents !== 'none'
    && candidate.routeURL === witness.fromURL && document.URL === witness.toURL && witness.fromURL !== witness.toURL
    && chatGPTExposureSubmissionIntact(candidate, witness.state, witness.record, witness.fingerprint)
    && globalThis.__computaChatPresetPin === witness.pin && chatGPTFirstRouteModelPins(candidate)
    && chatGPTFirstUserExpansionContextFailure({ ...candidate, root, body }) === expectedContext;
}
async function chatGPTContinueFirstUserExpansion(candidate) {
  const latch = () => { candidate.initialTransitionDiagnostic ||= chatGPTInitialExpansionFacts(candidate); };
  const edges = input.firstUserExpansionRouteContinuation;
  const routeStart = chatGPTFirstUserExpansionRouteStart(candidate);
  // The local display can finish before a later digest/model read crosses the
  // route. Native still discards that read and certifies the same first-route
  // edge. Preserve only its already-completed, exact physical body; a failed or
  // still-pending expansion keeps its original bounded observation path below.
  const completed = candidate.outcome === 'expanded' && candidate.contextFailure == null
    && typeof candidate.expandedText === 'string' && candidate.expandedText === candidate.canonical
    && candidate.root.isConnected && candidate.body.isConnected
    && chatGPTMessageRoots('user')[0] === candidate.root && chatGPTUserBody(candidate.root) === candidate.body
    && normalizedFirstBody(candidate.body) === candidate.expandedText;
  const interrupted = candidate.outcome === 'context_changed' && candidate.contextFailure === 'url';
  const resumeExposure = interrupted && candidate.clicked === false && candidate.exposureRouteInterrupted === true
    && candidate.exposureResumed !== true && chatGPTExpansionLeaseCurrent()
    && Number.isFinite(candidate.exposureDeadline) && Date.now() < candidate.exposureDeadline;
  const witness = candidate.exposureRemount;
  const resumeRemount = candidate.outcome === 'node_changed' && ['root', 'body'].includes(candidate.contextFailure)
    && witness && routeStart === 0 && edges.length === 1
    && edges[0].fromURL === witness.fromURL && edges[0].toURL === witness.toURL
    && chatGPTExposureRemountIntact(candidate, witness, null);
  if (input.action !== 'inspect' || input.allowFirstUserExpansion !== true || input.allowFirstUserBinding !== true
    || input.expectedFirstUserFingerprint != null || globalThis.__computaModelFirstProof != null
    || routeStart < 0
    || (candidate.clicked !== true && !resumeExposure && !resumeRemount)
    || !websiteModelChoiceEqual(candidate.modelChoice, input.firstUserExpansionModelChoice)) {
    latch();
    return chatGPTRejectFirstUserExpansion(candidate, 'context_changed', 'continuation');
  }
  if (resumeRemount) {
    // One positively witnessed replacement spends the existing unclicked claim.
    // Keep its original exposure deadline; full body/hash/model proof still follows.
    candidate.exposureRemountConsumed = true;
    candidate.root = witness.root; candidate.body = witness.body; candidate.exposureControl = witness.control;
    candidate.routeURL = witness.toURL; candidate.contextFailure = null; candidate.outcome = 'claimed';
    candidate.exposureResumed = true;
    return chatGPTExpandFirstUser(candidate, true);
  }
  if (!completed && !interrupted) {
    latch();
    if (await chatGPTRecaptureInitialRoute(candidate)) return true;
    return chatGPTRejectFirstUserExpansion(candidate, 'context_changed', 'continuation');
  }
  if (!chatGPTFirstUserExpansionContext(candidate)) { latch(); return chatGPTRejectFirstUserExpansionContext(candidate); }
  // Consume only the unconsumed suffix of the exact native-certified chain.
  // A route may have promoted before this read or before the previous script
  // consumed its receipt. Neither the deadline nor click claim is reset.
  for (const edge of edges.slice(routeStart)) candidate.routeURL = edge.toURL;
  candidate.contextFailure = null;
  if (resumeExposure) {
    // Continue only the unspent display claim and original exposure budget.
    // Recheck the physical control, exact prefix and selected model before a click.
    candidate.exposureResumed = true;
    candidate.outcome = 'claimed';
    return chatGPTExpandFirstUser(candidate, true);
  }
  // Display completion does not grant lineage. The caller must still hash the
  // unchanged body and complete the ordinary current model/product/temporary
  // guards before installing any first-user proof. Do not wait or click again.
  if (completed) return true;
  candidate.outcome = 'claimed';
  try { return await chatGPTObserveFirstUserExpansion(candidate); }
  catch { return chatGPTRejectFirstUserExpansion(candidate, 'failed'); }
}
function chatGPTExpansionLeaseCurrent() {
  return websiteChatInvocationLease != null && globalThis.__computaChatActiveInvocation === websiteChatInvocationLease;
}
function chatGPTExpansionExposure(control) {
  // Finite geometry/hit relationships only; never retain an obstruction's
  // text, attributes, selectors, or page content in the failure journal.
  try {
    if (!control || typeof control.getBoundingClientRect !== 'function' || typeof document.elementFromPoint !== 'function') return 'unavailable';
    const rect = control.getBoundingClientRect();
    if (![rect.left, rect.top, rect.width, rect.height].every(Number.isFinite) || rect.width <= 0 || rect.height <= 0) return 'invalid_rect';
    const x = rect.left + rect.width / 2, y = rect.top + rect.height / 2;
    if (x < 0 || y < 0 || Number.isFinite(window.innerWidth) && x >= window.innerWidth
      || Number.isFinite(window.innerHeight) && y >= window.innerHeight) return 'outside_viewport';
    if (getComputedStyle(control).pointerEvents === 'none') return 'pointer_events';
    const hit = document.elementFromPoint(x, y);
    return hit === control ? 'self' : !hit ? 'none' : control.contains(hit) ? 'descendant'
      : hit.contains?.(control) ? 'ancestor' : 'other';
  } catch { return 'unavailable'; }
}
async function chatGPTWaitForExpansionExposure(candidate, control, intact, available) {
  const diagnostic = candidate.exposureDiagnostic, started = Date.now();
  const until = candidate.exposureResumed ? candidate.exposureDeadline
    : Math.min(started + 1_800, Number.isFinite(candidate.deadline) ? candidate.deadline : Infinity);
  candidate.exposureDeadline = until;
  const pin = globalThis.__computaChatPresetPin;
  const state = globalThis.__computaChatSubmissionState, record = state?.pending;
  const submission = chatGPTExposureSubmissionIntact(candidate, state, record, record?.fingerprint)
    ? Object.freeze({ state, record, fingerprint: record.fingerprint }) : null;
  diagnostic.waited = true;
  websiteModelDiagnosticPhase('first_user_exposure_wait');
  const result = await new Promise(resolve => {
    let finished = false, timer, frame;
    const events = [[document, 'scroll'], [document, 'transitionend'], [document, 'animationend'], [window, 'resize']];
    const finish = outcome => {
      if (finished) return;
      finished = true; observer.disconnect?.();
      for (const [target, name] of events) target.removeEventListener?.(name, check, true);
      if (typeof clearTimeout === 'function') clearTimeout(timer);
      if (frame != null) window.cancelAnimationFrame?.(frame);
      resolve(outcome);
    };
    const check = () => {
      if (finished) return;
      diagnostic.final = chatGPTExpansionExposure(control);
      // Failure is latched on the first observation. Later restoration cannot
      // revive a different control, changed body, product, owner or model pin.
      if (!intact()) {
        if (!candidate.bound && !candidate.clicked && !candidate.exposureResumed && chatGPTExpansionLeaseCurrent() && Date.now() < until
          && chatGPTFirstUserExpansionContextFailure(candidate) === 'url'
          && normalizedFirstBody(candidate.body) === candidate.rendered && available()) {
          websiteChatDrainPinnedMutations(pin);
          if (globalThis.__computaChatPresetPin === pin && pin && !pin.invalidated) candidate.exposureRouteInterrupted = true;
        } else if (submission && !candidate.exposureRemount && candidate.outcome === 'claimed'
          && ['root', 'body'].includes(chatGPTFirstUserExpansionContextFailure(candidate))) {
          const roots = chatGPTMessageRoots('user'), root = roots[0], body = root && chatGPTUserBody(root);
          const controls = root ? chatGPTFirstUserExpandControls(root, [root], 0) : [];
          const witness = { ...submission, pin, oldRoot: candidate.root, oldBody: candidate.body, oldControl: control,
            root, body, control: controls[0], fromURL: input.expectedURL, toURL: document.URL, deadline: until };
          if (chatGPTExposureRemountIntact(candidate, witness, 'url')) candidate.exposureRemount = Object.freeze(witness);
        }
        return finish('context_changed');
      }
      if (!available()) return finish('control_changed');
      websiteChatDrainPinnedMutations(pin);
      if (globalThis.__computaChatPresetPin !== pin || pin?.invalidated === true) return finish('model_changed');
      if (Date.now() >= until) return finish('expired');
      if (chatGPTControlExposed(control)) finish('ready');
    };
    const observer = new MutationObserver(check);
    observer.observe(document.documentElement || document, { subtree: true, childList: true, characterData: true, attributes: true });
    for (const [target, name] of events) target.addEventListener?.(name, check, true);
    const milliseconds = Math.max(1, Math.ceil(until - Date.now()));
    const clock = window.webkit?.messageHandlers?.computaModelClock;
    if (clock && typeof input?.operationID === 'string') {
      try { Promise.resolve(clock.postMessage({ ownerToken: input.ownerToken, operationID: input.operationID, milliseconds }))
        .then(() => finish('expired'), () => finish('failed')); }
      catch { finish('failed'); }
    } else timer = setTimeout(() => finish('expired'), milliseconds);
    // Scroll/layout can settle without a DOM mutation, including after more
    // than one frame. Rendering callbacks observe only; they cannot scroll,
    // click, extend the deadline, or revive a failed claim. The native clock
    // still expires this wait when a background view supplies no frames.
    const rendered = () => {
      check();
      if (!finished) frame = window.requestAnimationFrame(rendered);
    };
    if (!finished && typeof window.requestAnimationFrame === 'function') frame = window.requestAnimationFrame(rendered);
    check();
  });
  diagnostic.waitOutcome = result;
  diagnostic.waitMilliseconds = Math.max(0, Math.min(1_800, Date.now() - started));
  websiteModelDiagnosticPhase('first_user_exposure_done');
  return result;
}
async function chatGPTExpandFirstUser(candidate, resumeExposure = false) {
  // One private claim survives timeout/reinspection. It grants only this local
  // display expansion, never Send, lineage, cleanup, or another attempt.
  if (candidate.bound) globalThis.__computaModelBoundFirstExpansion = candidate;
  else globalThis.__computaModelFirstExpansion = candidate;
  const reject = outcome => chatGPTRejectFirstUserExpansion(candidate, outcome);
  try {
    const intact = () => (!resumeExposure || chatGPTExpansionLeaseCurrent()) && chatGPTFirstUserExpansionContext(candidate)
      && normalizedFirstBody(candidate.body) === candidate.rendered
      && (!candidate.exposureRemountConsumed || chatGPTExposureSubmissionIntact(candidate,
        candidate.exposureRemount.state, candidate.exposureRemount.record, candidate.exposureRemount.fingerprint)
        && globalThis.__computaChatPresetPin === candidate.exposureRemount.pin && !candidate.exposureRemount.pin.invalidated);
    // Only descendants of the captured physical message can receive a click.
    // The wider diagnostic ancestry never grants mutation authority.
    const localControls = () => chatGPTFirstUserExpandControls(candidate.root, [candidate.root], 0);
    const controls = localControls();
    const control = controls.length === 1 ? controls[0] : null;
    const available = () => !!control && (control.tagName === 'BUTTON' || control.getAttribute('role') === 'button')
      && !control.disabled && control.getAttribute('aria-disabled') !== 'true'
      && getComputedStyle(control).pointerEvents !== 'none'
      && localControls().length === 1 && localControls()[0] === control;
    if (!intact()) return chatGPTRejectFirstUserExpansionContext(candidate);
    if (!control) return reject(controls.length ? 'ambiguous' : 'unavailable');
    if (!available()) return reject('disabled');
    if (resumeExposure && (control !== candidate.exposureControl || Date.now() >= candidate.exposureDeadline)) return reject('obstructed');
    const model = await websiteModelReadEvidence('chatgpt', input.firstUserExpansionModelChoice, null,
      { scope: 'action_precheck', action: input.action });
    if (model.error) {
      chatGPTLatchExpansionModelFailure(candidate, model);
      return reject('model_unverified');
    }
    if (!intact()) return chatGPTRejectFirstUserExpansionContext(candidate);
    if (!available()) return reject('unavailable');
    if (!resumeExposure) {
      candidate.exposureControl = control;
      candidate.exposureDiagnostic = { beforeScroll: chatGPTExpansionExposure(control), afterScroll: 'not_scrolled',
        final: chatGPTExpansionExposure(control), scrolled: false, waited: false, waitOutcome: 'not_needed', waitMilliseconds: 0 };
    }
    if (!chatGPTControlExposed(control)) {
      if (!resumeExposure) {
        const rect = control.getBoundingClientRect();
        const x = rect.left + rect.width / 2, y = rect.top + rect.height / 2;
        // A center inside the window can still be clipped by a nested scroller
        // or covered. One scroll may expose it; the same hit test must then pass.
        const scrollable = [rect.left, rect.top, x, y, rect.width, rect.height].every(Number.isFinite)
          && rect.width > 0 && rect.height > 0;
        if (!scrollable || typeof control.scrollIntoView !== 'function') return reject('obstructed');
        candidate.exposureDiagnostic.scrolled = true;
        control.scrollIntoView({ block: 'center', inline: 'nearest', behavior: 'instant' });
        candidate.exposureDiagnostic.afterScroll = chatGPTExpansionExposure(control);
        candidate.exposureDiagnostic.final = candidate.exposureDiagnostic.afterScroll;
        if (!intact()) return chatGPTRejectFirstUserExpansionContext(candidate);
        if (!available()) return reject('unavailable');
      }
      if (!chatGPTControlExposed(control)) {
        const exposure = await chatGPTWaitForExpansionExposure(candidate, control, intact, available);
        if (exposure === 'context_changed') return chatGPTRejectFirstUserExpansionContext(candidate);
        if (exposure === 'control_changed') return reject('unavailable');
        if (!['ready', 'model_changed'].includes(exposure)) return reject('obstructed');
        // Readiness grants no model proof. Repeat the ordinary model guard
        // after the asynchronous wait and immediately recheck the same target.
        const currentModel = await websiteModelReadEvidence('chatgpt', input.firstUserExpansionModelChoice, null,
          { scope: 'action_precheck', action: input.action });
        if (currentModel.error || exposure === 'model_changed') {
          chatGPTLatchExpansionModelFailure(candidate, currentModel.error ? currentModel : { error: 'model_unverified' });
          return reject('model_unverified');
        }
      }
    }
    if (!intact()) return chatGPTRejectFirstUserExpansionContext(candidate);
    if (!available()) return reject('unavailable');
    candidate.exposureDiagnostic.final = chatGPTExpansionExposure(control);
    if (candidate.exposureDiagnostic.waited && Date.now() >= candidate.exposureDeadline) return reject('obstructed');
    if (!chatGPTControlExposed(control)) return reject('obstructed');
    if (resumeExposure && !intact()) return reject('context_changed');
    candidate.clicked = true;
    if (!candidate.initialRoute && !candidate.pendingPrivate && !candidate.userRootGap)
      candidate.deadline = resumeExposure ? candidate.exposureDeadline : Date.now() + 1_800;
    chatGPTExpandingPresentation.set(candidate.body, candidate.canonical);
    control.click();
    return await chatGPTObserveFirstUserExpansion(candidate);
  } catch { return reject('failed'); }
}
// Both readiness paths retain the same physical insertion proof. This grants
// only the existing bounded picker-opening recovery, never model proof or Send.
function chatGPTRecordSubmitReadiness(pending, composer, value, prompt, sequence, marker) {
  const prior = pending?.firstInsertOpening;
  if (prior?.proved === true && pending.phase === 'prepared' && pending.sequence === 1
    && sequence === 1 && pending.marker === marker && prior.composer === composer
    && prior.exactSubmitDraft && prior.prompt === prompt && prior.editorValue === value
    && chatGPTExactSubmitDraft(composer, value, prompt))
    pending.readyForSubmitOpening = prior;
}
// An optional scheduling observation for the terminal native product recheck.
// It neither prepares/claims a message nor replaces submit's ordinary checks.
function chatGPTPreparedEditorReadinessResult(observed) {
  try {
    const request = input.firstInstantPreparedEditorReadiness;
    if (!request || typeof request !== 'object' || Array.isArray(request)
      || Object.keys(request).sort().join(',') !== 'fingerprint,marker,sequence'
      || request.sequence !== 1 || typeof request.marker !== 'string' || !/^[a-f0-9-]{36}$/i.test(request.marker)
      || typeof request.fingerprint !== 'string' || !/^[a-f0-9]{64}$/.test(request.fingerprint)
      || input.action !== 'verifyProductMode' || observed.error || observed.temporary !== true
      || !chatGPTProductModeProof() || !chatGPTTemporaryVerified()
      || !websiteChatInvocationLease || globalThis.__computaChatActiveInvocation !== websiteChatInvocationLease
      || websiteChatInvocationLease.document !== document || window !== window.top
      || location.origin !== 'https://chatgpt.com' || document.URL !== input.expectedURL
      || globalThis.__computaModelOwner !== input.ownerToken
      || input.expectedFirstUserMarker !== request.marker || input.expectedFirstUserFingerprint != null
      || input.expectedConversation != null || globalThis.__computaModelFirstProof != null
      || globalThis.__computaModelFirstSubmitted === true || globalThis.__computaModelLastSubmissionCount != null
      || !Array.isArray(input.expectedUserCounts) || input.expectedUserCounts.length !== 1 || input.expectedUserCounts[0] !== 0
      || !Array.isArray(input.expectedSubmissionProofs) || input.expectedSubmissionProofs.length !== 0
      || chatGPTMessageRoots('user').length !== 0 || chatGPTMessageRoots('assistant').length !== 0) return observed;
    const state = globalThis.__computaChatSubmissionState, pending = state?.pending;
    const expected = globalThis.__computaModelFirstPrompt;
    if (!state || state.document !== document || state.owner !== input.ownerToken || state.revoked
      || state.firstMarker !== request.marker || state.lastVerified != null
      || state.modelChoice?.key !== 'chat/latest/instant' || !websiteModelChoiceValid(state.modelChoice)
      || !pending || pending.document !== document || pending.owner !== input.ownerToken
      || pending.sequence !== request.sequence || pending.marker !== request.marker || pending.fingerprint !== request.fingerprint
      || pending.phase !== 'prepared' || pending.root !== null || pending.body !== null || pending.expansionAttempted !== false
      || typeof expected !== 'string' || expected.length > 180_000
      || !expected.endsWith(`\n\nComputa session marker: ${request.marker}`)
      || chatGPTSubmissionCanonical(expected) !== pending.canonical) return observed;
    const visible = node => !!node && node.isConnected && node.getClientRects().length > 0
      && getComputedStyle(node).visibility !== 'hidden' && !node.closest('[inert], [aria-hidden="true"]');
    const enabled = node => visible(node) && !node.disabled && node.getAttribute('aria-disabled') !== 'true';
    const nodes = selectors => [...new Set(selectors.flatMap(selector => [...document.querySelectorAll(selector)]))].filter(visible);
    const editors = nodes(websiteChatEditorSelectors());
    const sends = nodes(['button[data-testid="send-button"]', 'button[aria-label="Send prompt"]',
      'button[aria-label="Send message"]', 'button[aria-label="Send"]']);
    const stops = nodes(['button[data-testid="stop-button"]', 'button[aria-label="Stop streaming"]',
      'button[aria-label="Stop generating"]', 'button[aria-label="Stop"]']);
    const editor = editors.length === 1 ? editors[0] : null, send = sends.length === 1 ? sends[0] : null;
    const value = editor instanceof HTMLTextAreaElement ? editor.value : editor?.innerText;
    // Keep raw submit equality as well as the pending record's canonical identity.
    const actual = typeof value === 'string' && value.length <= 180_200 ? value.replace(/\r\n/g, '\n').trim() : null;
    // The contenteditable can be much taller than its clipped scroll viewport.
    // Its center need not be onscreen; Send must still be physically exposed.
    const ready = enabled(editor) && enabled(send) && chatGPTControlExposed(send)
      && stops.length === 0 && actual !== null && actual === expected.trim()
      && chatGPTSubmissionCanonical(value) === pending.canonical;
    if (ready) chatGPTRecordSubmitReadiness(pending, editor, value, expected, request.sequence, request.marker);
    return { ...observed, firstInstantPreparedEditorReadiness: { sequence: pending.sequence,
      marker: pending.marker, fingerprint: pending.fingerprint, ready: !!ready } };
  } catch { return observed; }
}
// Cleanup alone may prove that the native Send intent never reached its page
// claim. Preserve that intent; this receipt cannot authorize a retry or answer.
function chatGPTUnsubmittedDraftCleanupResult(observed) {
  try {
    if (input.allowUnsubmittedDraftCleanup !== true || input.action !== 'inspect'
      || observed.error || observed.temporary !== true || observed.userCount !== 0 || observed.responseCount !== 0
      || observed.busy !== false || observed.answerComplete === true || observed.text !== ''
      || input.expectedFirstUserFingerprint != null || input.expectedConversation != null
      || globalThis.__computaModelFirstProof != null || globalThis.__computaModelFirstSubmitted === true
      || globalThis.__computaModelLastSubmissionCount != null
      || chatGPTMessageRoots('user').length !== 0 || chatGPTMessageRoots('assistant').length !== 0) return observed;
    const state = globalThis.__computaChatSubmissionState, pending = state?.pending, expected = globalThis.__computaModelFirstPrompt;
    const prior = pending?.firstInsertOpening, editor = prior?.composer;
    if (!chatGPTSubmissionContext(state) || state.lastVerified != null || !pending
      || pending.document !== document || pending.owner !== input.ownerToken || pending.phase !== 'prepared'
      || pending.sequence !== 1 || input.submissionSequence !== 1 || pending.marker !== input.submissionMarker
      || pending.marker !== input.expectedFirstUserMarker || !chatGPTSubmissionPins(pending)
      || pending.root !== null || pending.body !== null || pending.expansionAttempted !== false
      || prior?.proved !== true || prior.document !== document || prior.owner !== state.owner
      || prior.state !== state || prior.record !== pending || prior.fingerprint !== pending.fingerprint
      || !prior.exactSubmitDraft || !editor?.isConnected
      || typeof expected !== 'string' || !expected.endsWith(`\n\nComputa session marker: ${pending.marker}`)
      || prior.prompt !== expected || chatGPTSubmissionCanonical(expected) !== pending.canonical) return observed;
    const value = editor instanceof HTMLTextAreaElement ? editor.value : editor.innerText;
    if (typeof value !== 'string' || value !== prior.editorValue
      || chatGPTSubmissionCanonical(value) !== pending.canonical || !chatGPTExactSubmitDraft(editor, value, expected)) return observed;
    return { ...observed, unsubmittedDraftProof: { sequence: pending.sequence, fingerprint: pending.fingerprint } };
  } catch { return observed; }
}
function chatGPTFirstUserBodyObservation(root, body, rendered, markerLine, roots) {
  try {
    const limit = 220_000, result = {};
    let selected = null, selection = root ? 'root_fallback' : 'none';
    if (root) {
      for (const [selector, kind] of [['[data-markdown-text-style="user-message"]', 'markdown_user_message'],
        ['.whitespace-pre-wrap', 'whitespace_pre_wrap'], ['[data-message-author-role="user"]', 'author_user']]) {
        selected = root.querySelector(selector);
        if (selected) { selection = kind; break; }
      }
      selected ||= root;
      if (selected !== body) selection = 'unmatched';
    }
    result.bodySelection = selection;
    Object.assign(result, chatGPTProductProofFailureDiagnostic());
    const expansion = globalThis.__computaModelBoundFirstExpansion || globalThis.__computaModelFirstExpansion;
    Object.assign(result, expansion?.textDiagnostic || {});
    if (expansion?.exposureDiagnostic) result.expansionExposure = expansion.exposureDiagnostic;
    const outcome = expansion?.outcome;
    if (chatGPTFirstUserExpansionAdmissionFailure !== null)
      result.expansionAdmissionFailure = chatGPTFirstUserExpansionAdmissionFailure;
    result.expansionOutcome = ['unavailable', 'ambiguous', 'disabled', 'obstructed', 'claimed', 'model_unverified',
      'timeout', 'context_changed', 'node_changed', 'text_mismatch', 'expanded', 'failed'].includes(outcome)
      ? outcome : input.allowFirstUserExpansion === true || input.allowBoundFirstUserExpansion === true ? 'ineligible' : 'not_requested';
    const contextFailure = expansion?.contextFailure;
    if (['frame', 'provider', 'origin', 'owner', 'user_count', 'submission', 'submission_count', 'marker', 'prompt',
      'private_pin', 'product', 'temporary', 'root', 'body', 'conversation_route', 'conversation_identity', 'url',
      'continuation', 'deadline'].includes(contextFailure)) result.expansionContextFailure = contextFailure;
    const modelError = expansion?.modelFailure?.error;
    if (chatGPTExpansionModelErrors.includes(modelError)) result.expansionModelError = modelError;
    const length = (key, value) => { if (typeof value === 'string') result[key] = Math.min(value.length, limit + 1); };
    const normalized = value => value.replace(/\r\n?/g, '\n').normalize('NFC').trim();
    const alternate = (prefix, value, lengthKey = prefix + 'Length') => {
      length(lengthKey, value);
      const available = typeof value === 'string' && value.length <= limit;
      result[prefix + 'Analyzed'] = available;
      if (!available) return;
      const text = normalized(value);
      // Count literal occurrences too: an adjacent control can remove the
      // marker's line boundary without removing the marker from this DOM text.
      result[prefix + 'MarkerOccurrences'] = markerLine === null ? 0 : Math.min(text.split(markerLine).length - 1, 1_000);
      result[prefix + 'MarkerFinalLine'] = markerLine !== null && text.split('\n').at(-1) === markerLine;
    };
    const innerText = body?.innerText, textContent = body?.textContent;
    const rootInnerText = root?.innerText, rootTextContent = root?.textContent;
    length('bodyInnerTextLength', innerText);
    alternate('bodyTextContent', textContent);
    const rootRendered = typeof rootInnerText === 'string' && rootInnerText ? rootInnerText : rootTextContent;
    alternate('rootRendered', rootRendered, 'rootRenderedTextLength');
    alternate('rootTextContent', rootTextContent);
    const firstPrompt = globalThis.__computaModelFirstPrompt;
    length('firstPromptLength', firstPrompt);
    result.firstPromptAnalyzed = typeof firstPrompt === 'string' && firstPrompt.length <= limit;
    if (result.firstPromptAnalyzed && typeof rendered === 'string' && rendered.length <= limit)
      result.renderedPrefixOfFirstPrompt = normalized(firstPrompt).startsWith(rendered);

    // Look only inside the first physical message and at most three local
    // wrappers containing that message alone. Never search main/body/sidebar.
    result.scopedExpandControlCount = Math.min(chatGPTFirstUserExpandControls(root, roots).length, 1_000);
    return result;
  } catch { return {}; }
}
// Diagnostics are a finite, best-effort projection. They never authorize an
// action, await, or publish page text, private pins, attributes, or addresses.
function chatGPTInitialExpansionFacts(candidate, root = chatGPTMessageRoots('user')[0], body = root && chatGPTUserBody(root)) {
  return {
    initialExpansionSucceeded: candidate.outcome === 'expanded' && candidate.contextFailure == null,
    initialExpansionCanonicalMatches: typeof candidate.expandedText === 'string' && candidate.expandedText === candidate.canonical,
    initialExpansionRootSame: candidate.root === root, initialExpansionBodySame: candidate.body === body,
    initialExpansionOldRootConnected: candidate.root?.isConnected === true,
    initialExpansionOldBodyConnected: candidate.body?.isConnected === true,
    initialExpansionDeadlineLive: Number.isFinite(candidate.deadline) && Date.now() <= candidate.deadline,
  };
}
function chatGPTRecoveryFinalizationFacts(candidate, stage, observed = null, urlDiscard = false) {
  // Pure finite facts: never call a proof getter or expose page text/identifiers.
  const state = globalThis.__computaChatSubmissionState, record = candidate?.record, context = chatGPTSubmissionContextFailure;
  const error = !observed ? 'not_returned' : !observed.error ? 'none'
    : observed.error === 'document_changed' ? 'document_changed'
      : observed.error === 'conversation_changed' && ['first_user_message', 'submission_message'].includes(observed.detail)
        ? observed.detail : 'other';
  return { finalizationStage: stage, finalizationError: error,
    urlWitness: !!state && context?.state === state && context.checks.urlMatches === false,
    urlDiscard: urlDiscard === true, pendingMatches: !!record && state?.pending === record,
    lastVerifiedMatches: !!record && state?.lastVerified === record,
    recordPhase: !record ? 'none' : ['prepared', 'send_claimed', 'verified'].includes(record.phase) ? record.phase : 'other',
    contextStateMatches: !!state && context?.state === state,
    leaseCurrent: websiteChatInvocationLease != null && globalThis.__computaChatActiveInvocation === websiteChatInvocationLease,
    urlChanged: document.URL !== input.expectedURL };
}
function chatGPTLatchRecoveryFinalization(candidate, stage, observed = null, urlDiscard = false) {
  try {
    if (!candidate || candidate.finalizationDiagnostic && candidate.finalizationDiagnostic.finalizationStage !== 'entered') return;
    candidate.finalizationDiagnostic = chatGPTRecoveryFinalizationFacts(candidate, stage, observed, urlDiscard);
  } catch { /* Diagnostics cannot change finalization or revive a claim. */ }
}
function chatGPTRecoveryLifecycle(path = 'other') {
  try {
    const candidate = globalThis.__computaModelBoundFirstExpansion;
    const paths = ['spent_recovery', 'initial_claim', 'expansion_rejected', 'hash_snapshot', 'action_snapshot', 'other'];
    return { path: paths.includes(path) ? path : 'other', present: !!candidate, verified: candidate?.verified === true,
      initialRoute: candidate?.initialRoute === true, remount: candidate?.remount === true, provisional: candidate?.provisional === true,
      outcome: !candidate ? 'none' : candidate.outcome === 'expanded' ? 'expanded' : 'other',
      ...(candidate?.finalizationDiagnostic || chatGPTRecoveryFinalizationFacts(candidate, 'not_reached')),
      ...(candidate?.routeDiscard ? { boundRouteStage: ['body_hash', 'model_read', 'replacement_hash', 'finalization_hash'].includes(candidate.routeDiscard.stage)
        ? candidate.routeDiscard.stage : 'other',
        boundRouteEdges: Math.min(candidate.routeContinuationEdges?.length || 0, 2),
        boundRoutePending: candidate.routeDiscardConsumed !== candidate.routeDiscard } : {}) };
  } catch { return null; }
}
function chatGPTPendingRouteGuardDiagnostic(candidate) {
  try {
    const boundCurrent = candidate.boundPinsRuleInvocation === websiteChatInvocationLease;
    const pendingCurrent = candidate.pendingRouteRuleInvocation === websiteChatInvocationLease;
    if (!boundCurrent && !pendingCurrent) return null;
    const rule = pendingCurrent && chatGPTPendingRouteDiagnosticRules.includes(candidate.pendingRouteRule)
      ? candidate.pendingRouteRule : 'not_checked';
    const boundPinsRule = boundCurrent && chatGPTBoundPinDiagnosticRules.includes(candidate.boundPinsRule)
      ? candidate.boundPinsRule : 'not_checked';
    const context = chatGPTSubmissionContextFailure;
    const submissionContextRule = context?.state === candidate.state
      ? chatGPTSubmissionContextCheckKeys.find(key => context.checks[key] === false) || 'not_checked' : 'not_checked';
    const nodes = candidate.pendingRouteNodes?.invocation === websiteChatInvocationLease ? candidate.pendingRouteNodes : null;
    return Object.freeze({ rule, boundPinsRule, submissionContextRule,
      modelPinsRule: rule === 'model_pins' ? chatGPTFirstRouteModelFailureRule : 'not_checked',
      pendingPrivate: candidate.pendingPrivate === true, initialRoute: candidate.initialRoute === true,
      provisional: candidate.provisional === true, currentNodesObserved: nodes?.currentNodesObserved === true,
      currentRootMatches: nodes?.currentRootMatches === true, currentBodyMatches: nodes?.currentBodyMatches === true });
  } catch { return null; }
}
function chatGPTLatchCertificateFailure(candidate, stage, rule, contextFailure, observed = null) {
  try {
    if (!candidate || candidate.certificateDiagnostic) return;
    const record = candidate.record, receipt = record?.replacement;
    const errors = ['document_changed', 'conversation_changed', 'first_user_observation_replaced',
      'model_selection_unverified', 'product_mode_unverified', 'temporary_mode_unverified'];
    let modelPinInvalidation = null;
    if (chatGPTBoundRouteFailureRule === 'model_pin_invalidated') {
      const pin = chatGPTFirstRouteModelFailurePin, facts = pin?.invalidationFacts;
      const reason = ['header_replaced', 'header_mutation', 'semantic_mutation'].includes(pin?.invalidationReason)
        ? pin.invalidationReason : 'other';
      const source = ['header_tracking', 'pinned_header', 'remount_header', 'remount_context', 'provisional_header',
        'provisional_context', 'semantic_observer', 'deferred_model'].includes(pin?.invalidationSource) ? pin.invalidationSource : 'unknown';
      modelPinInvalidation = { reason, source };
      if (reason === 'header_mutation'
        && ['current', 'records', 'reconstruction', 'character_data', 'removed', 'added', 'child_list'].includes(facts?.stage)
        && ['current_power', 'record_limit', 'child_nodes_limit', 'reconstruction_limit', 'ancestry_limit',
          'old_text_limit', 'new_text_limit', 'old_power', 'new_power', 'node_missing', 'node_limit', 'depth_limit',
          'text_limit', 'children_limit', 'candidate_limit', 'aggregate_limit', 'power',
          'provisional_old', 'provisional_current', 'provisional_child'].includes(facts?.rule))
        Object.assign(modelPinInvalidation, { stage: facts.stage, rule: facts.rule });
      const contextRules = {
        header_tracking: ['trigger_identity'], remount_context: ['previous_connected', 'trigger_identity'],
        provisional_context: ['pin_current', 'pin_owner', 'pin_document', 'global_owner', 'document', 'frame', 'origin',
          'selection_identity', 'selection_family', 'selection_power', 'previous_connected', 'header_identity', 'trigger_count',
          'trigger_identity', 'trigger_enabled', 'closed_presentation', 'header_power', 'header_presentation', 'duplicate',
          'conflicting', 'indicator', 'selection_ambiguous', 'navigation_ambiguous', 'slider_power', 'checked_family'],
      };
      if (reason === 'header_replaced' && Object.prototype.hasOwnProperty.call(contextRules, facts?.stage)
        && contextRules[facts.stage].includes(facts?.rule)) Object.assign(modelPinInvalidation, { stage: facts.stage, rule: facts.rule });
      if (reason === 'semantic_mutation' && facts?.stage === 'deferred_model'
        && ['header_power', 'slider_power', 'checked_family'].includes(facts.rule))
        Object.assign(modelPinInvalidation, { stage: facts.stage, rule: facts.rule });
      if (reason === 'semantic_mutation' && ['aria-valuenow', 'aria-checked'].includes(facts?.attribute)
        && ['nodeConnected', 'attributePresent', 'currentMatches', 'oldMatches'].every(key => typeof facts[key] === 'boolean'))
        Object.assign(modelPinInvalidation, { attribute: facts.attribute, nodeConnected: facts.nodeConnected,
          attributePresent: facts.attributePresent, currentMatches: facts.currentMatches, oldMatches: facts.oldMatches });
      Object.freeze(modelPinInvalidation);
    }
    // Read only stored scalar/identity facts. In particular, do not call a
    // model/product/context proof getter again to explain a rejected operand.
    const pendingRouteGuard = chatGPTPendingRouteGuardDiagnostic(candidate);
    candidate.certificateDiagnostic = Object.freeze({ kind: 'chatgpt_bound_certificate_v1', stage, rule,
      routeRule: chatGPTBoundRouteFailureRule, contextFailure: contextFailure ?? 'none',
      observedError: !observed?.error ? 'none' : errors.includes(observed.error) ? observed.error : 'other',
      phase: !record ? 'absent' : ['prepared', 'send_claimed', 'verified'].includes(record.phase) ? record.phase : 'other',
      receiptPresent: !!receipt,
      receiptNodesMatch: !!receipt && receipt.root === candidate.root && receipt.body === candidate.body
        && receipt.oldRoot === candidate.oldRoot && receipt.oldBody === candidate.oldBody,
      receiptRetained: !!receipt && receipt === candidate.replacementReceipt,
      expectedModelPresent: input.expectedModelChoice != null, deferModelVerification: input.deferModelVerification === true,
      awaitingNativeRefresh: candidate.awaitingNativeRefresh === true, refreshClaimed: candidate.refreshClaimed === true,
      ...(chatGPTBoundRouteFailureRule === chatGPTFirstRouteModelFailureRule && chatGPTFirstRouteModelFailureRule !== 'none'
        && chatGPTFirstRouteModelFailureState ? { modelPinState: chatGPTFirstRouteModelFailureState } : {}),
      ...(modelPinInvalidation ? { modelPinInvalidation } : {}),
      ...(pendingRouteGuard ? { pendingRouteGuard } : {}) });
    candidate.certificateDiagnosticDocument = document;
    candidate.certificateDiagnosticOwner = input.ownerToken;
  } catch { /* Diagnostic failure cannot change admission or retry a read. */ }
}
function chatGPTWithRecoveryLifecycle(observed, path = 'other') {
  const candidate = globalThis.__computaModelBoundFirstExpansion;
  if (!candidate) return observed;
  // Keep otherwise-unreported terminal route refusals at the shared result
  // boundary. The certifier/body-hash callers retain their more precise first
  // checkpoint before reaching here. No proof is evaluated for diagnostics.
  if (candidate === chatGPTBoundRouteFailureCandidate && chatGPTBoundRouteFailureRule !== 'none'
    && ['body_hash', 'model_read', 'replacement_hash', 'finalization_hash'].includes(chatGPTBoundRouteFailureStage))
    chatGPTLatchCertificateFailure(candidate, chatGPTBoundRouteFailureStage, 'route_guard', 'not_checked', observed);
  const recoveryLifecycle = chatGPTRecoveryLifecycle(path);
  const boundCertificateDiagnostic = candidate.certificateDiagnosticDocument === document
    && candidate.certificateDiagnosticOwner === input.ownerToken ? candidate.certificateDiagnostic : null;
  if (!recoveryLifecycle && !boundCertificateDiagnostic) return observed;
  return { ...observed, ...(recoveryLifecycle ? { recoveryLifecycleDiagnostic: recoveryLifecycle } : {}),
    ...(boundCertificateDiagnostic ? { boundCertificateDiagnostic } : {}) };
}
function chatGPTFirstUserStructure(reason, scope, captured = {}, allowSubmittedUser = false, fingerprint = firstUserFingerprint) {
  try {
    const reasons = ['first_bound', 'marker_invalid', 'submission_unclaimed', 'marker_mismatch', 'body_limit',
      'marker_not_final', 'marker_duplicate', 'body_empty', 'snapshot_before_action', 'pinned_fingerprint',
      'native_fingerprint', 'binding_not_authorized', 'first_missing', 'snapshot_after_action', 'first_insert', 'first_submit'];
    const scopes = ['marker_validation', 'digest', 'model_precheck', 'binding', 'action_final_guard', 'first_insert', 'first_submit', 'first_missing'];
    const actions = ['inspect', 'ensureChatMode', 'verifyProductMode', 'enableTemporary', 'discoverModels', 'selectModel',
      'modelDiagnostic', 'verifyModel', 'prepare', 'insert', 'sendReady', 'submit', 'stop', 'cleanup'];
    const resolvedReason = typeof reason === 'function' ? reason() : reason;
    if (!reasons.includes(resolvedReason) || !scopes.includes(scope) || !actions.includes(input.action)) return undefined;
    const roots = captured.roots || chatGPTMessageRoots('user'), root = roots[0];
    const body = captured.body || (root && chatGPTUserBody(root));
    const rendered = typeof captured.rendered === 'string' ? captured.rendered : body ? normalizedFirstBody(body) : '';
    const lines = rendered.split('\n'), marker = input.expectedFirstUserMarker;
    const markerValid = typeof marker === 'string' && /^[a-f0-9-]{36}$/i.test(marker);
    const markerLine = markerValid ? `Computa session marker: ${marker}` : null;
    const tags = ['div', 'span', 'p', 'pre', 'code', 'button', 'section', 'article', 'a', 'strong', 'em', 'ol', 'ul', 'li', 'br', 'input', 'textarea'];
    const shape = node => ({ tag: !node ? 'none' : tags.includes(node.tagName?.toLowerCase()) ? node.tagName.toLowerCase() : 'other', classes: [] });
    const pinned = globalThis.__computaModelFirstProof;
    const diagnostic = { kind: 'first_user_structure', provider: 'chatgpt', reason: resolvedReason, scope, action: input.action,
      userCount: Math.min(roots.length, 1_000), root: shape(root), body: shape(body),
      textLength: Math.min(rendered.length, 220_001), lineCount: Math.min(lines.length, 220_001),
      markerFinalLine: markerLine !== null && lines.at(-1) === markerLine,
      markerOccurrences: Math.min(markerLine === null ? 0 : lines.filter(line => line === markerLine).length, 1_000),
      controlDescendants: Math.min(body ? body.querySelectorAll('button, [role="button"]').length : 0, 1_000),
      submitted: globalThis.__computaModelFirstSubmitted === true, markerMatches: globalThis.__computaModelFirstMarker === marker,
      markerValid, allowFirstUserBinding: input.allowFirstUserBinding === true, allowFirstUserExpansion: input.allowFirstUserExpansion === true,
      privatePinPresent: pinned != null, expectedFingerprintPresent: input.expectedFirstUserFingerprint != null };
    if (input.allowBoundFirstUserExpansion === true || input.allowProvisionalFirstUserExpansion === true || globalThis.__computaModelFirstProof != null) {
      const record = globalThis.__computaChatSubmissionState?.lastVerified;
      diagnostic.allowBoundFirstUserExpansion = input.allowBoundFirstUserExpansion === true;
      diagnostic.allowProvisionalFirstUserExpansion = input.allowProvisionalFirstUserExpansion === true;
      diagnostic.boundRootSame = record?.sequence === 1 && record.root === root;
      diagnostic.boundBodySame = record?.sequence === 1 && record.body === body;
      diagnostic.boundOldRootConnected = record?.sequence === 1 && record.root?.isConnected === true;
      diagnostic.boundOldBodyConnected = record?.sequence === 1 && record.body?.isConnected === true;
      diagnostic.boundNativePinMatches = record?.sequence === 1 && pinned?.marker === marker
        && pinned?.fingerprint === record.fingerprint && input.expectedFirstUserFingerprint === record.fingerprint
        && chatGPTSubmissionPins(record);
    }
    Object.assign(diagnostic, chatGPTFirstUserBodyObservation(root, body, rendered, markerLine, roots));
    const initialExpansion = globalThis.__computaModelFirstExpansion;
    if (initialExpansion != null) Object.assign(diagnostic, initialExpansion.initialTransitionDiagnostic
      || chatGPTInitialExpansionFacts(initialExpansion, root, body));
    const recoveryLifecycle = chatGPTRecoveryLifecycle(captured.recoveryPath);
    if (recoveryLifecycle) diagnostic.recoveryLifecycle = recoveryLifecycle;
    if (scope === 'first_insert' || scope === 'first_submit') {
      diagnostic.firstPromptPresent = typeof globalThis.__computaModelFirstPrompt === 'string';
      diagnostic.firstPromptMatches = globalThis.__computaModelFirstPrompt === input.prompt;
    }
    if (typeof fingerprint === 'string') {
      if (typeof pinned?.fingerprint === 'string') diagnostic.pinnedFingerprintMatch = pinned.fingerprint === fingerprint;
      if (typeof input.expectedFirstUserFingerprint === 'string') diagnostic.nativeFingerprintMatch = input.expectedFirstUserFingerprint === fingerprint;
    }
    if (firstSnapshot) diagnostic.snapshot = { rootSame: root === firstSnapshot.root,
      bodySame: !!root && chatGPTUserBody(root) === firstSnapshot.body, bodyConnected: firstSnapshot.body.isConnected,
      textSame: normalizedFirstBody(firstSnapshot.body) === firstSnapshot.text,
      countSame: roots.length === ownedUserCount || allowSubmittedUser && roots.length === ownedUserCount + 1,
      urlSame: document.URL === input.expectedURL, originSame: location.origin === 'https://chatgpt.com',
      ownerSame: globalThis.__computaModelOwner === input.ownerToken };
    const serialized = JSON.stringify(diagnostic);
    return serialized.length <= 8_192 ? serialized : undefined;
  } catch { return undefined; }
}
function chatGPTFirstUserFailure(reason, scope, captured = {}, allowSubmittedUser = false, fingerprint = firstUserFingerprint) {
  // The outer snapshot guard can repeat the same first-user rejection after an
  // inner model precheck. Keep its first finite cause without changing either guard.
  const debugStructure = firstUserRejectionDiagnostic
    || chatGPTFirstUserStructure(reason, scope, captured, allowSubmittedUser, fingerprint);
  if (debugStructure) firstUserRejectionDiagnostic = debugStructure;
  const modelDiagnostic = (globalThis.__computaModelBoundFirstExpansion || globalThis.__computaModelFirstExpansion)?.modelFailure?.modelDiagnostic;
  return chatGPTWithRecoveryLifecycle({ error: 'conversation_changed', detail: 'first_user_message', ...(debugStructure ? { debugStructure } : {}),
    ...(modelDiagnostic ? { modelDiagnostic } : {}) }, captured.recoveryPath);
}
const snapshotUnchanged = (allowSubmittedUser = false) => {
  const current = chatGPTMessageRoots('user');
  return window === window.top && location.origin === "https://chatgpt.com" && document.URL === input.expectedURL
    && globalThis.__computaModelOwner === input.ownerToken
    && (current.length === ownedUserCount || allowSubmittedUser && current.length === ownedUserCount + 1)
    && current[0] === firstSnapshot.root && firstSnapshot.body.isConnected
    && chatGPTUserBody(current[0]) === firstSnapshot.body
    && normalizedFirstBody(firstSnapshot.body) === firstSnapshot.text;
};
const finalReadContextFailure = observed => {
  // A rejected picker read already prevents admission. Preserve its precise
  // diagnostics and the existing outer lineage-error ordering.
  if (observed.error || input.expectedModelChoice == null && input.action !== 'verifyProductMode'
    || !['prepare', 'verifyModel', 'verifyProductMode'].includes(input.action)) return null;
  if (window !== window.top || location.origin !== 'https://chatgpt.com' || document.URL !== input.expectedURL
    || globalThis.__computaModelOwner !== input.ownerToken)
    return { error: 'document_changed', detail: 'model_read_context' };
  // Verification retains the explicit acknowledged-append branch below.
  // Preparation cannot acquire a new message while its final proof awaits.
  if (input.action === 'prepare') {
    const currentCount = chatGPTMessageRoots('user').length;
    if (currentCount !== ownedUserCount) return chatGPTUserCountFailure('preparation_final_read', ownedUserCount, currentCount);
  }
  if (input.action === 'verifyProductMode') {
    const product = chatGPTProductModeProof();
    if (!product) return { error: 'product_mode_unverified' };
    // Product-only reads retain provenance before the actual temporary click
    // and while an owned model popup hides its off-temp control. The returned
    // physical temporary boolean is independent; native permits only its
    // narrowly claimed pending picker phase to progress with it false.
    return null;
  }
  if (!chatGPTTemporaryVerified()) return { error: 'temporary_mode_unverified' };
  return null;
};
if (input.pendingSubmissionProductRecheck != null) {
  // The explicitly scoped native post-Send recheck observes product controls
  // only. It precedes native dispatch acknowledgment and cannot bind the newly
  // rendered user, even when the optimistic echo already contains every byte.
  const request = input.pendingSubmissionProductRecheck;
  const state = globalThis.__computaChatSubmissionState, record = state?.pending, parent = state?.lastVerified;
  const first = globalThis.__computaModelFirstProof;
  if (input.action !== 'verifyProductMode' || !request || typeof request !== 'object' || Array.isArray(request)
    || Object.keys(request).sort().join(',') !== 'fingerprint,sequence'
    || !record || record.phase !== 'send_claimed' || record.root != null || record.body != null
    || record.expansionAttempted !== false || request.sequence !== record.sequence || request.fingerprint !== record.fingerprint
    || input.submissionSequence !== record.sequence || input.submissionMarker !== record.marker
    || !chatGPTSubmissionPins(record) || record.document !== document || record.owner !== state.owner
    || !chatGPTSubmissionContext(state) || ![record.sequence - 1, record.sequence].includes(ownedUserCount)
    || (record.sequence === 1
      ? parent != null || first != null || input.expectedFirstUserFingerprint != null || globalThis.__computaModelLastSubmissionCount !== 0
      : !parent || parent.sequence !== record.sequence - 1 || !chatGPTSubmissionPins(parent)
        || !chatGPTSubmissionBodyIntact(parent, ownedMessages) || !first || first.marker !== input.expectedFirstUserMarker
        || first.fingerprint !== input.expectedFirstUserFingerprint
        || globalThis.__computaModelLastSubmissionCount !== record.sequence - 1))
    return chatGPTSubmissionFailure(state, 'observe_product_ack', record);
  if (ownedUserCount === record.sequence) {
    const root = ownedMessages[record.sequence - 1], body = root && chatGPTUserBody(root);
    const rendered = body && chatGPTSubmissionBodyText(body, record.canonical);
    if (!root?.isConnected || !body?.isConnected || !rendered || rendered !== record.canonical
      && (rendered.length >= record.canonical.length || !record.canonical.startsWith(rendered)
        || rendered.includes(`Computa session marker: ${record.marker}`)))
      return chatGPTSubmissionFailure(state, 'observe_product_ack_body', record);
  }
  const product = chatGPTProductModeAction(input);
  return product.error ? product : { ...product, temporary: chatGPTTemporaryVerified() };
}
if (ownedUserCount > 0) {
  const marker = input.expectedFirstUserMarker;
  const first = chatGPTUserBody(ownedMessages[0]);
  let rendered = normalizedFirstBody(first);
  const firstSubmissionState = globalThis.__computaChatSubmissionState;
  const firstPending = firstSubmissionState?.pending;
  if (firstPending?.sequence === 1 && firstPending.phase === 'send_claimed') {
    const optimistic = chatGPTOptimisticSubmissionPending(firstSubmissionState, firstPending,
      ownedMessages, ownedMessages[0], first, rendered);
    if (optimistic) return optimistic;
  }
  const consumedExpansion = globalThis.__computaModelFirstExpansion;
  const consumedBoundExpansion = globalThis.__computaModelBoundFirstExpansion;
  let boundRefresh = null, boundRouteContinuation = null;
  // A display recovery is one-shot too. Even a later complete body cannot
  // revive a failed/unfinished claim or turn it into submission authority.
  if (consumedBoundExpansion != null && (consumedBoundExpansion.outcome !== 'expanded'
    || consumedBoundExpansion.verified !== true)) {
    const candidate = consumedBoundExpansion;
    if (candidate.routeDiscard && candidate.routeDiscardConsumed !== candidate.routeDiscard) {
      if (!chatGPTContinueBoundFirstRoute(candidate))
        return chatGPTFirstUserFailure('snapshot_before_action', 'digest', { roots: ownedMessages, body: first, rendered, recoveryPath: 'spent_recovery' });
      if (candidate.awaitingNativeRefresh === true) boundRefresh = candidate;
      else {
        boundRouteContinuation = candidate;
        if (candidate.initialRoute === true) chatGPTInitialRouteRecovery = candidate;
      }
    } else {
      const unused = candidate.refreshClaimed !== true;
      candidate.refreshClaimed = true;
      if (input.allowBoundFirstUserRemountRefresh !== true || !unused || candidate.remount !== true
        || candidate.awaitingNativeRefresh !== true || candidate.outcome !== 'expanded'
        || !chatGPTFirstUserExpansionContext(candidate) || rendered !== candidate.canonical)
        return chatGPTFirstUserFailure('snapshot_before_action', 'digest', { roots: ownedMessages, body: first, rendered, recoveryPath: 'spent_recovery' });
      // Native may combine a certified route edge with this already-issued
      // replacement receipt. Account for that edge before a later allowed
      // promotion crosses the fresh hash; neither allowance is replenished.
      if (candidate.routeURL !== input.expectedURL && !chatGPTConsumeBoundFirstRoute(candidate))
        return chatGPTFirstUserFailure('snapshot_before_action', 'digest', { roots: ownedMessages, body: first, rendered, recoveryPath: 'spent_recovery' });
      boundRefresh = candidate;
    }
  }
  let expansionRejected = false;
  if (globalThis.__computaModelFirstProof == null && consumedExpansion != null && chatGPTInitialRouteRecovery == null
    && input.firstUserExpansionRouteContinuation != null) {
    expansionRejected = !await chatGPTContinueFirstUserExpansion(consumedExpansion);
    rendered = normalizedFirstBody(first);
  }
  if (globalThis.__computaModelFirstProof == null && consumedExpansion != null && chatGPTInitialRouteRecovery == null
    && (consumedExpansion.outcome !== 'expanded' || !chatGPTFirstUserExpansionContext(consumedExpansion)
      || consumedExpansion.root !== ownedMessages[0] || consumedExpansion.body !== first
      || consumedExpansion.marker !== marker || rendered !== consumedExpansion.expandedText))
    // A consumed local claim cannot acquire first-message or cleanup authority
    // on a later read after failure, replacement, or a different full body.
    return chatGPTFirstUserFailure('snapshot_before_action', 'digest', { roots: ownedMessages, body: first, rendered, recoveryPath: 'initial_claim' });
  let expansion; const expansionStarted = chatGPTSyncWorkStart();
  try { expansion = boundRouteContinuation || chatGPTInitialRouteRecovery || (boundRefresh ? null : globalThis.__computaModelFirstProof != null
    && (input.allowBoundFirstUserExpansion === true || input.allowProvisionalFirstUserExpansion === true)
    ? chatGPTBoundFirstUserExpansionCandidate(ownedMessages[0], first, rendered)
    : chatGPTFirstUserExpansionCandidate(ownedMessages[0], first, rendered)); }
  finally { chatGPTSyncWorkEnd(4, expansionStarted); }
  if (expansion && expansion !== chatGPTInitialRouteRecovery && expansion !== boundRouteContinuation) {
    expansionRejected = !await chatGPTExpandFirstUser(expansion);
    // A display click can mutate the body before a later guard rejects it.
    // Keep diagnostics current; a failed attempt never falls through to bind.
    rendered = normalizedFirstBody(first);
  }
  const markerLine = `Computa session marker: ${marker}`;
  const renderedLines = rendered.split("\n");
  if (typeof marker !== "string" || !/^[a-f0-9-]{36}$/i.test(marker)
    || globalThis.__computaModelFirstSubmitted !== true || globalThis.__computaModelFirstMarker !== marker
    || rendered.length > 180_200
    || renderedLines.at(-1) !== markerLine || renderedLines.filter(line => line === markerLine).length !== 1
    || !renderedLines.slice(0, -1).join("\n").trim())
    return chatGPTFirstUserFailure(() => typeof marker !== 'string' || !/^[a-f0-9-]{36}$/i.test(marker) ? 'marker_invalid'
      : globalThis.__computaModelFirstSubmitted !== true ? 'submission_unclaimed'
        : globalThis.__computaModelFirstMarker !== marker ? 'marker_mismatch'
          : rendered.length > 180_200 ? 'body_limit' : renderedLines.at(-1) !== markerLine ? 'marker_not_final'
            : renderedLines.filter(line => line === markerLine).length !== 1 ? 'marker_duplicate' : 'body_empty',
      'marker_validation', { roots: ownedMessages, body: first, rendered });
  if (expansionRejected)
    return chatGPTFirstUserFailure('snapshot_before_action', 'digest', { roots: ownedMessages, body: first, rendered, recoveryPath: 'expansion_rejected' });
  firstSnapshot = { root: ownedMessages[0], body: first, text: rendered };
  websiteModelDiagnosticPhase('first_user_hash');
  const digest = await crypto.subtle.digest("SHA-256", new TextEncoder().encode(rendered));
  const fingerprint = [...new Uint8Array(digest)].map(byte => byte.toString(16).padStart(2, "0")).join("");
  const boundRecovery = expansion?.bound ? expansion : boundRefresh;
  const gapHashFailure = chatGPTUserRootGapReadFailure();
  if (gapHashFailure) return gapHashFailure;
  let boundHashFailure = 'none', boundHashContextFailure = null;
  const rejectBoundHash = (rule, value) => { if (value && boundHashFailure === 'none') boundHashFailure = rule; return value; };
  if (boundRecovery && (rejectBoundHash('context', (boundHashContextFailure = chatGPTFirstUserExpansionContextFailure(boundRecovery)) !== null)
    || rejectBoundHash('rendered', rendered !== boundRecovery.canonical)
    || rejectBoundHash('fingerprint', fingerprint !== boundRecovery.fingerprint))) {
    const continued = chatGPTPendingFirstRouteDiscard(boundRecovery, fingerprint, 'body_hash')
      || chatGPTBoundFirstRouteDiscard(boundRecovery, fingerprint, 'body_hash');
    if (continued) return continued;
    chatGPTLatchCertificateFailure(boundRecovery, 'body_hash', boundHashFailure, boundHashContextFailure);
    return chatGPTFirstUserFailure('pinned_fingerprint', 'digest', { roots: ownedMessages, body: first, rendered }, false, fingerprint);
  }
  if (!snapshotUnchanged()) return websiteModelAcknowledgedUserAppend(input, ownedUserCount, chatGPTMessageRoots('user').length,
    { snapshotIntact: snapshotUnchanged(true), fingerprint }, chatGPTTemporaryVerified())
    || await chatGPTFirstReplacementObservation(input, ownedUserCount, firstSnapshot,
      { roots: () => chatGPTMessageRoots('user'), body: chatGPTUserBody, text: normalizedFirstBody,
        identity: () => null, temporary: chatGPTTemporaryVerified })
    || chatGPTFirstUserFailure('snapshot_before_action', 'digest', { recoveryPath: 'hash_snapshot' }, false, fingerprint);
  if (!chatGPTProductModeProof()) return { error: 'product_mode_unverified' };
  if (!chatGPTTemporaryVerified()) return { error: "temporary_mode_unverified" };
  if (expansion?.remount && !expansion.provisional && !expansion.initialRoute) {
    const certified = await chatGPTCertifyBoundFirstRemount(expansion, fingerprint)
      || chatGPTFirstUserFailure('snapshot_before_action', 'digest');
    const gapCertificateFailure = chatGPTUserRootGapReadFailure();
    if (chatGPTInvocationUserRootGap) {
      chatGPTInvocationUserRootGap.readFinished = true;
      if (gapCertificateFailure || certified.error !== 'first_user_observation_replaced')
        chatGPTInvocationUserRootGap.outcome = 'rejected';
    }
    return gapCertificateFailure || certified;
  }
  firstUserFingerprint = fingerprint;
  const pinned = globalThis.__computaModelFirstProof;
  if (pinned) {
    if (pinned.marker !== marker || pinned.fingerprint !== firstUserFingerprint
      || input.expectedFirstUserFingerprint !== pinned.fingerprint
        && !(input.expectedFirstUserFingerprint == null && input.allowFirstUserBinding === true
          && input.action === "inspect" && ownedUserCount === 1))
      return chatGPTFirstUserFailure(() => pinned.marker !== marker ? 'marker_mismatch'
        : pinned.fingerprint !== firstUserFingerprint ? 'pinned_fingerprint' : 'native_fingerprint', 'binding');
  } else {
    // Only the native pending first submission may bind rendered lineage.
    // Markdown is lossy; exact outbound bytes were checked before one Send.
    if (input.action !== "inspect" || input.allowFirstUserBinding !== true || ownedUserCount !== 1
      || input.expectedFirstUserFingerprint != null)
      return chatGPTFirstUserFailure('binding_not_authorized', 'binding');
  }
  // Pin only after this same document still confirms the owned temporary chat.
  const observed = await websiteModelFinalGuard('chatgpt', input, await chatGPTGuardedPageAction(input, firstUserFingerprint), chatGPTTemporaryVerified);
  // A completed same-node display recovery uses the ordinary action's model
  // read, rather than the remount certifier. Preserve the same strictly bounded
  // route witness if that read crosses the URL after the full hash, including
  // a successful result whose awaited return crossed before this snapshot.
  // It returns no answer or ownership proof; native must certify the edge and
  // request the existing fresh complete proof before any result is admitted.
  if (boundRecovery && document.URL !== input.expectedURL
    && (!observed.error || observed.error === 'document_changed')) {
    const discarded = chatGPTPendingFirstRouteDiscard(boundRecovery, fingerprint, 'model_read')
      || chatGPTBoundFirstRouteDiscard(boundRecovery, fingerprint, 'model_read');
    if (discarded) return discarded;
  }
  if (!observed.error && !chatGPTProductModeProof()) return { error: 'product_mode_unverified' };
  const readContextFailure = finalReadContextFailure(observed);
  if (readContextFailure) return chatGPTWithRecoveryLifecycle(readContextFailure);
  if (observed.error === 'first_user_observation_replaced') return observed;
  if (['inspect', 'verifyModel', 'verifyProductMode'].includes(input.action) && chatGPTMessageRoots('user').length !== ownedUserCount) {
    const append = websiteModelAcknowledgedUserAppend(input, ownedUserCount, chatGPTMessageRoots('user').length,
      { snapshotIntact: snapshotUnchanged(true), fingerprint: firstUserFingerprint }, chatGPTTemporaryVerified());
    if (append) return append;
  }
  if (!snapshotUnchanged(input.action === "submit"))
    return await chatGPTFirstReplacementObservation(input, ownedUserCount, firstSnapshot,
      { roots: () => chatGPTMessageRoots('user'), body: chatGPTUserBody, text: normalizedFirstBody,
        identity: () => null, temporary: chatGPTTemporaryVerified })
      || chatGPTFirstUserFailure('snapshot_after_action', 'action_final_guard', { recoveryPath: 'action_snapshot' }, input.action === 'submit');
  if (observed.error) return chatGPTWithRecoveryLifecycle(observed);
  if (boundRecovery && !chatGPTFirstUserExpansionContext(boundRecovery))
    return chatGPTFirstUserFailure('snapshot_after_action', 'action_final_guard');
  if (!chatGPTProductModeProof()) return { error: 'product_mode_unverified' };
  if (!chatGPTTemporaryVerified()) return { error: "temporary_mode_unverified" };
  if (!pinned) {
    if (observed.temporary !== true) return { error: "temporary_mode_unverified" };
    globalThis.__computaModelFirstProof = { marker, fingerprint: firstUserFingerprint };
  }
  firstUserVerified = true;
  // Native may adopt the first fingerprint in a nested inspect after an outer
  // read already pinned JS lineage. Carry this metadata until native binding;
  // its existing once-per-session log gate decides which read records it.
  const firstUserDebugStructure = input.action === 'inspect' && input.allowFirstUserBinding === true
    && input.expectedFirstUserFingerprint == null && ownedUserCount === 1
      ? chatGPTFirstUserStructure('first_bound', 'binding') : undefined;
  const result = { ...observed, firstUserVerified, firstUserFingerprint, firstUserMarkerVerified: true,
    ...(firstUserDebugStructure ? { firstUserDebugStructure } : {}) };
  const finalizationState = globalThis.__computaChatSubmissionState;
  chatGPTLatchRecoveryFinalization(boundRecovery, 'entered');
  let finalized;
  try {
    finalized = chatGPTPreparationResult(chatGPTFinalizeResponseRead(finalizationState != null ? await chatGPTSubmissionResult(input, result) : result));
  } catch (error) {
    chatGPTLatchRecoveryFinalization(boundRecovery, 'threw');
    throw error;
  }
  const context = chatGPTSubmissionContextFailure;
  const recoveryRecord = boundRecovery?.record;
  const pendingRecoveryRecord = (boundRecovery?.initialRoute === true || boundRecovery?.pendingPrivate === true)
    && finalizationState?.pending === recoveryRecord && finalizationState?.lastVerified == null
    && recoveryRecord?.phase === 'send_claimed' && recoveryRecord.root == null && recoveryRecord.body == null;
  // A provisional remount can start after JS verified the first submission
  // but before native adopted it. Its URL-discarded rehash still retains the
  // detached original physical pins; it has no bound replacement certificate.
  const provisionalRecoveryRecord = chatGPTProvisionalRecoveryRecord(boundRecovery, finalizationState);
  const discardedURLRead = finalized.error === 'document_changed' && finalized.detail === 'model_read_context'
    && input.action === 'inspect' && (pendingRecoveryRecord || provisionalRecoveryRecord)
    && input.allowProvisionalFirstUserExpansion === true && input.allowFirstUserBinding === true
    && input.expectedFirstUserFingerprint == null && input.allowBoundFirstUserRemountRefresh !== true
    && finalizationState && !finalizationState.revoked && finalizationState.document === document
    && finalizationState.owner === input.ownerToken && globalThis.__computaChatSubmissionState === finalizationState
    && globalThis.__computaModelOwner === finalizationState.owner
    && recoveryRecord.sequence === 1 && recoveryRecord.nativeFirstPinned !== true
    && recoveryRecord.fingerprint === boundRecovery.fingerprint && chatGPTSubmissionPins(recoveryRecord)
    && globalThis.__computaModelFirstProof?.marker === boundRecovery.marker
    && globalThis.__computaModelFirstProof?.fingerprint === boundRecovery.fingerprint
    && websiteChatInvocationLease != null && globalThis.__computaChatActiveInvocation === websiteChatInvocationLease
    && window === window.top && input.provider === 'chatgpt' && location.origin === 'https://chatgpt.com'
    && document.URL !== input.expectedURL && context?.state === finalizationState && context.checks.urlMatches === false
    && chatGPTSubmissionContextCheckKeys.slice(0, chatGPTSubmissionContextCheckKeys.indexOf('urlMatches'))
      .every(key => context.checks[key] === true);
  // This flag certifies only the already completed, fully hashed display
  // recovery. An independent submission read discarded solely for a crossed
  // URL does not undo that display proof. Native must still certify the route
  // and obtain fresh complete submission proof; this read returns no answer.
  // Publish only after classification: throws and every other error leave the
  // spent claim unverified, without exposing temporary success across await.
  if (boundRecovery && globalThis.__computaModelBoundFirstExpansion === boundRecovery
    && (!finalized.error || discardedURLRead)) boundRecovery.verified = true;
  chatGPTLatchRecoveryFinalization(boundRecovery, 'returned', finalized, discardedURLRead);
  // The granted remount refresh can cross the route during its final full
  // submission hash too. Keep only the existing certificate and bounded native
  // route handoff; no result, verified flag, fresh click or renewed deadline.
  if (boundRecovery && finalized.error === 'document_changed' && finalized.detail === 'model_read_context') {
    const discarded = chatGPTBoundFirstRouteDiscard(boundRecovery, fingerprint, 'finalization_hash');
    if (discarded) return discarded;
  }
  const gapFinalFailure = chatGPTUserRootGapReadFailure();
  if (gapFinalFailure) return gapFinalFailure;
  if (chatGPTInvocationUserRootGap) {
    chatGPTInvocationUserRootGap.readFinished = true;
    if (finalized.error) chatGPTInvocationUserRootGap.outcome = 'rejected';
  }
  return chatGPTWithRecoveryLifecycle(finalized);
}
if (input.expectedFirstUserFingerprint != null)
  return chatGPTFirstUserFailure('first_missing', 'first_missing');
chatGPTPreparationRecord('outerSetupMs', chatGPTPreparationTiming.started);
const observed = await websiteModelFinalGuard('chatgpt', input, await chatGPTGuardedPageAction(input), chatGPTTemporaryVerified);
const outerFinalizationStarted = chatGPTPreparationNow();
if (!observed.error && observed.chatModeReady && !chatGPTProductModeProof()) return { error: 'product_mode_unverified' };
const readContextFailure = finalReadContextFailure(observed);
if (readContextFailure) return readContextFailure;
if (['inspect', 'verifyModel', 'verifyProductMode'].includes(input.action)) {
  const currentCount = chatGPTMessageRoots('user').length;
  if (currentCount !== ownedUserCount)
    return websiteModelAcknowledgedUserAppend(input, ownedUserCount, currentCount, null, chatGPTTemporaryVerified())
      || chatGPTUserCountFailure('outer_final_read', ownedUserCount, currentCount);
}
const result = { ...observed, firstUserVerified, firstUserFingerprint };
const finalized = chatGPTFinalizeResponseRead(globalThis.__computaChatSubmissionState != null ? await chatGPTSubmissionResult(input, result) : result);
chatGPTPreparationRecord('outerFinalizationMs', outerFinalizationStarted);
return chatGPTPreparationResult(chatGPTUnsubmittedDraftCleanupResult(chatGPTPreparedEditorReadinessResult(chatGPTFirstChatReadinessResult(finalized))));
