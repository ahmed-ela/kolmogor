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

// A fenced envelope keeps JSON escapes out of the website's Markdown parser.
// Admit only one literal code body with no author prose elsewhere in this answer.
function modelResponseExtraction(answer) {
  const flags = { literalCodeValidJSON: null, literalCodeKnownEnvelopeType: null, repeatedIdenticalToolCalls: null, isolatedJSONCodeBlock: null,
    selectedExtraction: 'rendered_fallback', extractionReason: 'absent_answer' };
  let rendered = '', blocks = [], code = null;
  const fallback = reason => ({ text: rendered, blocks, code, flags: { ...flags, extractionReason: reason } });
  if (!answer) return fallback('absent_answer');
  rendered = (answer.innerText || answer.textContent || '').trim();
  blocks = [...answer.querySelectorAll('pre')];
  // This finite fact can restrict the existing one-shot format correction,
  // never extract either call or authorize execution from the rejected reply.
  if (blocks.length === 2) {
    flags.repeatedIdenticalToolCalls = false;
    const codes = blocks.map(block => [...block.querySelectorAll('code')]);
    if (!blocks[0].contains(blocks[1]) && !blocks[1].contains(blocks[0])
      && codes.every(items => items.length === 1) && answer.querySelectorAll('code').length === 2) {
      const first = codes[0][0].textContent || '', second = codes[1][0].textContent || '';
      if (first.length > 0 && first.length <= 220_000 && first === second
        && new TextEncoder().encode(first).length <= 220_000) {
        try {
          const envelope = JSON.parse(first);
          flags.repeatedIdenticalToolCalls = !!envelope && !Array.isArray(envelope) && envelope.type === 'tool_calls';
        } catch { /* Unknown or malformed literal content remains ineligible. */ }
      }
    }
  }
  if (blocks.length !== 1) return fallback(blocks.length ? 'multiple_pre' : 'missing_pre');
  const codes = [...blocks[0].querySelectorAll('code')];
  if (codes.length !== 1) return fallback(codes.length ? 'multiple_code' : 'missing_code');
  code = codes[0];
  const raw = code.textContent || '';
  if (raw.length > 220_000) return fallback('oversized_code');
  let envelope;
  try { envelope = JSON.parse(raw); flags.literalCodeValidJSON = true; }
  catch { flags.literalCodeValidJSON = false; }
  if (flags.literalCodeValidJSON) {
    const knownType = envelope && !Array.isArray(envelope) && ['message', 'tool_calls'].includes(envelope.type);
    flags.literalCodeKnownEnvelopeType = knownType ? envelope.type : 'unknown';
    if (!knownType) {
      // Report the shape of the already parsed literal only. Extraction and
      // correction still use the original rendered fallback and reason.
      let rootKind = typeof envelope;
      if (envelope === null) rootKind = 'null';
      else if (Array.isArray(envelope)) rootKind = 'array';
      else if (rootKind === 'boolean') rootKind = 'bool';
      const isObject = rootKind === 'object';
      const knownKeys = isObject
        ? ['type', 'text', 'phase', 'calls', 'commentary', 'tool_calls', 'message', 'answer', 'output', 'result', 'content']
          .filter(key => Object.hasOwn(envelope, key))
        : [];
      let typeClass = 'not_applicable';
      if (isObject) {
        typeClass = 'missing';
        if (Object.hasOwn(envelope, 'type')) typeClass = typeof envelope.type === 'string' ? 'other_string' : 'non_string';
      }
      flags.unknownLiteralEnvelope = { rootKind, typeClass, knownKeys,
        unknownKeyCount: isObject ? Object.keys(envelope).length - knownKeys.length : 0 };
      return fallback('unknown_envelope_type');
    }
  }
  const inspectCodeScope = () => {
    // Observed Claude code chrome: the language label and icon control are
    // siblings of this sole pre inside the provider's exact code-block wrapper.
    // Only these verified nodes can be skipped; authored surrounding text cannot.
    const wrapper = blocks[0].closest('div.relative.border-border-400');
    const chrome = new Set();
    if (wrapper && wrapper !== answer && answer.contains(wrapper)
      && wrapper.querySelectorAll('pre').length === 1 && wrapper.querySelectorAll('code').length === 1) {
      const labels = [...wrapper.querySelectorAll('div.text-text-500.font-small.pb-0, div.text-secondary.text-caption-regular.font-sans.pb-0')].filter(node =>
        modelVisible(node) && !node.closest('pre') && node.childElementCount === 0 && (node.textContent || '').trim() === 'json');
      const controls = [...wrapper.querySelectorAll('div.absolute.right-0.h-8.px-2.items-center.inline-flex button.cds-reset.relative.isolate.inline-flex.shrink-0.items-center')]
        .filter(node => modelVisible(node) && !node.closest('pre') && /^[\uE000-\uF8FF]$/u.test((node.textContent || '').trim()));
      if (labels.length === 1 && controls.length === 1) { chrome.add(labels[0]); chrome.add(controls[0]); }
    }
    let visited = 0, scanLimit = false, unrecognizedControl = false, controlDiagnosticUnavailable = false;
    const onlyCodeAndWhitespace = node => {
      if (++visited > 10_000) { scanLimit = true; return false; }
      if (node === code || chrome.has(node)) return true;
      if (node.nodeType === 3) return /^\s*$/.test(node.textContent || '');
      if (node.nodeType !== 1) return true;
      // Empty controls must not qualify as isolated JSON. This extra fact is
      // diagnostic only; preserve the existing text-extraction traversal.
      try {
        const tag = node.tagName.toLowerCase(), role = node.getAttribute('role');
        unrecognizedControl ||= ['button', 'input', 'select', 'textarea', 'summary', 'iframe', 'object', 'embed'].includes(tag)
          || tag === 'a' && node.getAttribute('href') !== null
          || ['button', 'link', 'textbox', 'checkbox', 'radio', 'switch', 'slider', 'spinbutton', 'combobox', 'listbox', 'menuitem', 'menuitemradio', 'menuitemcheckbox'].includes(role)
          || node.getAttribute('contenteditable') !== null && node.getAttribute('contenteditable') !== 'false';
      } catch { controlDiagnosticUnavailable = true; }
      // Actual controls inside this pre are code-block chrome for the legacy
      // extraction path, but are not recognized isolation chrome above.
      if (node.tagName.toLowerCase() === 'button' && blocks[0].contains(node)) return true;
      return [...node.childNodes].every(onlyCodeAndWhitespace);
    };
    const isolated = onlyCodeAndWhitespace(answer);
    return { isolated, scanLimit, unrecognizedControl, controlDiagnosticUnavailable, chrome };
  };
  let scope;
  try { scope = inspectCodeScope(); }
  catch (error) {
    // Unavailable diagnostic shape cannot change the malformed reply's error.
    if (!flags.literalCodeValidJSON) return fallback('invalid_json');
    throw error;
  }
  try {
    // This structural fact restricts the existing one-shot format correction.
    // Malformed JSON still returns the complete rendered reply, never repaired,
    // extracted or dispatched. Only observed JSON chrome can surround this code.
    if (!scope.controlDiagnosticUnavailable) flags.isolatedJSONCodeBlock = scope.isolated && !scope.scanLimit
      && !scope.unrecognizedControl && scope.chrome.size === 2
      && answer.querySelectorAll('code').length === 1 && raw.trim().length > 0
      && new TextEncoder().encode(raw).length <= 220_000
      && [...code.classList].filter(name => name.startsWith('language-')).every(name => name === 'language-json');
  } catch { flags.isolatedJSONCodeBlock = null; }
  if (!flags.literalCodeValidJSON) return fallback('invalid_json');
  if (!scope.isolated) return fallback(scope.scanLimit ? 'outside_scan_limit' : 'outside_content');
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

// Fixed Claude DOM adapter. Only native structured input runs this private-world program.
function modelVisible(node) {
  return !!node && node.isConnected && node.getClientRects().length > 0
    && getComputedStyle(node).visibility !== "hidden" && !node.closest('[inert], [aria-hidden="true"]');
}
function modelEnabled(node) { return modelVisible(node) && !node.disabled && node.getAttribute('aria-disabled') !== 'true'; }
function modelFind(selectors) { return selectors.flatMap(selector => [...document.querySelectorAll(selector)]).find(modelVisible); }
const modelClaudeSendSelector = 'button[data-testid="chat-input-send"][aria-label="Send message"]';
function modelClaudeEndSendTrace() {
  try {
    globalThis.__computaClaudeSendTrace?.observer.disconnect?.();
    globalThis.__computaClaudeSendTrace = null;
  } catch { /* Diagnostics cannot affect editor actions. */ }
}
function modelClaudeStartSendTrace(composer) {
  modelClaudeEndSendTrace();
  try {
    const candidates = document.querySelectorAll(modelClaudeSendSelector);
    if (candidates.length !== 1) return;
    const send = candidates[0];
    const trace = { owner: input.ownerToken, document, url: document.URL, composer, send,
      count: 0, overflow: false, nativeDisabledCleared: false, ariaDisabledCleared: false };
    trace.consume = records => {
      trace.count += records.length;
      if (trace.count > 64) {
        trace.overflow = true;
        trace.observer.disconnect?.();
        return;
      }
      let disabled = send.getAttribute('disabled'), ariaDisabled = send.getAttribute('aria-disabled');
      // Old values preserve a clear-and-restore within one observer delivery.
      for (let index = records.length - 1; index >= 0; index--) {
        const { attributeName, oldValue } = records[index];
        if (attributeName === 'disabled') {
          if (oldValue !== null && disabled === null) trace.nativeDisabledCleared = true;
          disabled = oldValue;
        } else if (attributeName === 'aria-disabled') {
          if (oldValue === 'true' && ariaDisabled !== 'true') trace.ariaDisabledCleared = true;
          ariaDisabled = oldValue;
        }
      }
    };
    trace.observer = new MutationObserver(trace.consume);
    trace.observer.observe(send, { attributes: true, attributeOldValue: true, attributeFilter: ['disabled', 'aria-disabled'] });
    globalThis.__computaClaudeSendTrace = trace;
  } catch { /* Diagnostics cannot affect editor actions. */ }
}
function modelClaudeSendDiagnostic(composer, actual, candidates, selected) {
  try {
    const send = selected || candidates[0];
    const trace = globalThis.__computaClaudeSendTrace;
    const matchingTrace = !!trace && trace.owner === input.ownerToken && trace.document === document
      && trace.url === document.URL && trace.composer === composer;
    const sameTarget = matchingTrace && trace.send === send;
    if (sameTarget) trace.consume(trace.observer.takeRecords?.() || []);
    let lines = 1;
    for (let i = 0; i < actual.length && lines < 4096; i++) if (actual[i] === '\n') lines++;
    // Four candidates means four or more. Text counts use the existing draft comparison's normalized value.
    return { version: 1, candidateCount: Math.min(candidates.length, 4), selectedVisible: !!selected,
      // When no candidate is visible, describe the first exact match only.
      sendHasLayout: !!send?.getClientRects().length, sendCSSHidden: !!send && getComputedStyle(send).visibility === 'hidden',
      sendAriaHidden: !!send?.closest('[aria-hidden="true"]'), sendInert: !!send?.closest('[inert]'),
      sendNativeDisabled: send?.disabled === true, sendAriaDisabled: send?.getAttribute('aria-disabled') === 'true',
      editorKind: composer instanceof HTMLTextAreaElement ? 'textarea'
        : composer.classList.contains('ProseMirror') ? 'prosemirror' : 'contenteditable',
      editorChildElements: Math.min(composer.childElementCount, 16),
      firstChildParagraph: composer.children[0]?.tagName === 'P',
      draftUTF8Bytes: new TextEncoder().encode(actual).length, draftLines: lines,
      mutationTracking: !matchingTrace ? 'unavailable' : !sameTarget ? 'different_target' : trace.overflow ? 'overflow' : 'same_target',
      nativeDisabledCleared: sameTarget && trace.nativeDisabledCleared === true,
      ariaDisabledCleared: sameTarget && trace.ariaDisabledCleared === true };
  } catch { return undefined; }
}
// Abort-only recognition of the observed provider safeguard pause. No authored
// message, editor, quoted code, or arbitrary surrounding text supplies authority.
// The observed warning wrapper admits only its isolated fixed reason CODE;
// all ordinary code and authored content remain excluded.
let modelObservedSafeguardPause = false;
function modelSafeguardsPaused() {
  if (modelObservedSafeguardPause) return true;
  try {
    const authoredBoundary = '[data-testid="assistant-message"], [data-testid="user-message"], [data-perf-reply-text], [data-message-author-role], [data-markdown-text-style], [data-turn], [data-user-message-bubble], model-response, user-query, [contenteditable], [role="textbox"], textarea, input, pre, [role="tooltip"]';
    const boundary = authoredBoundary + ', code';
    const excluded = (node, scope = boundary) => !!node.closest(scope + ', [hidden], [inert], [aria-hidden="true"]')
      || ['hidden', 'collapse'].includes(getComputedStyle(node).visibility) || getComputedStyle(node).display === 'none';
    const normalized = value => value.replace(/\s+/g, ' ').trim().replace(/’/g, "'");
    const labels = [], controls = [];
    // Traverse only bounded non-authored UI. A clipped scan cannot establish
    // the complete conjunction or unique controls. Never retain page text.
    const stack = [{ node: document.body, index: 0 }];
    if (!document.body) return false;
    let visited = 0;
    const controlLabel = node => {
      const aria = node.getAttribute('aria-label');
      if (aria !== null) return aria.length <= 160 ? normalized(aria) : null;
      const parts = [], frames = [{ node, index: 0 }]; let count = 0, length = 0;
      while (frames.length) {
        const frame = frames.at(-1), children = frame.node.childNodes;
        if (frame.index >= children.length) { frames.pop(); continue; }
        if (++count > 32) return null;
        const child = children[frame.index++];
        if (child.nodeType === 3) {
          if (!modelVisible(child.parentElement) || child.length > 160) continue;
          const text = child.textContent || ''; length += text.length;
          if (length > 160) return null;
          parts.push(text);
        } else if (child.nodeType === 1 && !excluded(child)) frames.push({ node: child, index: 0 });
      }
      return normalized(parts.join(''));
    };
    while (stack.length) {
      const frame = stack.at(-1), children = frame.node.childNodes;
      if (frame.index >= children.length) { stack.pop(); continue; }
      if (++visited > 2_048) return false;
      const child = children[frame.index++];
      if (child.nodeType === 3) {
        if (child.length > 256 || !modelVisible(child.parentElement)) continue;
        const label = normalized(child.textContent || '');
        if (label) labels.push(label);
      } else if (child.nodeType === 1) {
        // Observed provider chrome uses CODE for this fixed reason. Do not
        // traverse code or admit quoted reasons outside the warning wrapper.
        if (child.tagName === 'CODE') {
          if (!excluded(child, authoredBoundary) && !child.parentElement?.closest('code')
            && modelVisible(child) && modelVisible(child.closest('[data-testid="asl3-stop-warning"]'))) {
            const nodes = child.childNodes, reason = '[reasoning_extraction]';
            if (nodes.length === 1 && nodes[0].nodeType === 3 && nodes[0].length === reason.length
              && nodes[0].textContent === reason) labels.push(reason);
          }
          continue;
        }
        if (excluded(child)) continue;
        if ((child.tagName === 'BUTTON' || child.getAttribute('role') === 'button') && modelEnabled(child)) {
          const label = controlLabel(child);
          if (label !== null) controls.push(label);
        }
        stack.push({ node: child, index: 0 });
      }
    }
    const warnings = labels.map(label => label.match(/^(.+)'s safeguards flagged this message\. This sometimes happens with safe, normal conversations\.$/))
      .filter(match => match && websiteModelFamilyLabel('claude', match[1]) === match[1]);
    if (warnings.length !== 1 || labels.filter(label => label === 'Paused').length !== 1
      || labels.filter(label => label === '[reasoning_extraction]').length !== 1) return false;
    const family = warnings[0][1], retry = controls.filter(label => label.startsWith('Retry with ') || label.startsWith('Edit and retry with '));
    const continuation = controls.filter(label => label.startsWith('Continue with '));
    if (retry.length !== 1 || !['Retry with ' + family, 'Edit and retry with ' + family].includes(retry[0]) || continuation.length !== 1) return false;
    const other = continuation[0].slice('Continue with '.length);
    if (other === family || websiteModelFamilyLabel('claude', other) !== other) return false;
    modelObservedSafeguardPause = true;
    return true;
  } catch { return false; }
}
function modelSafeguardFailure() { return { error: 'website_response_blocked', detail: 'reasoning_extraction' }; }
function modelOwnershipRejected(observed) {
  return ['document_changed', 'conversation_changed', 'first_user_observation_replaced'].includes(observed.error);
}
// Completion belongs to the latest response's single message-actions bar.
// Claude has changed the Copy button's testid; its observed accessible name
// remains Copy. Author content and unrelated/nested toolbars cannot supply it.
function modelCompletionObservation() {
  const candidates = [...document.querySelectorAll('[data-testid="assistant-message"] [data-perf-reply-text]')].filter(modelVisible);
  const answers = candidates.filter(node => !candidates.some(other => other !== node && other.contains(node)));
  const answer = answers.at(-1), stop = modelFind(['button[aria-label="Stop response"]']);
  const status = modelFind(['[data-testid="response-status-announcer"][role="status"]']);
  const interrupted = !!status && !status.closest('[data-testid="assistant-message"], [data-testid="user-message"]')
    && (status.textContent || '').trim().replace(/’/g, "'") === "Claude's response was interrupted.";
  const streaming = [...document.querySelectorAll('[data-testid="assistant-message"][data-is-streaming="true"]')].some(modelVisible);
  const busy = !!stop || streaming;
  const message = answer?.closest('[data-testid="assistant-message"]');
  const article = answer?.closest('[role="article"]');
  const messages = article ? [...article.querySelectorAll('[data-testid="assistant-message"]')] : [];
  const bodies = article ? [...article.querySelectorAll('[data-perf-reply-text]')] : [];
  const bars = article ? [...article.querySelectorAll('[data-testid="message-actions"]')] : [];
  const outsideAuthoredContent = node => !!node && !node.closest('[data-perf-reply-text], [data-testid="user-message"], pre, code')
    && node.closest('[role="article"]') === article
    && (!node.closest('[data-testid="assistant-message"]') || node.closest('[data-testid="assistant-message"]') === message);
  const scopeOwned = !!article && !article.closest('[data-testid="assistant-message"], [data-testid="user-message"]')
    && messages.length === 1 && messages[0] === message && bodies.includes(answer)
    && bodies.every(body => body === answer || answer.contains(body))
    && article.querySelectorAll('[data-testid="user-message"]').length === 0;
  const actionBar = scopeOwned && bars.length === 1 && outsideAuthoredContent(bars[0]) ? bars[0] : null;
  const copies = actionBar ? [...actionBar.querySelectorAll('button[aria-label="Copy"]')] : [];
  const copy = copies.length === 1 && outsideAuthoredContent(copies[0])
    && copies[0].closest('[data-testid="message-actions"]') === actionBar ? copies[0] : null;
  // A toolbar may use display:contents and have no box of its own. The exact
  // button must be visible; the toolbar must remain semantically enabled.
  const barEnabled = !!actionBar && actionBar.isConnected && !actionBar.disabled
    && actionBar.getAttribute('aria-disabled') !== 'true' && !actionBar.closest('[hidden], [inert], [aria-hidden="true"]')
    && !['hidden', 'collapse'].includes(getComputedStyle(actionBar).visibility) && getComputedStyle(actionBar).display !== 'none';
  const scopedCopies = copies.length, enabledCopies = copy && barEnabled && modelEnabled(copy) ? 1 : 0;
  const answerComplete = !busy && !interrupted && message?.getAttribute('data-is-streaming') === 'false' && enabledCopies === 1;
  return { answers, answer, stop, message, article, actionBar, copy, busy, interrupted, scopedCopies, enabledCopies, answerComplete };
}
// Only the detached-header wait requests this content-free reread.
// A complete-looking snapshot remains diagnostic; current model proof is still
// required by the original action and final guards before publishing any text.
function modelRemountCompletionDiagnostic(guard) {
  try {
    if (guard() !== true) return null;
    const current = modelCompletionObservation();
    const streaming = current.message?.getAttribute('data-is-streaming');
    const count = value => Math.max(0, Math.min(value, 1_000));
    return { logicalAnswerCount: count(current.answers.length), busy: current.busy,
      interrupted: current.interrupted,
      messageStreamingState: !current.message ? 'no_message' : streaming === null ? 'absent'
        : ['true', 'false'].includes(streaming) ? streaming : 'other',
      scopedCopies: count(current.scopedCopies), enabledCopies: count(current.enabledCopies),
      answerComplete: current.answerComplete };
  } catch { return null; }
}
// Diagnostic only: explain the existing completion guard without granting
// completion from a missing, renamed, moved, hidden or disabled control.
function modelCompletionStructure(answer, message, article) {
  // Diagnostics must never turn an otherwise valid adapter read into a failure.
  try {
    const count = nodes => Math.min(nodes.length, 1_000);
    const scoped = selector => article ? [...article.querySelectorAll(selector)] : null;
    const copies = scoped('[data-testid="message-actions"] button[data-testid="action-bar-copy"][aria-label="Copy"]');
    const streaming = message?.getAttribute('data-is-streaming');
    const ancestors = [];
    for (let node = answer?.parentElement; node && ancestors.length < 4; node = node.parentElement) {
      const tag = node.tagName.toLowerCase(), role = node.getAttribute('role');
      const descendants = selector => count(node.querySelectorAll(selector));
      ancestors.push({ depth: ancestors.length + 1,
        tag: ['div', 'section', 'article', 'main', 'form', 'body', 'html'].includes(tag) ? tag : 'other',
        role: role === null ? 'none' : ['article', 'group', 'main', 'log', 'feed', 'region', 'presentation'].includes(role) ? role : 'other',
        isAssistantMessage: node.getAttribute('data-testid') === 'assistant-message',
        assistantDescendants: descendants('[data-testid="assistant-message"]'),
        replyBodyDescendants: descendants('[data-perf-reply-text]'),
        actionBars: descendants('[data-testid="message-actions"]'),
        copyTestIDButtons: descendants('button[data-testid="action-bar-copy"]'),
        copyLabelButtons: descendants('button[aria-label="Copy"]'),
        exactCopyButtons: descendants('button[data-testid="action-bar-copy"][aria-label="Copy"]') });
      if (['body', 'html'].includes(tag)) break;
    }
    return { kind: 'claude_completion_shape_v1', answerPresent: !!answer, messagePresent: !!message,
      messageStreamingState: !message ? null : streaming === null ? 'absent'
        : ['true', 'false'].includes(streaming) ? streaming : 'other',
      articlePresent: !!article, articleIsMessage: article ? article === message : null,
      articleAssistantDescendants: article ? count(scoped('[data-testid="assistant-message"]')) : null,
      articleReplyBodies: article ? count(scoped('[data-perf-reply-text]')) : null,
      articleActionBars: article ? count(scoped('[data-testid="message-actions"]')) : null,
      articleCopyTestIDButtons: article ? count(scoped('[data-testid="message-actions"] button[data-testid="action-bar-copy"]')) : null,
      articleCopyLabelButtons: article ? count(scoped('[data-testid="message-actions"] button[aria-label="Copy"]')) : null,
      articleExactCopyButtons: copies ? count(copies) : null,
      articleVisibleCopies: copies ? count(copies.filter(modelVisible)) : null,
      articleEnabledCopies: copies ? count(copies.filter(modelEnabled)) : null, ancestors };
  } catch { return null; }
}
// Website UI labels may split/reset whitespace; message bytes never use this.
function modelQuotaLabel(text) { return (text || '').replace(/\s+/g, ' ').trim(); }
// Per-evaluation diagnostic snapshots only; no observation grants authority.
let modelLastUsageLimitObservation = null, modelLastTemporaryProof = null;
function modelUsageLimitPopup() {
  const messages = '[data-testid="assistant-message"], [data-testid="user-message"]';
  const headings = [...document.querySelectorAll('h1, h2, h3, [role="heading"]')].filter(node => modelVisible(node)
    && !node.closest(messages) && /^Your free messages return at (?:[1-9]|1[0-2]):[0-5][0-9] (?:AM|PM)$/.test(modelQuotaLabel(node.textContent)));
  if (headings.length !== 1) return null;
  // AX exposes this popup as a container, without a verified dialog role.
  // Require the lowest bounded container coupling its heading and both observed
  // non-purchase controls. The Upgrade button's rendered currency is variable.
  let container = headings[0].parentElement;
  for (let depth = 0; container && depth < 8; depth++, container = container.parentElement) {
    if (['body', 'html'].includes(container.tagName.toLowerCase()) || container.closest(messages)
      || container.querySelector(messages)) return null;
    const buttons = [...container.querySelectorAll('button')].filter(node => modelEnabled(node) && !node.closest(messages));
    const named = text => buttons.filter(node => modelQuotaLabel(node.getAttribute('aria-label') || node.innerText || node.textContent) === text);
    const plans = named('See all plans'), dismiss = named('Not now');
    if (plans.length && dismiss.length) return plans.length === 1 && dismiss.length === 1 && modelVisible(container) ? container : null;
  }
  return null;
}
function modelUsageLimitBanner(diagnostic = null) {
  const messages = '[data-testid="assistant-message"], [data-testid="user-message"]';
  const urlOf = node => { try { return new URL(node.getAttribute('href'), document.URL); } catch { return null; } };
  const support = [...document.querySelectorAll('a[href]')].filter(node => modelVisible(node) && !node.closest(messages)
    && urlOf(node)?.href === 'https://support.claude.com/en/articles/11647753-understanding-usage-and-length-limits');
  if (support.length !== 1) return null;
  let container = support[0].parentElement;
  for (let depth = 0; container && depth < 8; depth++, container = container.parentElement) {
    if (['body', 'html'].includes(container.tagName.toLowerCase()) || container.closest(messages)
      || container.querySelector(messages)) return null;
    const upgrades = [...container.querySelectorAll('a[href]')].filter(node => {
      const url = urlOf(node);
      return modelVisible(node) && !node.closest(messages) && url?.origin === 'https://claude.ai' && !url.username && !url.password
        && url.pathname === '/upgrade' && !url.hash && url.searchParams.size === 2
        && url.searchParams.get('hide_free') === 'true' && url.searchParams.get('from') === 'ratelimit';
    });
    // This is the actual candidate scope used below, not a document-wide
    // diagnostic search. Null means no candidate scope was evaluated.
    if (diagnostic) diagnostic.bannerUpgradeLinkCount = upgrades.length;
    const nodes = [container, ...container.querySelectorAll('*')].slice(0, 256);
    const text = nodes.some(node => {
      if (!modelVisible(node) || node.closest(messages)) return false;
      const parts = [...node.childNodes].filter(child => child.nodeType === 1 || child.nodeType === 3);
      // The observed warning has exactly text / official support anchor / text.
      // Anchor bytes never contribute authority: its fixed URL contributes only
      // the constant word "messages" to this abort-only quota classification.
      return parts.length === 3 && parts[0].nodeType === 3 && parts[1] === support[0] && parts[2].nodeType === 3
        && /^You are out of free messages until (?:[1-9]|1[0-2]):[0-5][0-9] (?:AM|PM)$/.test(
          modelQuotaLabel(parts.map(child => child === support[0] ? 'messages' : child.textContent || '').join('')));
    });
    if (text && upgrades.length) return upgrades.length === 1 && modelVisible(container) ? container : null;
  }
  return null;
}
function modelUsageLimitSurfaces() {
  const diagnostic = { bannerUpgradeLinkCount: null };
  const popup = modelUsageLimitPopup(), banner = modelUsageLimitBanner(diagnostic);
  const surfaces = [popup, banner].filter(Boolean);
  try {
    modelLastUsageLimitObservation = { quotaPopupCount: popup ? 1 : 0, quotaBannerCount: banner ? 1 : 0,
      quotaSurfaceCount: surfaces.length, bannerUpgradeLinkCount: diagnostic.bannerUpgradeLinkCount === null
        ? null : Math.min(diagnostic.bannerUpgradeLinkCount, 1_000) };
  } catch { modelLastUsageLimitObservation = null; }
  return surfaces;
}
// This signed-in account card was observed on an empty new chat. It can only
// abort preflight. It never supplies the physical Incognito proof used by Stop.
let modelLastFreshResetCardOutcome = null;
let modelLastFreshResetCardControlReason = null, modelLastFreshResetCardControlsReady = null;
const modelFreshQuotaAuthored = '[data-testid="user-message"], [data-testid="assistant-message"], [data-perf-reply-text], [data-message-author-role], [data-markdown-text-style], [data-turn], [data-user-message-bubble], model-response, user-query';
const modelFreshQuotaExcluded = modelFreshQuotaAuthored + ', [contenteditable], [role="textbox"], textarea, input, pre, code, [role="tooltip"], nav, aside, [role="navigation"], [role="menu"], [role="listbox"]';
const modelFreshQuotaEditorSelector = '[data-testid="chat-input"][contenteditable="true"][role="textbox"]';
function modelFreshQuotaEditorEmpty(editor) {
  return editor.childNodes.length === 0 || editor.childNodes.length === 1 && editor.childNodes[0].tagName === 'P'
    && (editor.childNodes[0].childNodes.length === 0 || editor.childNodes[0].childNodes.length === 1 && editor.childNodes[0].childNodes[0].tagName === 'BR');
}
function modelUnsubmittedQuotaDraftMatches(editor) {
  const inserted = globalThis.__computaModelFirstPrompt;
  if (inserted === undefined) return modelFreshQuotaEditorEmpty(editor);
  const draft = (editor.innerText ?? '').replace(/\r\n?/g, '\n').trim();
  return ['sendReady', 'submit'].includes(input.action) && typeof input.prompt === 'string' && !!input.prompt.trim()
    && inserted === input.prompt && draft === input.prompt.replace(/\r\n?/g, '\n').trim()
    && typeof input.expectedFirstUserMarker === 'string'
    && input.prompt.endsWith(`\n\nComputa session marker: ${input.expectedFirstUserMarker}`);
}
// Abort only on the observed five-hour card, including after exact insertion.
// This surface never supplies Stop's physical Incognito proof.
function modelFiveHourUsageLimited() {
  try {
    if (input.action === 'stop' || input.expectedFirstUserFingerprint != null
      || globalThis.__computaModelFirstSubmitted !== undefined || globalThis.__computaModelFirstProof !== undefined
      || input.expectedUserCounts?.length !== 1 || input.expectedUserCounts[0] !== 0
      || !/^https:\/\/claude\.ai\/new\/?(?:\?incognito)?$/.test(document.URL)
      || document.querySelectorAll(modelFreshQuotaAuthored).length) return false;
    const excluded = modelFreshQuotaExcluded + ', [hidden], [inert], [aria-hidden="true"]';
    const eligible = node => modelVisible(node) && !node.closest(excluded);
    const one = nodes => nodes.length === 1 ? nodes[0] : null;
    const editor = one(document.querySelectorAll(modelFreshQuotaEditorSelector));
    const send = one(document.querySelectorAll(modelClaudeSendSelector));
    if (!modelVisible(editor) || editor.parentElement?.closest(excluded) || !eligible(send) || send.disabled !== true) return false;
    if (!modelUnsubmittedQuotaDraftMatches(editor)) return false;
    const words = (root, omit = []) => {
      const parts = [], stack = [root]; let visited = 0, length = 0;
      while (stack.length) {
        const node = stack.pop();
        if (++visited > 96) return null;
        if (omit.includes(node)) continue;
        if (node.nodeType === 3) {
          length += node.length;
          if (length > 512 || !eligible(node.parentElement)) return null;
          parts.push(node.textContent);
        } else if (node.nodeType === 1) {
          if (!eligible(node) || visited + stack.length + node.childNodes.length > 96) return null;
          for (let i = node.childNodes.length - 1; i >= 0; i--) stack.push(node.childNodes[i]);
        }
      }
      return modelQuotaLabel(parts.join(' ')).replace(/ ([.,])/g, '$1');
    };
    const label = node => node.getAttribute('aria-label') ?? words(node);
    const popup = node => ['true', 'menu', 'dialog', 'listbox'].includes(node.getAttribute('aria-haspopup'))
      && [null, 'false'].includes(node.getAttribute('aria-expanded')) && [null, 'closed'].includes(node.getAttribute('data-state'));
    const all = document.querySelectorAll('button, a, [role="button"]');
    if (all.length > 256) return false;
    const controls = [...all].filter(node => eligible(node) && modelEnabled(node));
    const named = name => controls.filter(node => label(node) === name);
    const usage = one(controls.filter(node => node.tagName === 'BUTTON' && popup(node)
      && /^View usage limits · 100% used · (?:1 limit reset|(?:[2-9]|[1-9][0-9]) limit resets) available$/.test(label(node) || '')));
    const notify = one(named('Turn on notifications').filter(node => node.tagName === 'BUTTON'));
    const about = one(named('About resets').filter(popup));
    const offer = one(named('Get more usage').filter(node => node.tagName === 'BUTTON'));
    const dismiss = one(named('Dismiss').filter(node => node.tagName === 'BUTTON'));
    const reset = one(named('Use reset').filter(node => node.tagName === 'A'));
    if (!usage || !notify || !about || !offer || !dismiss || !reset
      || new URL(reset.getAttribute('href'), document.URL).href !== 'https://claude.ai/settings/usage?highlight=resets') return false;
    const members = [notify, about, offer, reset, dismiss];
    for (let card = reset.parentElement, depth = 0; card && depth < 8; card = card.parentElement, depth++) {
      if (['BODY', 'HTML'].includes(card.tagName) || [usage, send, editor].some(node => card.contains(node))) break;
      if (!eligible(card) || !members.every(node => card.contains(node))) continue;
      if (card.querySelectorAll('button, a, [role="button"], [role="link"], [role="switch"], input, textarea, select, [contenteditable]').length !== 5) continue;
      const copy = words(card, members);
      if (copy && /^You[’']ve hit your 5-hour limit\. It resets at (?:[1-9]|1[0-2]):[0-5][0-9] (?:AM|PM)\. and Claude will notify you, or reset now and keep going\.$/.test(copy)) return true;
    }
  } catch { /* Unknown or changed UI cannot establish a quota. */ }
  return false;
}
function modelFreshAccountUsageLimited(afterClosedDiscovery = false) {
  try {
    const observeResetCard = afterClosedDiscovery || input.action === 'inspect';
    const diagnose = observeResetCard && globalThis.__computaModelFirstPrepared === undefined;
    if (observeResetCard) {
      modelLastFreshResetCardOutcome = null;
      modelLastFreshResetCardControlReason = null;
      modelLastFreshResetCardControlsReady = null;
    }
    if (input.action === 'stop'
      || input.expectedFirstUserFingerprint != null || globalThis.__computaModelFirstSubmitted !== undefined
      || globalThis.__computaModelFirstProof !== undefined
      || input.expectedUserCounts?.length !== 1 || input.expectedUserCounts[0] !== 0) return false;
    const url = document.URL, incognito = url.endsWith('?incognito');
    const insertedDraft = globalThis.__computaModelFirstPrompt !== undefined;
    if (insertedDraft && (afterClosedDiscovery || !incognito || !['sendReady', 'submit'].includes(input.action)
      || !modelTemporaryVerified())) return false;
    const note = outcome => { if (diagnose) modelLastFreshResetCardOutcome = outcome; };
    const reject = outcome => { note(incognito ? outcome : 'route_ineligible'); return false; };
    if (!/^https:\/\/claude\.ai\/new\/?(?:\?incognito)?$/.test(url)) { note('route_ineligible'); return false; }
    const excluded = modelFreshQuotaExcluded;
    const one = nodes => nodes.length === 1 ? nodes[0] : null;
    const buttons = document.querySelectorAll('button');
    if (buttons.length > 256) return reject('button_scan_limit');
    if (document.querySelectorAll(modelFreshQuotaAuthored).length) return reject('authored_content');
    const chrome = [...buttons].filter(node => modelVisible(node) && !node.closest(excluded));
    const popup = node => ['true', 'menu', 'dialog', 'listbox'].includes(node.getAttribute('aria-haspopup'))
      && node.getAttribute('aria-expanded') !== 'true' && modelEnabled(node);
    // Admission uses only short, visible text nodes. The rejected-offer
    // diagnostic may compare bounded hidden button text to its fixed label.
    const words = (root, skipButtons, requireVisible = true, omit = null) => {
      const parts = [], stack = [root]; let visited = 0, length = 0;
      while (stack.length) {
        const node = stack.pop();
        if (++visited > 96) return null;
        if (node.nodeType === 3) {
          length += node.length;
          if (length > 512 || requireVisible && !modelVisible(node.parentElement)) return null;
          parts.push(node.textContent);
        } else if (node.nodeType === 1) {
          if (node.closest(excluded)) return null;
          if (skipButtons && node.tagName === 'BUTTON' || omit?.includes(node)) continue;
          const children = node.childNodes;
          if (visited + stack.length + children.length > 96) return null;
          for (let i = children.length - 1; i >= 0; i--) stack.push(children[i]);
        }
      }
      return modelQuotaLabel(parts.join(' ')).replace(/ ([.,])/g, '$1');
    };
    const label = node => node.getAttribute('aria-label') ?? words(node, false);
    const usage = one(chrome.filter(node => popup(node) && label(node) === 'View usage limits · 100% used'));
    const picker = one(chrome.filter(node => popup(node) && /^Model: /.test(websiteModelSafeTriggerLabel(node.getAttribute('aria-label')) || '')));
    const send = one(chrome.filter(node => node.getAttribute('data-testid') === 'chat-input-send' && node.getAttribute('aria-label') === 'Send message'));
    const editor = one(document.querySelectorAll(modelFreshQuotaEditorSelector));
    if (!picker) return reject('picker_guard');
    if (!send || modelEnabled(send) || insertedDraft && send.disabled !== true) return reject('send_guard');
    if (!modelVisible(editor) || editor.parentElement?.closest(excluded)) return reject('editor_guard');
    if (!modelUnsubmittedQuotaDraftMatches(editor)) return reject('editor_nonempty');
    const enabled = chrome.filter(modelEnabled).map(node => ({ node, name: label(node) }));
    const named = name => enabled.filter(item => item.name === name).map(item => item.node);
    const offerName = 'Get more usage', offers = named(offerName), offer = one(offers);
    const resetCardControls = 'button, a, [role="button"], [role="link"], [role="switch"], textarea, input, select, [contenteditable]';
    const exactLink = (node, name, path) => {
      const href = node.getAttribute('href');
      if (node.tagName !== 'A' || !modelEnabled(node) || label(node) !== name) return false;
      try { return new URL(href, node.baseURI ?? document.URL).href === 'https://claude.ai' + path; }
      catch { return false; }
    };
    const sharedLimitLink = node => exactLink(node, 'limits shared with Claude Code', '/settings/claude-code');
    const useResetLink = node => exactLink(node, 'Use reset', '/settings/usage?highlight=resets');
    if (!offer) {
      // Profile only a rejected offer in a card independently anchored by the
      // existing popup and both links. These labels cannot satisfy admission.
      if (diagnose && incognito) {
        const about = one(named('About resets'));
        let card = about && popup(about) ? about.parentElement : null;
        for (let depth = 0; card && depth < 8; depth++, card = card.parentElement) {
          if (['BODY', 'HTML'].includes(card.tagName) || [picker, send, editor].some(node => card.contains(node))) break;
          if (!modelVisible(card) || card.closest(excluded)) continue;
          const controls = card.querySelectorAll(resetCardControls);
          if (controls.length < 3 || controls.length > 8) continue;
          const shared = one([...controls].filter(sharedLimitLink)), reset = one([...controls].filter(useResetLink));
          if (!shared || !reset) continue;
          if (offers.length > 1) return reject('offer_ambiguous');
          const candidates = [...controls].filter(node => {
            if ([about, shared, reset].includes(node) || node.closest(excluded)) return false;
            if (node.tagName !== 'BUTTON' && node.tagName !== 'A' && !['button', 'link'].includes(node.getAttribute('role'))) return false;
            if (node.getAttribute('aria-label') === offerName || node.getAttribute('title') === offerName
              || words(node, false, modelVisible(node)) === offerName) return true;
            const labelID = node.getAttribute('aria-labelledby') || '';
            if (!/^[\w:.\-]{1,96}$/.test(labelID)) return false;
            const labelledBy = one(card.querySelectorAll(`[id="${labelID}"]`));
            return !!labelledBy && words(labelledBy, false) === offerName;
          });
          if (!candidates.length) return reject('offer_absent');
          const candidate = one(candidates);
          if (!candidate) break;
          if (!modelVisible(candidate)) return reject('offer_hidden');
          if (!modelEnabled(candidate)) return reject('offer_disabled');
          return reject(candidate.tagName === 'BUTTON' ? 'offer_alternate_label_source' : 'offer_alternate_role');
        }
      }
      return reject('offer_missing_or_ambiguous');
    }

    // The signed-in Incognito reset card can abort before Send, including
    // after exact insertion. Its presence does not attest to mode or cleanup.
    if (incognito) {
      const closedAccessory = node => {
        const role = node.getAttribute('role');
        return !['A', 'INPUT', 'TEXTAREA', 'SELECT'].includes(node.tagName) && node.getAttribute('href') === null
          && (role === 'button' || node.tagName === 'BUTTON' && role === null) && !node.closest(excluded) && popup(node)
          && [null, 'false'].includes(node.getAttribute('aria-expanded')) && [null, 'closed'].includes(node.getAttribute('data-state'));
      };
      function* cardScopes() {
        let card = offer.parentElement;
        for (let depth = 0; card && depth < 8; depth++, card = card.parentElement) {
          if (['BODY', 'HTML'].includes(card.tagName) || [picker, send, editor].some(node => card.contains(node))) break;
          if (!modelVisible(card) || card.closest(excluded)) continue;
          const controls = [...card.querySelectorAll(resetCardControls)];
          const links = controls.filter(node => node.tagName === 'A');
          const accessory = controls.find(node => node !== offer && node.tagName !== 'A');
          const issue = controls.length < 3 || controls.length > 4 ? 'control_count'
            : card.querySelector('[aria-checked="true"], [aria-pressed="true"]') ? 'active_control'
            : links.length !== 2 ? 'control_count'
            : accessory && !closedAccessory(accessory) ? 'accessory' : null;
          yield { card, controls, links, accessory, issue };
        }
      }
      const hasExactLinks = links => !!one(links.filter(sharedLimitLink)) && !!one(links.filter(useResetLink));
      let outcome = 'card_scope', controlReason = null;
      for (const { card, controls, links, accessory, issue } of cardScopes()) {
        if (outcome === 'card_scope') outcome = 'card_controls';
        if (issue) {
          if (diagnose && afterClosedDiscovery && controlReason === null && controls.length <= 8 && hasExactLinks(links)) controlReason = issue;
          continue;
        }
        if (outcome === 'card_controls') outcome = 'card_links';
        if (!hasExactLinks(links)) continue;
        const copy = words(card, false, true, [offer, accessory]);
        if (copy && /^Usage limit reached · Resets (?:tomorrow at )?(?:[1-9]|1[0-2]):[0-5][0-9] (?:AM|PM) · limits shared with Claude Code You have (?:1 reset|(?:[2-9]|[1-9][0-9]) resets) available\. Use reset$/.test(copy)) {
          if (afterClosedDiscovery) note('matched_after_menu');
          return true;
        }
        // Keep the furthest reached predicate across the bounded candidates.
        if (copy !== null) outcome = 'copy_mismatch';
        else if (outcome !== 'copy_mismatch') outcome = 'copy_unavailable';
      }
      note(outcome);
      if (diagnose && afterClosedDiscovery && outcome === 'card_controls') {
        modelLastFreshResetCardControlReason = controlReason ?? 'no_canonical_scope';
        modelLastFreshResetCardControlsReady = () => {
          // Wake on the control and link shape. The full predicate runs once after
          // the wait, including on expiry or a whole-card remount.
          if (!modelEnabled(offer)) return false;
          for (const { issue, links } of cardScopes()) if (!issue && hasExactLinks(links)) return true;
          return false;
        };
      }
    } else note('route_ineligible');

    if (afterClosedDiscovery || insertedDraft || !usage) return false;
    const dismiss = named('Dismiss'), notify = named('Get notified');
    if (dismiss.length > 1 || notify.length > 1 || !(dismiss.length || notify.length)) return false;
    const controls = [offer, ...dismiss, ...notify];
    let card = controls[0].parentElement;
    for (let depth = 0; card && depth < 8; depth++, card = card.parentElement) {
      if (['BODY', 'HTML'].includes(card.tagName) || [usage, picker, send, editor].some(node => card.contains(node))) return false;
      if (!controls.every(node => card.contains(node))) continue;
      const count = card.querySelectorAll('button, a, [role="button"], textarea, input, [contenteditable], [role="switch"]').length;
      if (!modelVisible(card) || card.closest(excluded) || count < controls.length || count > 3
        || card.querySelectorAll('[aria-checked="true"], [aria-pressed="true"], input, [role="switch"]').length) return false;
      const copy = words(card, true);
      // The provider offers credits as an alternative. Notification and pricing
      // copy can change; a banner saying that credits are already active is different.
      if (copy && /^You[’']ve reached your usage limit\. Your limit resets at (?:[1-9]|1[0-2]):[0-5][0-9] (?:AM|PM)\./.test(copy)
        && /(?:^|\. )Wait for the reset, or keep working now with usage credits[.,]/.test(copy)
        && !/\b(?:active|enabled|using)\b/i.test(copy)) return true;
    }
  } catch { /* An unknown account surface cannot establish a limit. */ }
  return false;
}
function modelUsageLimited() { return modelUsageLimitSurfaces().length > 0 || modelFreshAccountUsageLimited() || modelFiveHourUsageLimited(); }
function modelQuotaDiagnostic(includeFreshResetCard = false, temporaryProof = modelLastTemporaryProof) {
  const boundary = '[data-testid="assistant-message"], [data-testid="user-message"]';
  const tags = ['a', 'button', 'div', 'span', 'h1', 'h2', 'h3', 'h4', 'h5', 'h6', 'p', 'section', 'main', 'body', 'html', 'dialog'];
  const bounded = count => Math.min(count, 1_000);
  const physical = node => !!node && node.isConnected && node.getClientRects().length > 0 && getComputedStyle(node).visibility !== 'hidden';
  const shape = node => {
    const style = getComputedStyle(node), tag = node.tagName.toLowerCase();
    return { tag: tags.includes(tag) ? tag : 'other', rectCount: bounded(node.getClientRects().length),
      strictVisible: modelVisible(node), physicalVisible: physical(node), inertAncestor: !!node.closest('[inert]'),
      ariaHiddenAncestor: !!node.closest('[aria-hidden="true"]'),
      display: ['none', 'contents'].includes(style.display) ? style.display : 'other',
      visibility: ['visible', 'hidden', 'collapse'].includes(style.visibility) ? style.visibility : 'other' };
  };
  const spaced = /^Your free messages return at (?:[1-9]|1[0-2]):[0-5][0-9] (?:AM|PM)$/;
  const joined = /^Your free messages return at (?:[1-9]|1[0-2]):[0-5][0-9](?:AM|PM)$/;
  const headings = [...document.querySelectorAll('h1, h2, h3, [role="heading"]')].filter(node => !node.closest(boundary)
    && modelQuotaLabel(node.textContent).startsWith('Your free messages return at')).slice(0, 4);
  const popupAncestors = [], candidates = new Set();
  for (let node = headings[0]?.parentElement, depth = 0; node && depth < 8; node = node.parentElement, depth++) {
    const controls = [...node.querySelectorAll('button, [role="button"], a')].filter(control => !control.closest(boundary));
    const exact = label => controls.filter(control => modelQuotaLabel(control.getAttribute('aria-label') || control.innerText || control.textContent) === label).length;
    popupAncestors.push({ ...shape(node), depth, containsMessages: !!node.closest(boundary) || !!node.querySelector(boundary),
      buttonCount: bounded(controls.filter(control => control.tagName.toLowerCase() === 'button').length),
      roleButtonCount: bounded(controls.filter(control => control.getAttribute('role') === 'button').length),
      anchorCount: bounded(controls.filter(control => control.tagName.toLowerCase() === 'a').length),
      upgradeExactCount: bounded(exact('Upgrade to Pro for $20/month')), dismissExactCount: bounded(exact('Not now')) });
    if (['body', 'html'].includes(node.tagName.toLowerCase())) break;
    controls.slice(0, 8).forEach(control => candidates.add(control));
  }
  const controlShape = node => {
    const aria = modelQuotaLabel(node.getAttribute('aria-label')), text = modelQuotaLabel(node.innerText || node.textContent);
    const edges = modelQuotaLabel(text.replace(/^[\s\uE000-\uF8FF]+|[\s\uE000-\uF8FF]+$/g, ''));
    return { ...shape(node), roleButton: node.getAttribute('role') === 'button', ariaLabelPresent: node.getAttribute('aria-label') !== null,
      ariaUpgradeExact: aria === 'Upgrade to Pro for $20/month', ariaDismissExact: aria === 'Not now',
      textUpgradeExact: text === 'Upgrade to Pro for $20/month', textDismissExact: text === 'Not now',
      upgradeEdgePrivateUse: text !== edges && edges === 'Upgrade to Pro for $20/month',
      dismissEdgePrivateUse: text !== edges && edges === 'Not now',
      privateUseCount: bounded((text.match(/[\uE000-\uF8FF]/g) || []).length),
      hasUnknownLabelText: !['Upgrade to Pro for $20/month', 'Not now'].includes(edges) };
  };
  const support = [...document.querySelectorAll('a[href]')].filter(node => {
    if (node.closest(boundary)) return false;
    try { return new URL(node.getAttribute('href'), document.URL).href === 'https://support.claude.com/en/articles/11647753-understanding-usage-and-length-limits'; }
    catch { return false; }
  }).slice(0, 4);
  const bannerParents = [];
  for (let node = support[0]?.parentElement, depth = 0; node && depth < 4; node = node.parentElement, depth++) {
    const parts = [...node.childNodes].filter(child => child.nodeType === 1 || child.nodeType === 3);
    const sentence = modelQuotaLabel(parts.map(child => child === support[0] ? 'messages' : child.nodeType === 3 ? child.textContent || '' : '').join(''));
    bannerParents.push({ ...shape(node), supportDirect: parts.includes(support[0]),
      spacedClock: /^You are out of free messages until (?:[1-9]|1[0-2]):[0-5][0-9] (?:AM|PM)$/.test(sentence),
      joinedClock: /^You are out of free messages until (?:[1-9]|1[0-2]):[0-5][0-9](?:AM|PM)$/.test(sentence),
      children: parts.slice(0, 8).map(child => child.nodeType === 3 ? 'text' : child === support[0] ? 'support' : child.nodeType === 1 ? 'element' : 'other') });
    if (['body', 'html'].includes(node.tagName.toLowerCase())) break;
  }
  const header = [...document.querySelectorAll('.animate-incognito-header-in span')].filter(node => !node.closest(boundary));
  const exit = [...document.querySelectorAll('button[aria-label="Exit incognito"]')].filter(node => !node.closest(boundary));
  const result = { kind: 'quota_structure', provider: 'claude', temporaryProof,
    headings: headings.map(node => ({ ...shape(node), spacedClock: spaced.test(modelQuotaLabel(node.textContent)), joinedClock: joined.test(modelQuotaLabel(node.textContent)) })),
    controls: [...candidates].slice(0, 8).map(controlShape), popupAncestors,
    support: support.map(node => ({ ...shape(node), labelExact: modelQuotaLabel(node.textContent) === 'messages',
      labelKnownSuffix: modelQuotaLabel(node.textContent) === 'messages (opens in new tab)' })), bannerParents,
    mode: { headerTotal: bounded(header.length), headerVisible: bounded(header.filter(modelVisible).length), headerPhysical: bounded(header.filter(physical).length),
      exitTotal: bounded(exit.length), exitVisible: bounded(exit.filter(modelVisible).length), exitPhysical: bounded(exit.filter(physical).length) } };
  if (includeFreshResetCard && modelLastFreshResetCardOutcome !== null) {
    result.resetCardOutcome = modelLastFreshResetCardOutcome;
    if (modelLastFreshResetCardControlReason !== null) result.resetCardControlReason = modelLastFreshResetCardControlReason;
  }
  while (JSON.stringify(result).length > 8_192 && result.popupAncestors.length) result.popupAncestors.pop();
  return JSON.stringify(result);
}
function modelTemporaryFailure(error) { return { error, quotaDiagnostic: modelQuotaDiagnostic() }; }
function modelUserRoots() {
  const nodes = [...document.querySelectorAll('[data-testid="user-message"]')];
  return nodes.filter(node => !nodes.some(other => other !== node && other.contains(node)));
}
function modelUserBody(root) { return root; }
function modelVisibleDialog(blockingOnly = false) {
  // Accessibility hiding does not prove that a dialog stopped occluding input.
  return [...document.querySelectorAll('[role="dialog"], dialog[open]')].some(node => node.isConnected
    && node.getClientRects().length > 0 && getComputedStyle(node).visibility !== 'hidden'
    && !node.closest('[data-testid="assistant-message"], [data-testid="user-message"]')
    && (!blockingOnly || node.getAttribute('aria-modal') === 'true'
      || node.tagName.toLowerCase() === 'dialog' && node.getAttribute('open') !== null));
}
function modelTemporaryVerified() {
  // The observed quota popup or banner can leave the background inert. Only
  // cleanup may read its physical mode indicators; interactive reads stay strict.
  const surfaces = input.action === 'stop' ? modelUsageLimitSurfaces() : [];
  const proof = { ...modelLastUsageLimitObservation,
    quotaObservationSource: modelLastUsageLimitObservation === null ? 'not_evaluated'
      : input.action === 'stop' ? 'stop_check' : 'preceding_check',
    physicalMode: false, separatePhysicalDialog: null,
    eligibleExitCount: null, eligibleHeaderCount: null, incognitoQuery: null };
  const record = (verified, reason) => {
    try {
      modelLastTemporaryProof = { kind: 'claude_temporary_proof_v1',
        action: allowedActions.includes(input.action) ? input.action : 'other',
        quotaPopupCount: null, quotaBannerCount: null, quotaSurfaceCount: null, bannerUpgradeLinkCount: null,
        ...proof, eligibleExitCount: proof.eligibleExitCount === null ? null : Math.min(proof.eligibleExitCount, 1_000),
        eligibleHeaderCount: proof.eligibleHeaderCount === null ? null : Math.min(proof.eligibleHeaderCount, 1_000),
        verified, reason };
    } catch { modelLastTemporaryProof = null; }
    return verified;
  };
  if (surfaces.length > 1) return record(false, 'multiple_quota_surfaces');
  const quota = surfaces[0];
  proof.physicalMode = !!quota;
  const physical = node => !!node && node.isConnected && node.getClientRects().length > 0
    && getComputedStyle(node).visibility !== 'hidden';
  const outside = '[data-testid="assistant-message"], [data-testid="user-message"], dialog, [role="dialog"], [aria-modal="true"]';
  // A known banner cannot explain a separate unrelated dialog. Do not use its
  // presence to read through that other surface, even if the mode is still drawn.
  if (quota) {
    proof.separatePhysicalDialog = [...document.querySelectorAll('dialog[open], [role="dialog"], [aria-modal="true"]')].some(node => physical(node)
      && !node.closest('[data-testid="assistant-message"], [data-testid="user-message"]')
      && !node.contains(quota) && !quota.contains(node));
    if (proof.separatePhysicalDialog) return record(false, 'separate_dialog');
  }
  const visible = quota ? physical : modelVisible;
  const eligible = node => visible(node) && !node.closest(outside) && (!quota || !quota.contains(node));
  const exits = [...document.querySelectorAll('button[aria-label="Exit incognito"]')].filter(eligible);
  const headers = [...document.querySelectorAll('.animate-incognito-header-in span')].filter(node => eligible(node)
    && (node.textContent || '').trim() === 'Incognito chat');
  proof.eligibleExitCount = exits.length; proof.eligibleHeaderCount = headers.length;
  const url = new URL(document.URL);
  proof.incognitoQuery = url.searchParams.has('incognito') && url.searchParams.get('incognito') === '';
  if (!proof.incognitoQuery) return record(false, 'incognito_query');
  if (!(quota ? exits.length === 1 : exits.length > 0)) return record(false, 'exit_count');
  if (!(quota ? headers.length === 1 : headers.length > 0)) return record(false, 'header_count');
  return record(true, 'verified');
}
function modelURLAllowed() {
  try {
    const url = new URL(document.URL);
    return url.origin === 'https://claude.ai' && !url.username && !url.password
      && /^\/(?:new|chat\/[A-Za-z0-9-]+)\/?$/.test(url.pathname);
  } catch { return false; }
}
const allowedActions = ['inspect', 'enableTemporary', 'prepare', 'insert', 'sendReady', 'submit', 'stop', 'discoverModels', 'selectModel', 'modelDiagnostic', 'verifyModel'];
if (input.provider !== 'claude' || window !== window.top || location.origin !== 'https://claude.ai'
  || !modelURLAllowed() || document.URL !== input.expectedURL)
  return { error: 'document_changed', detail: 'document_url' };
if (!allowedActions.includes(input.action)) return { error: 'unknown_action' };
if (typeof input.ownerToken !== 'string' || !/^[a-f0-9-]{36}$/i.test(input.ownerToken))
  return { error: 'document_changed', detail: 'owner_token' };
if (globalThis.__computaModelOwner !== input.ownerToken) {
  if (input.bindOwner === true && globalThis.__computaModelOwner === undefined)
    globalThis.__computaModelOwner = input.ownerToken;
  else return { error: 'document_changed', detail: 'owner_token' };
}
if (globalThis.__computaModelSignal?.ownerToken !== input.ownerToken) {
  const signal = { ownerToken: input.ownerToken, observer: null };
  signal.observer = new MutationObserver(records => {
    if (!records.some(record => !websiteModelIgnoreOwnPickerMutation(record))) return;
    if (window !== window.top || location.origin !== 'https://claude.ai'
      || globalThis.__computaModelOwner !== signal.ownerToken) return;
    // Notification only. Native batches bursts without an inactive-page timer.
    // No page text, tool requests, or native mutation authority cross this bridge.
    try { window.webkit?.messageHandlers?.computaChatGPTSignal?.postMessage({ ownerToken: signal.ownerToken, kind: 'dom_changed' }); }
    catch { }
  });
  signal.observer.observe(document.documentElement || document, { subtree: true, childList: true,
    characterData: true, attributes: true, attributeOldValue: true, attributeFilter: ['disabled', 'aria-disabled', 'aria-hidden', 'aria-busy',
      'aria-label', 'aria-checked', 'aria-selected', 'aria-controls', 'aria-labelledby', 'aria-expanded', 'class', 'style', 'hidden', 'inert', 'contenteditable', 'data-testid', 'data-is-streaming', 'id'] });
  globalThis.__computaModelSignal = signal;
}
const cleanURL = location.origin + location.pathname.replace(/\/$/, '');
if (input.expectedConversation && cleanURL !== input.expectedConversation)
  return { error: 'conversation_changed', detail: 'conversation_route' };
const ownedMessages = modelUserRoots();
const ownedUserCount = ownedMessages.length;
if (!Array.isArray(input.expectedUserCounts) || !input.expectedUserCounts.includes(ownedUserCount)) {
  const failure = { error: 'conversation_changed', detail: 'user_count' };
  try {
    // Record the count used by this exact guard, without rereading the DOM or
    // accessing first-message bindings that have not been initialized yet.
    const expected = input.expectedUserCounts;
    failure.debugStructure = JSON.stringify({ kind: 'claude_user_count_v1', provider: 'claude',
      userCount: Math.min(ownedUserCount, 1_000), userCountSaturated: ownedUserCount > 1_000,
      expectedCounts: Array.isArray(expected) && expected.length <= 3
        && expected.every(count => Number.isInteger(count) && count >= 0 && count <= 1_000) ? [...expected] : null });
  } catch { /* Diagnostics cannot change the original ownership rejection. */ }
  // Once native has already bound this first body, describe only the prior
  // physical root and a known structural warning hook. Missing markup leaves
  // the cause unknown. Do not rerun any text-based page classifier here.
  try {
    const proof = globalThis.__computaModelFirstProof;
    if (failure.debugStructure && input.action === 'inspect' && ownedUserCount === 0
      && input.expectedUserCounts.length === 1 && input.expectedUserCounts[0] === 1
      && globalThis.__computaModelFirstSubmitted === true && proof?.marker === input.expectedFirstUserMarker
      && /^[a-f0-9]{64}$/.test(proof?.fingerprint || '') && input.expectedFirstUserFingerprint === proof.fingerprint) {
      const prior = proof.diagnosticRoot?.deref();
      let priorRoot = 'unavailable', warningHook = 'unverified';
      if (prior) {
        priorRoot = prior.isConnected === false ? 'detached' : !document.documentElement.contains(prior) ? 'outside_tree'
          : prior.getAttribute('data-testid') !== 'user-message' ? 'marker_lost' : 'indeterminate';
        const warnings = document.querySelectorAll('[data-testid="asl3-stop-warning"]');
        if (!warnings.length) warningHook = 'none';
        else if (warnings.length > 1) warningHook = 'ambiguous';
        else {
          const w = warnings[0];
          if (!prior.contains(w) && !w.contains(prior) && modelVisible(w) && !w.closest(
            '[data-testid="assistant-message"], [data-testid="user-message"], [data-perf-reply-text], [data-message-author-role], [data-markdown-text-style], [data-turn], [data-user-message-bubble], model-response, user-query, [contenteditable], [role="textbox"], textarea, input, pre, code, [role="tooltip"], [hidden], [inert], [aria-hidden="true"]'))
            warningHook = 'single_visible';
        }
      }
      failure.debugStructure = JSON.stringify({ kind: 'claude_missing_user_v1', provider: 'claude', userCount: 0,
        userCountSaturated: false, expectedCounts: [1], priorRoot, warningHook });
    }
  } catch { /* Preserve the original count observation and rejection. */ }
  return failure;
}
let usageLimited = modelUsageLimited();
function modelUsageLimitFailure() {
  // This is only an empty initial-page abort receipt, never readiness or Send
  // authority. Count physical roots, including hidden responses, before binding
  // the current document for native cleanup of this exact owned empty tab.
  const pristine = ['FirstSubmitted', 'FirstProof', 'LastSubmissionCount', 'FirstPrompt',
    'FirstMarker', 'FirstPrepared', 'TemporaryRequested'].every(name => globalThis[`__computaModel${name}`] === undefined);
  if (input.action === 'inspect' && ownedUserCount === 0 && input.expectedUserCounts.length === 1
    && input.expectedUserCounts[0] === 0 && pristine && input.expectedFirstUserFingerprint == null
    && location.pathname.replace(/\/$/, '') === '/new'
    && window === window.top && location.origin === 'https://claude.ai' && document.URL === input.expectedURL
    && globalThis.__computaModelOwner === input.ownerToken && modelUsageLimited()
    && modelUserRoots().length === 0 && document.querySelectorAll('[data-testid="assistant-message"]').length === 0)
    return { error: 'website_usage_limit', freshQuotaAbort: true, url: document.URL, userCount: 0, responseCount: 0 };
  return { error: 'website_usage_limit' };
}
const normalizedBody = node => (node?.innerText || node?.textContent || '').replace(/\r\n?/g, '\n').normalize('NFC').trim();
let firstSnapshot = null, firstUserFingerprint = null, firstUserIdentity = null;
function modelFirstUserFailure(reason, allowSubmittedUser = false, detail = 'first_user_message') {
  const roots = modelUserRoots(), first = roots[0], body = first && modelUserBody(first), pinned = globalThis.__computaModelFirstProof;
  const marker = input.expectedFirstUserMarker, text = normalizedBody(body), markerLine = typeof marker === 'string'
    && /^[a-f0-9-]{36}$/i.test(marker) ? `Computa session marker: ${marker}` : null;
  const lines = text.split('\n');
  const shape = node => ({ tag: node && /^[A-Za-z][A-Za-z0-9-]{0,31}$/.test(node.tagName) ? node.tagName.toLowerCase() : 'none', classes: [] });
  const diagnostic = { kind: 'first_user_structure', provider: 'claude', reason,
    userCount: Math.min(roots.length, 1_000), capturedCount: Math.min(ownedUserCount, 1_000),
    expectedCounts: input.expectedUserCounts.filter(count => Number.isInteger(count) && count >= 0 && count <= 1_000).slice(0, 3),
    root: shape(first), body: shape(body), textLength: Math.min(text.length, 220_001), lineCount: Math.min(lines.length, 220_001),
    controlDescendants: Math.min(body?.querySelectorAll('button, [role="button"]').length || 0, 1_000),
    markerFinalLine: markerLine !== null && lines.at(-1) === markerLine,
    markerOccurrences: Math.min(markerLine === null ? 0 : lines.filter(line => line === markerLine).length, 1_000),
    submitted: globalThis.__computaModelFirstSubmitted === true, markerMatches: globalThis.__computaModelFirstMarker === marker,
    urlSame: document.URL === input.expectedURL, ownerSame: globalThis.__computaModelOwner === input.ownerToken,
    originSame: location.origin === 'https://claude.ai', temporary: modelTemporaryVerified() };
  if (firstUserFingerprint !== null) {
    diagnostic.pinnedFingerprintMatch = pinned?.fingerprint === firstUserFingerprint;
    diagnostic.nativeFingerprintMatch = input.expectedFirstUserFingerprint === firstUserFingerprint;
  }
  if (firstSnapshot) diagnostic.snapshot = { rootSame: first === firstSnapshot.root, bodySame: body === firstSnapshot.body,
    bodyConnected: firstSnapshot.body.isConnected, textSame: normalizedBody(firstSnapshot.body) === firstSnapshot.text,
    identitySame: first?.closest('[id]')?.getAttribute('id') === firstSnapshot.identity,
    countSame: roots.length === ownedUserCount || allowSubmittedUser && roots.length === ownedUserCount + 1,
    urlSame: document.URL === input.expectedURL, originSame: location.origin === 'https://claude.ai', ownerSame: globalThis.__computaModelOwner === input.ownerToken };
  return { error: 'conversation_changed', detail, debugStructure: JSON.stringify(diagnostic) };
}
const snapshotUnchanged = (allowSubmittedUser = false) => {
  const current = modelUserRoots();
  return window === window.top && location.origin === 'https://claude.ai' && document.URL === input.expectedURL
    && globalThis.__computaModelOwner === input.ownerToken
    && (current.length === ownedUserCount || allowSubmittedUser && current.length === ownedUserCount + 1)
    && current[0] === firstSnapshot.root && firstSnapshot.body.isConnected
    && modelUserBody(current[0]) === firstSnapshot.body && normalizedBody(firstSnapshot.body) === firstSnapshot.text
    && firstSnapshot.root.closest('[id]')?.getAttribute('id') === firstSnapshot.identity;
};
if (ownedUserCount > 0) {
  const marker = input.expectedFirstUserMarker, first = modelUserBody(ownedMessages[0]);
  const rendered = normalizedBody(first), markerLine = `Computa session marker: ${marker}`;
  const lines = rendered.split('\n');
  if (typeof marker !== 'string' || !/^[a-f0-9-]{36}$/i.test(marker)
    || globalThis.__computaModelFirstSubmitted !== true || globalThis.__computaModelFirstMarker !== marker
    || rendered.length > 180_200 || lines.at(-1) !== markerLine
    || lines.filter(line => line === markerLine).length !== 1 || !lines.slice(0, -1).join('\n').trim())
    return modelFirstUserFailure(typeof marker !== 'string' || !/^[a-f0-9-]{36}$/i.test(marker) ? 'marker_invalid'
      : globalThis.__computaModelFirstSubmitted !== true ? 'submission_unclaimed'
      : globalThis.__computaModelFirstMarker !== marker ? 'marker_mismatch'
      : rendered.length > 180_200 ? 'body_limit' : lines.at(-1) !== markerLine ? 'marker_not_final'
      : lines.filter(line => line === markerLine).length !== 1 ? 'marker_duplicate' : 'body_empty');
  firstUserIdentity = ownedMessages[0].closest('[id]')?.getAttribute('id');
  if (typeof firstUserIdentity !== 'string' || !firstUserIdentity.length || firstUserIdentity.length > 256)
    return modelFirstUserFailure('identity_invalid');
  firstSnapshot = { root: ownedMessages[0], body: first, text: rendered, identity: firstUserIdentity };
  websiteModelDiagnosticPhase('first_user_hash');
  const digest = await crypto.subtle.digest('SHA-256', new TextEncoder().encode(rendered));
  const fingerprint = [...new Uint8Array(digest)].map(byte => byte.toString(16).padStart(2, '0')).join('');
  if (!snapshotUnchanged()) return websiteModelAcknowledgedUserAppend(input, ownedUserCount, modelUserRoots().length,
    { snapshotIntact: snapshotUnchanged(true), fingerprint, identity: firstUserIdentity }, modelTemporaryVerified())
    || await websiteModelReplacementObservation(input, ownedUserCount, firstSnapshot,
      { roots: modelUserRoots, body: modelUserBody, text: normalizedBody,
        identity: root => root.closest('[id]')?.getAttribute('id'), temporary: modelTemporaryVerified })
    || modelFirstUserFailure('snapshot_before_action');
  usageLimited = modelUsageLimited();
  if (!usageLimited && !modelTemporaryVerified()) return modelTemporaryFailure('temporary_mode_unverified');
  firstUserFingerprint = fingerprint;
  const pinned = globalThis.__computaModelFirstProof;
  if (pinned) {
    if (pinned.marker !== marker || pinned.fingerprint !== firstUserFingerprint
      || pinned.identity !== firstUserIdentity
      || input.expectedFirstUserFingerprint !== pinned.fingerprint
        && !(input.expectedFirstUserFingerprint == null && input.allowFirstUserBinding === true
          && input.action === 'inspect' && ownedUserCount === 1))
      return modelFirstUserFailure(pinned.fingerprint !== firstUserFingerprint ? 'pinned_fingerprint'
        : pinned.identity !== firstUserIdentity ? 'pinned_identity' : input.expectedFirstUserFingerprint !== pinned.fingerprint
          ? 'native_fingerprint' : 'binding_not_authorized');
  } else if (input.action !== 'inspect' || input.allowFirstUserBinding !== true || ownedUserCount !== 1
    || input.expectedFirstUserFingerprint != null)
    return modelFirstUserFailure('binding_not_authorized');
} else if (input.expectedFirstUserFingerprint != null || globalThis.__computaModelFirstProof)
  return modelFirstUserFailure('first_missing');
if (usageLimited && input.action !== 'stop') return modelUsageLimitFailure();
if (input.action !== 'stop' && modelSafeguardsPaused()) return modelSafeguardFailure();

// A fresh negative decision, independent of diagnostic snapshots. Any reply
// markup (even hidden), text in an alternative assistant wrapper, interruption,
// sign-in, quota or dialog prevents this narrow zero-output state.
function modelClaudeNoOutputPending(guard) {
  try {
    if (guard() !== true || modelUsageLimited() || modelSafeguardsPaused() || modelVisibleDialog()) return null;
    const authControls = document.querySelectorAll('a, button');
    if (authControls.length > 256) return null;
    for (const node of authControls) if (modelVisible(node)
      && /^(?:Log in|Sign in)(?:\s|$)/i.test(node.getAttribute('aria-label') || (node.innerText || '').trim())) return null;
    if (document.querySelectorAll('[data-perf-reply-text]').length !== 0) return null;
    const roots = document.querySelectorAll('[data-testid="assistant-message"]');
    if (roots.length > 1) return null;
    let visited = 0;
    for (const root of roots) {
      const stack = [{ node: root, index: 0 }];
      while (stack.length) {
        const frame = stack.at(-1), children = frame.node.childNodes;
        if (frame.index >= children.length) { stack.pop(); continue; }
        if (visited === 64) return null; // Incomplete traversal is not absence.
        const child = children[frame.index++]; visited++;
        if (child.nodeType === 3 && child.length !== 0) return null;
        if (child.nodeType === 1) stack.push({ node: child, index: 0 });
      }
    }
    const current = modelCompletionObservation();
    if (current.answers.length !== 0 || current.answer || current.message || current.copy
      || current.scopedCopies !== 0 || current.enabledCopies !== 0 || current.interrupted
      || current.answerComplete || typeof current.busy !== 'boolean' || guard() !== true) return null;
    return { busy: current.busy };
  } catch { return null; }
}
// The native turn lease is restricted to the exact named Haiku pilot. Keep
// physical message pins in this isolated document only, through its final close.
const haikuFailure = { error: 'conversation_changed', detail: 'submission_message' };
// Attach one fixed reason to the existing first-readiness rejection. This never rereads the page.
function haikuDraftRejected(reason) {
  if (input.claudeRetainedTurn === true && input.action === 'sendReady' && input.submissionSequence === 1)
    haikuFailure.haikuFirstReadyReason = reason;
  return false;
}
const haikuCapability = { submissionOwnershipCapability: 'per_submission_ownership_v1' };
const haikuExactChoice = choice => choice?.key === 'Haiku 5.5' && choice.label === 'Haiku 5.5';
const haikuRaw = node => node?.innerText;
function haikuContext(turn) {
  return globalThis.__computaClaudeTurn === turn && turn.owner === input.ownerToken && turn.document === document && window === window.top
    && globalThis.__computaModelOwner === turn.owner && document.URL === input.expectedURL
    && (!turn.url || turn.url === document.URL) && modelTemporaryVerified();
}
function haikuPicker() {
  if (!haikuExactChoice(input.expectedModelChoice)) return null;
  const picker = websiteModelPickerState('claude');
  return picker.triggerCount === 1 && !picker.physicalMenus.length && !picker.conflicting && !picker.duplicate
    && haikuExactChoice(picker.evidence?.selected) ? picker.trigger : null;
}
function haikuTranscript(turn) {
  if (!haikuContext(turn)) return null;
  const users = modelUserRoots(), completion = modelCompletionObservation(), answers = completion.answers;
  const rows = turn.rows;
  const messages = document.querySelectorAll('[data-testid="assistant-message"]');
  const rawUsers = document.querySelectorAll('[data-testid="user-message"]');
  if (rawUsers.length !== users.length || users.length > rows.length || answers.length > users.length || messages.length !== answers.length
    || answers.some((answer, i) => answer.closest('[data-testid="assistant-message"]') !== messages[i])) return null;
  for (let i = 0; i < rows.length; i++) {
    const row = rows[i], user = users[i], answer = answers[i];
    if (row.user && row.user !== user || row.answer && row.answer !== answer) return null;
    if (user && (!row.sent || !user.isConnected || !modelVisible(user) || haikuRaw(user) !== row.outbound
        || i && answers[i-1]?.compareDocumentPosition(user) !== 4)) return null;
    if (answer && (!answer.isConnected || user.compareDocumentPosition(answer) !== 4)) return null;
    if (row.answer && (answer.closest('[data-testid="assistant-message"]') !== row.message
        || answer.closest('[role="article"]') !== row.article
        || row.message.getAttribute('data-is-streaming') !== 'false'
        || modelResponseText(answer, modelResponseExtraction(answer)) !== row.text)) return null;
  }
  return { users, completion };
}
// Check the exact authored text of the one ProseMirror paragraph we inserted.
// WebKit may render block spacing after that paragraph; it is never removed
// from a user-message echo, and an authored extra newline still fails.
function haikuExactEditor(composer, prompt) {
  const rendered = composer.innerText;
  if (rendered !== prompt && rendered !== prompt + '\n' && rendered !== prompt + '\n\n') return haikuDraftRejected('editor_rendered');
  const paragraph = composer.childNodes.length === 1 && composer.childNodes[0];
  if (!composer.classList.contains('ProseMirror') || !paragraph || paragraph.tagName !== 'P'
    || !paragraph.childNodes.length || paragraph.childNodes.length > 8_192) return haikuDraftRejected('editor_paragraph');
  // The provider reconciles its single literal paragraph with dir=auto after input.
  const autoDirection = paragraph.attributes.length === 1 && paragraph.getAttribute('dir') === 'auto';
  if (paragraph.attributes.length && (!autoDirection || paragraph.namespaceURI !== 'http://www.w3.org/1999/xhtml'
    || paragraph.attributes[0].namespaceURI !== null || !modelVisible(paragraph)
    || !paragraph.checkVisibility?.({ opacityProperty: true, visibilityProperty: true, contentVisibilityAuto: true })))
    return haikuDraftRejected('editor_paragraph');
  let offset = 0;
  for (const node of paragraph.childNodes) {
    const text = node.nodeType === 3 ? node.textContent
      : node.tagName === 'BR' && !node.attributes.length && !node.childNodes.length
        && (!autoDirection || node.namespaceURI === paragraph.namespaceURI && modelVisible(node)
          && node.checkVisibility?.({ opacityProperty: true, visibilityProperty: true, contentVisibilityAuto: true })) ? '\n' : null;
    if (text === null) return haikuDraftRejected('editor_node');
    if (!prompt.startsWith(text, offset)) return haikuDraftRejected('editor_text');
    offset += text.length;
  }
  return offset === prompt.length || haikuDraftRejected('editor_text');
}
function haikuDraft(action, composer, prompt) {
  let turn = globalThis.__computaClaudeTurn;
  const seq = input.submissionSequence, marker = input.submissionMarker;
  if (!Number.isInteger(seq) || seq < 1 || seq > 16 || typeof marker !== 'string'
    || !/^[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}$/i.test(marker)
    || !prompt.endsWith('\n\nComputa session marker: ' + marker)) return haikuDraftRejected('marker');
  if (!turn && action === 'insert' && seq === 1 && marker === input.expectedFirstUserMarker) {
    turn = { owner: input.ownerToken, document, url: null, rows: [] };
    globalThis.__computaClaudeTurn = turn;
  }
  if (!turn) return haikuDraftRejected('turn');
  const captured = haikuTranscript(turn), trigger = haikuPicker(), prior = turn.rows[seq-2];
  if (!captured) return haikuDraftRejected('transcript');
  if (!trigger) return haikuDraftRejected('picker');
  if (captured.users.length !== seq-1
      || captured.completion.answers.length !== seq-1 || captured.completion.busy || captured.completion.interrupted
      || (seq > 1 && (!prior?.answer || !captured.completion.answerComplete
        || captured.completion.answer !== prior.answer || captured.completion.message !== prior.message
        || captured.completion.article !== prior.article || captured.completion.copy !== prior.copy
        || captured.completion.actionBar !== prior.actionBar || prior.completedPicker !== trigger
        || !input.expectedSubmissionProofs?.some(pin => pin.sequence === seq-1 && pin.fingerprint === prior.fingerprint)))) return haikuDraftRejected('prior_state');
  if (action === 'insert') {
    if (turn.rows.length !== seq-1 || turn.rows.some(row => row.marker === marker)) return false;
    turn.rows.push({ marker, outbound: prompt, composer, trigger, sent: false });
    return true;
  }
  const row = turn.rows[seq-1];
  if (turn.rows.length !== seq || !row || row.sent) return haikuDraftRejected('row');
  if (row.composer !== composer) return haikuDraftRejected('composer_pin');
  if (row.trigger !== trigger) return haikuDraftRejected('picker_pin');
  if (row.outbound !== prompt || row.marker !== marker) return haikuDraftRejected('draft_binding');
  if (!composer.isConnected) return haikuDraftRejected('composer_detached');
  if (!haikuExactEditor(composer, prompt)) return false;
  if (action === 'submit') row.sent = true; // Claim once before dispatch, including an uncertain acknowledgment.
  return true;
}
async function haikuRead(observed) {
  if (observed.error) return observed;
  const turn = globalThis.__computaClaudeTurn;
  if (!turn) return observed.userCount || input.action === 'submit' ? haikuFailure : observed;
  if (input.action === 'submit') return observed.submitted === true && haikuContext(turn)
    ? { ...observed, ...haikuCapability } : haikuFailure;
  const view = haikuTranscript(turn);
  if (!view) {
    haikuDraftRejected('final_transcript');
    return haikuFailure;
  }
  const count = view.users.length, row = turn.rows[count-1];
  if (!count) return { ...observed, ...haikuCapability };
  const user = view.users[count-1], pin = input.expectedSubmissionProofs?.find(pin => pin.sequence === count);
  const cleanup = input.claudeRetainedCleanup === true && ['inspect', 'stop'].includes(input.action);
  if (!row || !pin || !cleanup && !haikuPicker()) return haikuFailure;
  if (!row.user) {
    if (input.action !== 'inspect' || !row.sent || row.fingerprint) return haikuFailure;
    const canonical = row.outbound.replace(/\r\n?/g, '\n').normalize('NFC').trim();
    const bytes = await crypto.subtle.digest('SHA-256', new TextEncoder().encode(canonical));
    const digest = [...new Uint8Array(bytes)].map(b => b.toString(16).padStart(2,'0')).join('');
    const after = haikuTranscript(turn);
    if (digest !== pin.fingerprint || !after || after.users.length !== count || after.users[count-1] !== user
      || !cleanup && !haikuPicker() || !observed.firstUserVerified) return haikuFailure;
    row.user = user; row.fingerprint = digest; turn.url ??= document.URL;
  }
  if (pin.fingerprint !== row.fingerprint) return haikuFailure;
  const proof = { ...haikuCapability, submissionProof: { sequence: count, fingerprint: row.fingerprint } };
  if (cleanup) return { ...observed, ...proof, text: '', answerComplete: false };
  if (observed.answerComplete === true) {
    if (!row.answer && input.action !== 'inspect') return haikuFailure;
    const current = modelCompletionObservation();
    const picker = haikuPicker();
    if (!picker || !current.answerComplete || current.answers.length !== count || !current.answer || !current.copy
      || !['answer', 'message', 'article', 'actionBar', 'copy'].every(key => current[key] === view.completion[key]) || (row.answer && row.answer !== current.answer)
      || modelResponseText(current.answer, modelResponseExtraction(current.answer)) !== observed.text
      || !haikuTranscript(turn)) return haikuFailure;
    if (!row.answer) Object.assign(row, { answer: current.answer, message: current.message, article: current.article,
      copy: current.copy, actionBar: current.actionBar, completedPicker: picker, text: observed.text });
  }
  return { ...observed, ...proof };
}

let completionSnapshot = null, claudePendingCheck = null, claudeDiscoveryQuotaRecheckCurrent = null;
async function providerPageAction() {
  websiteModelDiagnosticPhase('page_action');
  const modelState = websiteModelPickerState('claude');
  if (['discoverModels', 'selectModel', 'modelDiagnostic'].includes(input.action)) {
    const freshPickerContext = () => window === window.top && document.URL === input.expectedURL
      && globalThis.__computaModelOwner === input.ownerToken && modelUserRoots().length === 0
      && globalThis.__computaModelFirstSubmitted !== true
      && document.querySelectorAll('[data-testid="assistant-message"]').length === 0;
    if (input.action !== 'discoverModels' || globalThis.__computaModelDiscovery?.completed === true)
      return websiteModelPickerAction(modelState, input, ownedUserCount === 0 && freshPickerContext(), freshPickerContext);
    const result = await websiteModelPickerAction(modelState, input, ownedUserCount === 0 && freshPickerContext(), freshPickerContext);
    if (result.error || result.pending || !Array.isArray(result.modelChoices) || !result.modelChoices.length
      || globalThis.__computaModelDiscovery?.completed !== true) return result;
    let limited = false;
    try {
      // A newly complete reset card can abort only after this verified close.
      const readDocument = document;
      const currentClosedPicker = () => {
        if (document !== readDocument || !freshPickerContext()) return null;
        const closed = websiteModelPickerState('claude'), trigger = closed.trigger;
        if (closed.triggerCount !== 1 || trigger !== modelState.trigger || !closed.enabled(trigger) || closed.physicalMenus.length
          || ![null, 'false'].includes(trigger.getAttribute('aria-expanded'))
          || ![null, 'closed'].includes(trigger.getAttribute('data-state')) || !modelTemporaryVerified()
          || !modelFind([modelFreshQuotaEditorSelector])) return null;
        return closed;
      };
      const closed = currentClosedPicker();
      if (!closed) return result;
      limited = modelFreshAccountUsageLimited(true) || modelFiveHourUsageLimited();
      const controlsReady = modelLastFreshResetCardControlsReady;
      const deadline = input.evaluationDeadlineEpochMilliseconds;
      if (controlsReady && Number.isSafeInteger(deadline) && typeof input.operationID === 'string'
        && typeof window.webkit?.messageHandlers?.computaModelClock?.postMessage === 'function') {
        const now = Date.now(), until = Math.min(now + 1_500, deadline - 100);
        if (until > now) {
          let invalidated = false;
          const current = () => {
            if (invalidated) return false;
            try {
              const picker = currentClosedPicker();
              const editors = document.querySelectorAll(modelFreshQuotaEditorSelector), editor = editors[0];
              invalidated = !picker || (closed.selected ? !websiteModelChoiceEqual(picker.selected, closed.selected) : picker.selected != null)
                || picker.duplicate || picker.conflicting || picker.indicatorInvalid || picker.selectionAmbiguous || picker.navigationAmbiguous
                || editors.length !== 1 || !modelVisible(editor) || !!editor.parentElement?.closest(modelFreshQuotaExcluded)
                || !modelFreshQuotaEditorEmpty(editor) || document.querySelectorAll(modelFreshQuotaAuthored).length !== 0;
            } catch { invalidated = true; }
            return !invalidated;
          };
          claudeDiscoveryQuotaRecheckCurrent = current;
          let clockFailed = false;
          await websiteModelWaitForChange(until, () => {
            if (!current()) return true;
            try { return modelFiveHourUsageLimited() || controlsReady(); } catch { return false; }
          }, 'model_wait', () => { clockFailed = true; }, true);
          if (!current()) return { error: 'model_unverified' };
          if (!clockFailed && Date.now() < deadline) limited = modelFreshAccountUsageLimited(true) || modelFiveHourUsageLimited();
        }
      }
      // Earlier legacy quota counters in the temporary proof predate this close.
      if (modelLastFreshResetCardOutcome !== null) {
        const quotaDiagnostic = modelQuotaDiagnostic(true, null);
        return limited ? { error: 'website_usage_limit', quotaDiagnostic } : { ...result, quotaDiagnostic };
      }
    } catch { /* Diagnostic collection cannot change an observed quota decision. */ }
    return limited ? { error: 'website_usage_limit' } : result;
  }
  if (input.action !== 'stop' && input.expectedModelChoice != null) {
    const submittedProof = globalThis.__computaModelFirstProof;
    const submittedMarker = globalThis.__computaModelFirstMarker;
    const submittedReadGuard = () => snapshotUnchanged() && modelTemporaryVerified()
      && globalThis.__computaModelFirstSubmitted === true
      && globalThis.__computaModelFirstMarker === submittedMarker
      && globalThis.__computaModelFirstProof === submittedProof
      && (!submittedProof || submittedProof.marker === submittedMarker
        && submittedProof.fingerprint === firstUserFingerprint && submittedProof.identity === firstUserIdentity);
    const pendingAllowed = input.allowClaudeModelObservationPending === true && input.action === 'inspect'
      && input.allowFirstUserBinding === false && ownedUserCount === 1 && firstSnapshot && submittedProof
      && Array.isArray(input.expectedUserCounts) && input.expectedUserCounts.length === 1 && input.expectedUserCounts[0] === 1
      && typeof input.expectedFirstUserFingerprint === 'string' && input.expectedFirstUserFingerprint === firstUserFingerprint
      && submittedProof.fingerprint === firstUserFingerprint && submittedProof.identity === firstUserIdentity;
    let rememberedTrigger = null;
    if (pendingAllowed) {
      try { rememberedTrigger = globalThis.__computaClaudeLastModelTrigger; } catch { /* No pending privilege. */ }
    }
    const pendingGuard = () => {
      if (!pendingAllowed || !submittedReadGuard() || globalThis.__computaClaudeLastModelTrigger !== rememberedTrigger
        || !rememberedTrigger || rememberedTrigger.owner !== input.ownerToken || rememberedTrigger.document !== document
        || rememberedTrigger.url !== document.URL || rememberedTrigger.node?.isConnected !== false) return false;
      const current = websiteModelPickerState('claude');
      return !current.trigger && current.triggerCount === 0 && current.triggerCandidates.length === 0
        && current.triggerScan.length < 256 && !current.duplicate && !current.conflicting && !current.indicatorInvalid
        && !current.selectionAmbiguous && !current.navigationAmbiguous && current.physicalMenus.length === 0 && current.allMenus.length === 0
        && submittedReadGuard();
    };
    const pendingCheck = () => modelClaudeNoOutputPending(pendingGuard);
    const proof = await websiteModelReadEvidence('claude', input.expectedModelChoice, null,
      { scope: 'action_precheck', action: input.action,
        ...(pendingAllowed ? { claudeNoOutputPending: pendingCheck } : {}),
        ...(['inspect', 'verifyModel'].includes(input.action) && firstSnapshot && firstUserFingerprint !== null
          && globalThis.__computaModelFirstSubmitted === true ? {
            claudeSubmittedReadGuard: submittedReadGuard,
            claudeRemountCompletionDiagnostic: () => modelRemountCompletionDiagnostic(submittedReadGuard)
          } : {}) });
    if (proof.error) return proof;
    // Reading a freshly mounted picker yields. Before any editor mutation,
    // recheck the same native ownership and first-message snapshot again.
    const currentCount = modelUserRoots().length;
    if (window !== window.top || document.URL !== input.expectedURL || globalThis.__computaModelOwner !== input.ownerToken
      || currentCount !== ownedUserCount) return websiteModelAcknowledgedUserAppend(input, ownedUserCount, currentCount,
        firstSnapshot ? { snapshotIntact: snapshotUnchanged(true), fingerprint: firstUserFingerprint, identity: firstUserIdentity } : null,
        modelTemporaryVerified()) || modelFirstUserFailure('count_after_model_read', false, 'user_count');
    if (firstSnapshot && !snapshotUnchanged()) return await websiteModelReplacementObservation(input, ownedUserCount, firstSnapshot,
      { roots: modelUserRoots, body: modelUserBody, text: normalizedBody,
        identity: root => root.closest('[id]')?.getAttribute('id'), temporary: modelTemporaryVerified })
      || modelFirstUserFailure('snapshot_after_model_read');
    if (proof.claudeModelObservationPending === true) {
      const pending = pendingCheck();
      if (!pending) return { error: 'model_unverified' };
      claudePendingCheck = pendingCheck;
      return { claudeModelObservationPending: true, url: document.URL, temporary: true, conversationIdentity: null,
        userCount: 1, firstUserIdentity, firstUserFingerprint, firstUserVerified: true, firstUserMarkerVerified: true,
        responseCount: 0, text: '', answerComplete: false, busy: pending.busy, interrupted: false };
    }
    modelState.evidence = proof.modelEvidence;
  }
  if (input.action === 'verifyModel') return { modelEvidence: modelState.evidence };

  const { action, prompt, expectedFirstUserMarker } = input;
  const usageLimited = modelUsageLimited();
  if (usageLimited && action !== 'stop') return modelUsageLimitFailure();
  const safeguardsPaused = modelSafeguardsPaused();
  if (safeguardsPaused && action !== 'stop') return modelSafeguardFailure();
  // Native's pause-cleanup read may only observe the same block. If it vanished,
  // it must never fall through to the ordinary clickable Stop branch.
  if (action === 'stop' && input.requireClaudeSafeguardPause === true && !safeguardsPaused)
    return { error: 'model_unverified' };
  const composer = modelFind(['[data-testid="chat-input"][contenteditable="true"][role="textbox"]']);
  const completion = modelCompletionObservation();
  const { answers, answer, stop, message, article, busy, interrupted, scopedCopies, enabledCopies, answerComplete } = completion;
  completionSnapshot = completion;
  const temporary = modelTemporaryVerified();
  const temporaryActionAvailable = modelEnabled(modelFind(['button[aria-label="Use incognito"]']));
  const responseExtraction = modelResponseExtraction(answer);
  const state = { modelEvidence: modelState.evidence, url: document.URL, temporary, temporaryActionAvailable, conversationIdentity: null, composer: !!composer,
    responseCount: answers.length, userCount: ownedUserCount, firstUserIdentity, firstUserFingerprint,
    firstUserVerified: ownedUserCount > 0, firstUserMarkerVerified: ownedUserCount > 0,
    busy, interrupted, text: modelResponseText(answer, responseExtraction).slice(0, 220_001),
    answerComplete, completionEvidence: { codeStructure: modelResponseStructure(answer, responseExtraction),
      claudeCompletionStructure: modelCompletionStructure(answer, message, article), modernMarkers: 0, logicalAnswers: answers.length,
      scopedCopies, enabledCopies, depth: -1 } };
  if (action === 'inspect') {
    const signIn = !composer && [...document.querySelectorAll('a, button')].filter(modelVisible)
      .some(node => /^(?:Log in|Sign in)(?:\s|$)/i.test(node.getAttribute('aria-label') || (node.innerText || '').trim()));
    return { ...state, signIn, debugStructure: '', quotaDiagnostic: modelQuotaDiagnostic(ownedUserCount === 0) };
  }
  if (action === 'enableTemporary') {
    if (temporary) return { ...state, enabled: true };
    if (ownedUserCount || answers.length || globalThis.__computaModelFirstSubmitted) return { error: 'not_fresh' };
    if (globalThis.__computaModelTemporaryRequested) return modelTemporaryFailure('temporary_mode_unverified');
    const toggle = modelFind(['button[aria-label="Use incognito"]']);
    if (!modelEnabled(toggle)) return modelTemporaryFailure('temporary_mode_unavailable');
    // Claim before the single click. A lost acknowledgment cannot toggle back.
    globalThis.__computaModelTemporaryRequested = true;
    toggle.click();
    return { ...state, enabled: false };
  }
  if (!temporary) return modelTemporaryFailure('temporary_mode_unverified');
  if (action === 'stop') {
    if (safeguardsPaused) return { ...state, responseBlocked: true, busy: false, stopped: false, text: '', answerComplete: false };
    if (usageLimited) return { ...state, usageLimited: true, busy: false, stopped: false };
    if (input.claudeRetainedTurn === true && modelEnabled(stop)) {
      const turn = globalThis.__computaClaudeTurn, count = turn?.rows.length, last = turn?.rows.at(-1);
      if (input.claudeRetainedCleanup !== true || !last?.user || haikuTranscript(turn)?.users.length !== count
        || !input.expectedSubmissionProofs?.some(pin => pin.sequence === count && pin.fingerprint === last.fingerprint)) return haikuFailure;
    }
    if (modelEnabled(stop)) stop.click();
    return { ...state, stopped: !!stop };
  }
  if (!modelEnabled(composer) || busy) return { error: 'composer_unavailable' };
  if (modelVisibleDialog(true) || modelVisibleDialog() && !websiteModelHitTestTarget(composer)) return { error: 'composer_unavailable' };
  const value = composer instanceof HTMLTextAreaElement ? composer.value : composer.innerText;
  if (action === 'prepare') {
    if (value?.trim()) return { error: 'composer_not_empty' };
    if (ownedUserCount === 0) globalThis.__computaModelFirstPrepared = true;
    composer.focus();
    return { ...state, prepared: document.activeElement === composer || composer.contains(document.activeElement) };
  }
  if (typeof prompt !== 'string' || !prompt.trim() || prompt.length > 180_000) return { error: 'prompt_not_inserted' };
  if (action === 'insert') {
    if (value?.trim()) return { error: 'composer_not_empty' };
    if (input.claudeRetainedTurn === true && !haikuDraft('insert', composer, prompt)) return haikuFailure;
    if (ownedUserCount === 0) {
      if (globalThis.__computaModelFirstSubmitted || typeof expectedFirstUserMarker !== 'string'
        || !/^[a-f0-9-]{36}$/i.test(expectedFirstUserMarker)
        || !prompt.endsWith(`\n\nComputa session marker: ${expectedFirstUserMarker}`))
        return { error: 'conversation_changed', detail: 'first_user_message' };
      globalThis.__computaModelFirstPrompt = prompt;
    }
    modelClaudeStartSendTrace(composer);
    composer.focus();
    if (composer instanceof HTMLTextAreaElement) {
      Object.getOwnPropertyDescriptor(HTMLTextAreaElement.prototype, 'value').set.call(composer, prompt);
      composer.dispatchEvent(new InputEvent('input', { bubbles: true, inputType: 'insertText', data: prompt }));
    } else {
      const selection = window.getSelection();
      if (!selection) return { error: 'caret_unavailable' };
      const range = document.createRange();
      range.selectNodeContents(composer); range.collapse(false);
      selection.removeAllRanges(); selection.addRange(range);
      if (!composer.contains(selection.anchorNode) || !composer.contains(selection.focusNode)) return { error: 'caret_unavailable' };
      if (composer.classList.contains('ProseMirror')) {
        const paragraph = document.createElement('p');
        prompt.split('\n').forEach((line, index) => {
          if (index) paragraph.appendChild(document.createElement('br'));
          paragraph.appendChild(document.createTextNode(line));
        });
        composer.replaceChildren(paragraph);
        range.selectNodeContents(paragraph); range.collapse(false);
        selection.removeAllRanges(); selection.addRange(range);
        composer.dispatchEvent(new InputEvent('input', { bubbles: true, inputType: 'insertText', data: prompt }));
      } else if (!document.execCommand('insertText', false, prompt)) return { error: 'insert_command_rejected' };
    }
    return { ...state, inserted: true };
  }
  const actual = (value || '').replace(/\r\n/g, '\n').trim(), expected = prompt.trim();
  if (actual !== expected) {
    const detail = !actual ? 'editor_empty'
      : actual.replace(/\n+/g, '\n') === expected.replace(/\n+/g, '\n') ? 'line_break_expansion'
      : actual.replace(/\u00a0/g, ' ') === expected ? 'nonbreaking_spaces' : 'text_difference';
    return { error: 'prompt_not_inserted', detail, ...modelEditorDifference(actual, expected), actualLength: actual.length, expectedLength: expected.length,
      actualLines: actual.split('\n').length, expectedLines: expected.split('\n').length };
  }
  const sendCandidates = [...document.querySelectorAll(modelClaudeSendSelector)];
  const send = sendCandidates.find(modelVisible);
  const sendUnobstructed = !modelVisibleDialog(true) && (!modelVisibleDialog() || websiteModelHitTestTarget(send));
  if (action === 'sendReady' && input.claudeRetainedTurn === true && !haikuDraft('sendReady', composer, prompt))
    return haikuFailure;
  const sendFailure = !send ? 'no_visible_exact_send' : !modelEnabled(send) ? 'disabled_or_hidden'
    : !sendUnobstructed ? 'not_unobstructed' : null;
  const claudeSendDiagnostic = sendFailure ? modelClaudeSendDiagnostic(composer, actual, sendCandidates, send) : undefined;
  if (action === 'sendReady') {
    return sendFailure ? { ...state, sendReady: false, claudeSendReadiness: sendFailure, claudeSendDiagnostic }
      : { ...state, sendReady: true };
  }
  modelClaudeEndSendTrace();
  if (sendFailure) return { error: 'send_unavailable', detail: sendFailure, claudeSendDiagnostic };
  if (globalThis.__computaModelLastSubmissionCount !== undefined
    && ownedUserCount <= globalThis.__computaModelLastSubmissionCount)
    return { error: 'conversation_changed', detail: 'user_count' };
  if (input.claudeRetainedTurn === true && !haikuDraft('submit', composer, prompt)) return haikuFailure;
  if (ownedUserCount === 0) {
    if (globalThis.__computaModelFirstSubmitted || globalThis.__computaModelFirstPrompt !== prompt
      || !prompt.endsWith(`\n\nComputa session marker: ${expectedFirstUserMarker}`))
      return { error: 'conversation_changed', detail: 'first_user_message' };
    globalThis.__computaModelFirstMarker = expectedFirstUserMarker;
    globalThis.__computaModelFirstSubmitted = true;
  }
  globalThis.__computaModelLastSubmissionCount = ownedUserCount;
  send.click();
  return { submitted: true };
}
const actionObservation = await providerPageAction();
if (claudeDiscoveryQuotaRecheckCurrent && !claudeDiscoveryQuotaRecheckCurrent()) return { error: 'model_unverified' };
const pauseContextIntact = () => window === window.top && document.URL === input.expectedURL
  && globalThis.__computaModelOwner === input.ownerToken && modelUserRoots().length === ownedUserCount;
if (input.action === 'discoverModels' && actionObservation.error === 'website_usage_limit')
  return pauseContextIntact() && document.querySelectorAll('[data-testid="assistant-message"]').length === 0
    ? actionObservation : { error: 'model_unverified' };
const pageObservation = pauseContextIntact() && !modelOwnershipRejected(actionObservation)
  && input.action !== 'stop' && modelSafeguardsPaused() ? modelSafeguardFailure() : actionObservation;
// This explicitly negative result releases no model/answer/action proof. All
// outer first-body, owner, count, mode and quota guards below still apply.
const observed = pageObservation.claudeModelObservationPending === true && claudePendingCheck
  ? pageObservation : await websiteModelFinalGuard('claude', input, pageObservation, modelTemporaryVerified);
// The final model proof can yield while opening/closing the picker. Never
// admit a stale completed response if its exact physical landmarks, text, latest
// answer, or streaming state changed during that proof. A fresh read may qualify
// the replacement; this read only withdraws completion and performs no action.
if (!observed.error && observed.answerComplete === true) {
  const current = modelCompletionObservation();
  const unchanged = completionSnapshot && current.answerComplete
    && ['answer', 'message', 'article', 'actionBar', 'copy'].every(key => current[key] === completionSnapshot[key])
    && current.answers.length === completionSnapshot.answers.length
    && modelResponseText(current.answer, modelResponseExtraction(current.answer)).slice(0, 220_001) === observed.text;
  if (!unchanged) {
    observed.answerComplete = false;
    observed.busy = current.busy; observed.interrupted = current.interrupted;
    observed.completionEvidence = { ...observed.completionEvidence, logicalAnswers: current.answers.length,
      scopedCopies: current.scopedCopies, enabledCopies: current.enabledCopies,
      claudeCompletionStructure: modelCompletionStructure(current.answer, current.message, current.article) };
  }
}
if (observed.error === 'first_user_observation_replaced') return observed;
if (['inspect', 'verifyModel'].includes(input.action) && modelUserRoots().length !== ownedUserCount) {
  const append = websiteModelAcknowledgedUserAppend(input, ownedUserCount, modelUserRoots().length,
    firstSnapshot ? { snapshotIntact: snapshotUnchanged(true), fingerprint: firstUserFingerprint, identity: firstUserIdentity } : null,
    modelTemporaryVerified());
  if (append) return append;
  if (!firstSnapshot) return modelFirstUserFailure('count_after_model_action', false, 'user_count');
}
if (firstSnapshot) {
  if (!snapshotUnchanged(input.action === 'submit')) return await websiteModelReplacementObservation(input, ownedUserCount, firstSnapshot,
    { roots: modelUserRoots, body: modelUserBody, text: normalizedBody,
      identity: root => root.closest('[id]')?.getAttribute('id'), temporary: modelTemporaryVerified })
    || modelFirstUserFailure('snapshot_after_action', input.action === 'submit');
  if (observed.error === 'website_usage_limit' || input.action !== 'stop' && modelUsageLimited())
    return { error: 'website_usage_limit' };
  if (!modelTemporaryVerified()) return modelTemporaryFailure('temporary_mode_unverified');
  if (!modelOwnershipRejected(observed) && input.action !== 'stop' && modelSafeguardsPaused()) return modelSafeguardFailure();
  if (observed.error) return observed;
  if (observed.claudeModelObservationPending === true) {
    const pending = claudePendingCheck?.();
    if (!pending) return { error: 'model_unverified' };
    observed.busy = pending.busy;
  }
  if (!globalThis.__computaModelFirstProof) {
    if (observed.temporary !== true) return modelTemporaryFailure('temporary_mode_unverified');
    globalThis.__computaModelFirstProof = { marker: input.expectedFirstUserMarker, fingerprint: firstUserFingerprint,
      identity: firstUserIdentity };
  }
  // A disappearing first-user marker can be diagnosed without retaining an
  // authored DOM subtree after unmount. Never use this handle for ownership.
  try {
    const proof = globalThis.__computaModelFirstProof;
    if (typeof WeakRef === 'function' && proof.diagnosticRoot?.deref() !== firstSnapshot.root)
      proof.diagnosticRoot = new WeakRef(firstSnapshot.root);
  } catch { /* Diagnostics cannot affect a verified submission or response. */ }
  // Submit intentionally exposes its acknowledgment only, as in the native contract.
  if (input.action === 'submit') return input.claudeRetainedTurn === true ? haikuRead(observed) : observed;
  const verified = { ...observed, firstUserVerified: true, firstUserFingerprint, firstUserMarkerVerified: true };
  return input.claudeRetainedTurn === true ? haikuRead(verified) : verified;
}
if (observed.freshQuotaAbort === true) return observed;
if (pauseContextIntact() && !modelOwnershipRejected(observed) && input.action !== 'stop' && modelSafeguardsPaused())
  return modelSafeguardFailure();
const fresh = { ...observed, firstUserVerified: false, firstUserFingerprint: null };
return input.claudeRetainedTurn === true ? haikuRead(fresh) : fresh;
