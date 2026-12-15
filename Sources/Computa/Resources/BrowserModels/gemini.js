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
function modelResponseText(answer) {
  if (!answer) return '';
  const rendered = (answer.innerText || answer.textContent || '').trim();
  const blocks = [...answer.querySelectorAll('pre')];
  if (blocks.length !== 1) return rendered;
  const codes = [...blocks[0].querySelectorAll('code')];
  if (codes.length !== 1) return rendered;
  const code = codes[0], raw = code.textContent || '';
  if (raw.length > 220_000) return rendered;
  let envelope;
  try { envelope = JSON.parse(raw); } catch { return rendered; }
  if (!envelope || Array.isArray(envelope) || !['message', 'tool_calls'].includes(envelope.type)) return rendered;
  // Observed Gemini code chrome: the uppercase JSON leaf and Copy code
  // button share this header inside the provider's sole code-block wrapper.
  const wrapper = blocks[0].closest('div.formatted-code-block-internal-container');
  const chrome = new Set();
  if (wrapper && wrapper !== answer && answer.contains(wrapper)
    && wrapper.querySelectorAll('pre').length === 1 && wrapper.querySelectorAll('code').length === 1) {
    const headers = [...wrapper.querySelectorAll('div.code-block-decoration.header-formatted.gds-emphasized-body-m')]
      .filter(node => modelVisible(node) && !node.closest('pre'));
    if (headers.length === 1) {
      const labels = [...headers[0].querySelectorAll('span')].filter(node => modelVisible(node)
        && node.childElementCount === 0 && (node.textContent || '').trim() === 'JSON');
      const copies = [...headers[0].querySelectorAll('button[aria-label="Copy code"]')].filter(node =>
        modelEnabled(node) && !(node.textContent || '').trim());
      if (labels.length === 1 && copies.length === 1) { chrome.add(labels[0]); chrome.add(copies[0]); }
    }
  }
  let visited = 0;
  const onlyCodeAndWhitespace = node => {
    if (++visited > 10_000) return false;
    if (node === code || chrome.has(node)) return true;
    if (node.nodeType === 3) return /^\s*$/.test(node.textContent || '');
    if (node.nodeType !== 1) return true;
    // Actual controls inside this pre are code-block chrome, never surrounding prose.
    if (node.tagName.toLowerCase() === 'button' && blocks[0].contains(node)) return true;
    return [...node.childNodes].every(onlyCodeAndWhitespace);
  };
  return onlyCodeAndWhitespace(answer) ? raw : rendered;
}

// Diagnostic counts describe only this scoped answer; no response bytes leave this function.
function modelResponseStructure(answer) {
  const blocks = answer ? [...answer.querySelectorAll('pre')] : [];
  const allCodes = answer ? [...answer.querySelectorAll('code')] : [];
  const codes = blocks.length === 1 ? [...blocks[0].querySelectorAll('code')] : [];
  const code = codes.length === 1 ? codes[0] : null;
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
    codeTextLength: Math.min((code?.textContent || '').length, 220_001), outsideTextLength, outsideTruncated, preParentTags, outsideNodes };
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

// Fixed Gemini DOM adapter. Only native structured input runs this private-world program.
function modelVisible(node) {
  return !!node && node.isConnected && node.getClientRects().length > 0
    && getComputedStyle(node).visibility !== "hidden" && !node.closest('[inert], [aria-hidden="true"]');
}
function modelEnabled(node) { return modelVisible(node) && !node.disabled && node.getAttribute('aria-disabled') !== 'true'; }
function modelFind(selectors) { return selectors.flatMap(selector => [...document.querySelectorAll(selector)]).find(modelVisible); }
const modelTemporaryActionSelectors = ['button[aria-label="Temporary chat"]', 'button[aria-label="Turn on temporary chat"]'];
function modelTemporaryAction() {
  const controls = [...document.querySelectorAll(modelTemporaryActionSelectors.join(', '))].filter(node =>
    modelVisible(node) && !node.closest('user-query, model-response, .model-response-text, rich-textarea, [contenteditable], [role="textbox"], [hidden]'));
  return controls.length === 1 && modelEnabled(controls[0]) ? controls[0] : null;
}
function modelUserRoots() {
  const nodes = [...document.querySelectorAll('user-query')];
  return nodes.filter(node => !nodes.some(other => other !== node && other.contains(node)));
}
function modelUserBody(root) {
  if (!root) return null;
  // Observed Gemini markup keeps message bytes in one span while controls
  // occupy its sibling. Pin that body through the exact provider wrappers.
  const contents = [...root.querySelectorAll('div.query-content')];
  if (contents.length !== 1 || contents[0].closest('user-query') !== root || !modelVisible(contents[0])) return null;
  const child = (parent, tag, name) => {
    if (!parent) return null;
    const matches = [...parent.children].filter(node => node.tagName.toLowerCase() === tag && node.classList.contains(name));
    return matches.length === 1 && modelVisible(matches[0]) ? matches[0] : null;
  };
  const content = contents[0];
  const directAnchor = [...content.children].some(node => node.classList.contains('query-bubble-anchor'));
  let wrapper;
  if (directAnchor) {
    // The observed alternate layout omits the status wrapper. Admit only its
    // exact direct anchor path, never a competing status branch or sibling.
    wrapper = child(content, 'div', 'query-bubble-anchor');
    if (content.children.length !== 1 || !wrapper || wrapper.children.length !== 1
      || wrapper.classList.contains('query-bubble-with-status')) return null;
  } else {
    const status = child(content, 'div', 'query-bubble-with-status');
    if (!status) return null;
    // The original layout can place its bubble inside one explicit anchor.
    const hasAnchor = [...status.children].some(node => node.classList.contains('query-bubble-anchor'));
    wrapper = hasAnchor ? child(status, 'div', 'query-bubble-anchor') : status;
    if (!wrapper || hasAnchor && (status.children.length !== 1 || wrapper.children.length !== 1)) return null;
  }
  const bubble = child(wrapper, 'span', 'user-query-bubble-with-background');
  const body = child(bubble, 'span', 'ng-star-inserted');
  if (!body || body.closest('user-query') !== root
    || body.closest('[contenteditable="true"], [role="textbox"]')
    || body.querySelector('button, [role="button"], [contenteditable="true"], [role="textbox"]')) return null;
  return body;
}
function modelQueryHeadingFacts(node) {
  const empty = { headingSemantic: false, absolutePosition: false, onePixelBox: false,
    overflowHidden: false, rectClipped: false, insetClipped: false };
  try {
    if (!node || node.nodeType !== 1) return empty;
    const role = node.getAttribute('role'), style = getComputedStyle(node);
    return { headingSemantic: /^H[1-6]$/.test(node.tagName) && (role === null || role === 'heading') || role === 'heading',
      absolutePosition: style.position === 'absolute', onePixelBox: style.width === '1px' && style.height === '1px',
      overflowHidden: style.overflow === 'hidden' || style.overflowX === 'hidden' && style.overflowY === 'hidden',
      rectClipped: /^rect\(\s*0(?:px)?(?:\s*,\s*|\s+)0(?:px)?(?:\s*,\s*|\s+)0(?:px)?(?:\s*,\s*|\s+)0(?:px)?\s*\)$/.test(style.clip || ''),
      insetClipped: /^inset\(\s*50%\s*\)$/.test(style.clipPath || '') };
  } catch { return empty; }
}
function modelExpectedQueryCanonical(body, recovery = null) {
  try {
    if (window !== window.top || document.URL !== input.expectedURL || location.origin !== 'https://gemini.google.com'
      || globalThis.__computaModelOwner !== input.ownerToken || !modelURLAllowed() || !modelTemporaryVerified()) return null;
    const root = body.closest('user-query'), roots = modelUserRoots(), sequence = roots.indexOf(root) + 1;
    if (sequence < 1 || sequence > 10_000 || modelUserBody(root) !== body) return null;
    let text, marker;
    if (sequence === 1) {
      const context = globalThis.__computaModelFirstPromptContext;
      if (context?.document !== document || context.owner !== input.ownerToken
        || context.marker !== input.expectedFirstUserMarker || globalThis.__computaModelFirstSubmitted !== true
        || globalThis.__computaModelFirstMarker !== context.marker) return null;
      text = globalThis.__computaModelFirstPrompt; marker = context.marker;
    } else {
      const state = globalThis.__computaGeminiSubmissionState;
      if (!state || state.revoked || state.document !== document || state.owner !== input.ownerToken) return null;
      const records = [state.pending, state.lastVerified].filter(record => record?.sequence === sequence);
      if (records.length !== 1) return null;
      const record = records[0];
      const recoveryPermit = recovery?.record === record && recovery.root === root && recovery.body === body
        && state.lastVerified === record && record.phase === 'verified' && record.root && record.body
        && !record.root.isConnected && !record.body.isConnected
        && modelExpectedSubmissionProof(sequence)?.fingerprint === record.fingerprint;
      if (record.document !== document || record.owner !== input.ownerToken
        || !['send_claimed', 'verified'].includes(record.phase)
        || record.phase === 'verified' && (record.root !== root || record.body !== body) && !recoveryPermit
        || record.phase === 'send_claimed' && (record.root !== null || record.body !== null)
        || record.marker === input.expectedFirstUserMarker) return null;
      text = record.canonical; marker = record.marker;
    }
    if (typeof text !== 'string' || text.length > 180_200 || typeof marker !== 'string'
      || !/^[a-f0-9-]{36}$/i.test(marker)) return null;
    const canonical = text.replace(/\r\n?/g, '\n').normalize('NFC').trim(), suffix = `Computa session marker: ${marker}`;
    return canonical.length <= 180_200 && canonical.endsWith(`\n\n${suffix}`)
      && canonical.split(suffix).length === 2 ? canonical : null;
  } catch { return null; }
}
function modelQueryPayload(body, recovery = null) {
  // The measured rich message scaffold has a clipped screen-reader heading
  // followed by one literal paragraph per outbound line. Never use rendered
  // innerText as a fallback after recognizing this scaffold.
  let recognized = false;
  try {
    const containers = [...body.querySelectorAll('div.query-text')];
    // A block wrapper cannot silently become the legacy literal-SPAN path
    // just because a required rich-scaffold class disappeared.
    recognized = containers.length > 0 || body.querySelector('div') !== null;
    if (!recognized) return { recognized: false, text: null };
    if (containers.length !== 1 || containers[0].parentElement !== body
      || !containers[0].classList.contains('gds-body-l')) return { recognized, text: null };
    const query = containers[0];
    let count = 0, characters = 0, headerCharacters = 0;
    const countNode = (node, depth) => {
      if (++count > 8_192 || depth > 64) throw new Error('query_payload_budget');
      if (node.nodeType === 8) return;
      if (node.nodeType !== 1 && node.nodeType !== 3) throw new Error('query_payload_node');
    };
    const structuralChildren = (node, depth) => [...node.childNodes].filter(child => {
      countNode(child, depth);
      if (child.nodeType === 8) return false; // Angular comments have no rendered bytes.
      if (child.nodeType === 3 && child.data === '') return false;
      if (child.nodeType !== 1) throw new Error('query_payload_outside_text');
      return true;
    });
    const safeElement = node => {
      if (!modelVisible(node) || node.getAttribute('hidden') !== null || node.getAttribute('inert') !== null
        || node.getAttribute('contenteditable') !== null || node.getAttribute('tabindex') !== null
        || node.getAttribute('aria-hidden') === 'true') throw new Error('query_payload_hidden');
      const role = node.getAttribute('role');
      if (role !== null && role !== 'heading') throw new Error('query_payload_control');
      const style = getComputedStyle(node);
      if (style.display === 'none' || style.visibility === 'hidden' || style.visibility === 'collapse')
        throw new Error('query_payload_hidden');
    };
    countNode(body, 0); safeElement(body);
    const outer = structuralChildren(body, 1);
    if (outer.length !== 1 || outer[0] !== query) return { recognized, text: null };
    safeElement(query);
    const children = structuralChildren(query, 2), heading = children[0];
    if (children.length < 2 || !heading.classList.contains('cdk-visually-hidden')) return { recognized, text: null };
    safeElement(heading);
    const facts = modelQueryHeadingFacts(heading);
    // A zero-area clip hides the heading regardless of its CSS box dimensions.
    // Keep onePixelBox as a diagnostic, not an ownership requirement.
    if (!facts.headingSemantic || !facts.absolutePosition || !facts.overflowHidden
      || !facts.rectClipped && !facts.insetClipped) return { recognized, text: null };
    const literal = (node, depth, header = false) => {
      countNode(node, depth);
      if (node.nodeType === 8) return '';
      if (node.nodeType === 3) {
        if (typeof node.data !== 'string') throw new Error('query_payload_text');
        if (header) {
          headerCharacters += node.data.length;
          if (headerCharacters > 8_192) throw new Error('query_heading_length');
        } else {
          characters += node.data.length;
          // The only candidate framing adds two ASCII spaces per text row.
          if (characters > 180_200 + 2 * 8_192) throw new Error('query_payload_length');
        }
        return node.data;
      }
      safeElement(node);
      if (node.tagName !== 'SPAN' || node.getAttribute('role') !== null
        || !header && [...node.classList].some(name => name !== 'ng-star-inserted')) throw new Error('query_payload_markup');
      return [...node.childNodes].map(child => literal(child, depth + 1, header)).join('');
    };
    // Validate the omitted header subtree too; its text is never included in
    // the prompt, and controls or unknown rich markup cannot hide there.
    [...heading.childNodes].forEach(child => literal(child, 3, true));
    const rows = children.slice(1), lines = [], blank = [], directTextCounts = [];
    for (const row of rows) {
      safeElement(row);
      if (row.tagName !== 'P' || !row.classList.contains('query-text-line') || row.getAttribute('role') !== null)
        return { recognized, text: null };
      const nodes = [...row.childNodes].filter(node => {
        if (node.nodeType === 8) { countNode(node, 3); return false; }
        return true;
      });
      if (nodes.length === 1 && nodes[0].nodeType === 1 && nodes[0].tagName === 'BR') {
        countNode(nodes[0], 3); safeElement(nodes[0]);
        if (nodes[0].getAttribute('role') !== null || nodes[0].childNodes.length !== 0) return { recognized, text: null };
        lines.push(''); blank.push(true);
      } else {
        const line = [...row.childNodes].map(node => literal(node, 3)).join('');
        // One paragraph represents one line; nested linebreaks or empty
        // paragraphs without the measured lone BR are ambiguous.
        if (!line.length || /[\r\n]/.test(line)) return { recognized, text: null };
        lines.push(line); blank.push(false);
        directTextCounts.push(nodes.filter(node => node.nodeType === 3).length);
      }
    }
    const expected = modelExpectedQueryCanonical(body, recovery), raw = lines.join('\n');
    const normalize = text => text.replace(/\r\n?/g, '\n').normalize('NFC').trim();
    const singleFrame = lines.every((line, index) => blank[index]
      || line.length >= 3 && line.startsWith(' ') && line.endsWith(' '));
    const framedLines = singleFrame ? lines.map((line, index) => blank[index] ? '' : line.slice(1, -1)) : null;
    const framed = framedLines?.join('\n');
    const rawWholeMatches = expected !== null && raw.length <= 180_200 && normalize(raw) === expected;
    const singleFrameWholeMatches = expected !== null && framed !== undefined && framed.length <= 180_200 && normalize(framed) === expected;
    const selectedMode = rawWholeMatches ? 'literal' : singleFrameWholeMatches ? 'ascii_space_frame_v1' : 'unverified';
    const expectedLines = expected?.split('\n');
    const rowMatches = candidate => expectedLines?.length === rows.length && candidate
      ? candidate.filter((line, index) => line.normalize('NFC') === expectedLines[index]).length : 0;
    const queryTemplate = { kind: 'gemini_query_template_v1', expectedAvailable: expected !== null,
      rowCount: rows.length, brRowCount: blank.filter(Boolean).length, textRowCount: directTextCounts.length,
      directTextNodeMin: directTextCounts.length ? Math.min(...directTextCounts) : 0,
      directTextNodeMax: directTextCounts.length ? Math.max(...directTextCounts) : 0,
      allTextRowsSingleFrame: singleFrame, rawWholeMatches, singleFrameWholeMatches,
      rawRowMatches: rowMatches(lines), singleFrameRowMatches: rowMatches(framedLines),
      leadingSpaceRows: lines.filter((line, index) => !blank[index] && line.startsWith(' ')).length,
      trailingSpaceRows: lines.filter((line, index) => !blank[index] && line.endsWith(' ')).length, selectedMode };
    return { recognized, text: rawWholeMatches ? raw : singleFrameWholeMatches ? framed : null, queryTemplate };
  } catch { return { recognized, text: null }; }
}
function modelTemporaryHeadingFacts(heading) {
  const direct = [...heading.childNodes].filter(node => node.nodeType === 3).map(node => node.textContent || '').join('').trim();
  const initialTitle = direct === 'Just stopping by?' || [...heading.querySelectorAll('*')].slice(0, 256)
    .some(node => modelVisible(node) && node.childElementCount === 0 && (node.textContent || '').trim() === 'Just stopping by?');
  const supportLink = [...heading.querySelectorAll('a[href]')].some(node => {
    if (!modelVisible(node)) return false;
    try {
      const url = new URL(node.getAttribute('href'), document.URL);
      return url.origin === 'https://support.google.com' && !url.username && !url.password
        && url.pathname === '/gemini/answer/13275745' && url.searchParams.get('p') === 'temp_chats';
    } catch { return false; }
  });
  const text = (heading.textContent || '').normalize('NFC').replace(/’/g, "'").replace(/\s+/g, ' ');
  const noHistory = text.includes("don't appear in recent chats") && text.includes("aren't used to improve Google AI");
  return { initialTitle, supportLink, noHistory };
}
function modelTemporaryVerified() {
  const exclude = 'button, [role="menu"], [role="tooltip"], model-response, user-query';
  const exit = modelFind(['button[aria-label="Turn off temporary chat"]', 'button[aria-label="Exit temporary chat"]']);
  if (exit) return true;
  if ([...document.querySelectorAll('span.info-text')].some(node => modelVisible(node) && !node.closest(exclude)
    && (node.textContent || '').trim() === 'Temporary Chat')) return true;
  return [...document.querySelectorAll('h1, h2, [role="heading"]')].some(node => {
    if (!modelVisible(node) || node.closest(exclude)) return false;
    // Live provider mode scaffold: exact title + linked temp documentation +
    // no-history notice inside this same heading, not arbitrary body text.
    const facts = modelTemporaryHeadingFacts(node);
    return facts.initialTitle && facts.supportLink && facts.noHistory;
  });
}
// Readiness diagnostics contain only bounded structural facts, never page text.
function modelReadinessStructure() {
  const exclude = 'button, [role="menu"], [role="tooltip"], model-response, user-query';
  const shape = node => ({ tag: node.tagName.toLowerCase(),
    classes: [...node.classList].filter(name => /^[a-zA-Z0-9_-]{1,48}$/.test(name)).slice(0, 6),
    visible: modelVisible(node), excluded: !!node.closest(exclude),
    textLength: Math.min((node.textContent || '').length, 220_001),
    initialExact: (node.textContent || '').trim() === 'Just stopping by?',
    activeExact: (node.textContent || '').trim() === 'Temporary Chat' });
  const candidates = [...document.querySelectorAll('h1, h2, [role="heading"], span.info-text')].slice(0, 12);
  const nodes = candidates.map(node => ({ ...shape(node), ...modelTemporaryHeadingFacts(node),
    // These booleans diagnose nested headings; they do not grant temporary mode.
    initialContained: (node.textContent || '').includes('Just stopping by?'),
    activeContained: (node.textContent || '').includes('Temporary Chat'),
    exactDescendants: [...node.querySelectorAll('*')].slice(0, 256).filter(child =>
      ['Just stopping by?', 'Temporary Chat'].includes((child.textContent || '').trim())).slice(0, 4).map(shape) }));
  const count = selectors => {
    const found = selectors.flatMap(selector => [...document.querySelectorAll(selector)]);
    const unique = [...new Set(found)];
    return { total: Math.min(unique.length, 1_000), visible: Math.min(unique.filter(modelVisible).length, 1_000),
      enabled: Math.min(unique.filter(modelEnabled).length, 1_000) };
  };
  const result = { kind: 'provider_readiness', provider: 'gemini', nodes,
    composer: count(['[contenteditable="true"][aria-label="Enter a prompt for Gemini"]', 'rich-textarea [contenteditable="true"]', 'div.ql-editor[contenteditable="true"]']),
    toggle: count(modelTemporaryActionSelectors),
    exit: count(['button[aria-label="Turn off temporary chat"]', 'button[aria-label="Exit temporary chat"]']) };
  while (JSON.stringify(result).length > 8_192 && result.nodes.length) result.nodes.pop();
  return JSON.stringify(result);
}
function modelURLAllowed() {
  try {
    const url = new URL(document.URL);
    return url.origin === 'https://gemini.google.com' && !url.username && !url.password
      && /^\/(?:u\/[0-9]{1,3}\/)?app(?:\/[A-Za-z0-9_-]+)?\/?$/.test(url.pathname);
  } catch { return false; }
}
const allowedActions = ['inspect', 'enableTemporary', 'prepare', 'insert', 'sendReady', 'submit', 'stop', 'discoverModels', 'selectModel', 'modelDiagnostic', 'verifyModel'];
if (input.provider !== 'gemini' || window !== window.top || location.origin !== 'https://gemini.google.com'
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
// A newer native invocation can supersede a read still awaiting WebCrypto.
// This witness grants no proof/actions; it only prevents late remount writes.
const submissionReadInvocation = Object.freeze({ owner: input.ownerToken, document,
  operationID: input.operationID ?? null });
globalThis.__computaGeminiReadInvocation = submissionReadInvocation;
const submissionReadActive = () => globalThis.__computaGeminiReadInvocation === submissionReadInvocation;
const submissionReadCurrent = () => submissionReadActive()
  && globalThis.__computaModelOwner === submissionReadInvocation.owner && document === submissionReadInvocation.document;
let submissionRecoveryAttempted = false;
async function modelRecoverSubmissionOnce(record) {
  if (submissionRecoveryAttempted || !submissionReadCurrent()) return null;
  submissionRecoveryAttempted = true;
  const recovered = await modelRecoverVerifiedSubmission(record);
  return submissionReadCurrent() ? recovered : null;
}

if (globalThis.__computaModelSignal?.ownerToken !== input.ownerToken) {
  const signal = { ownerToken: input.ownerToken, observer: null };
  signal.observer = new MutationObserver(records => {
    if (!records.some(record => !websiteModelIgnoreOwnPickerMutation(record))) return;
    if (window !== window.top || location.origin !== 'https://gemini.google.com'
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
if (!Array.isArray(input.expectedUserCounts) || !input.expectedUserCounts.includes(ownedUserCount))
  return { error: 'conversation_changed', detail: 'user_count' };
const modelUserPayloadText = node => {
  const payload = modelQueryPayload(node);
  return payload.recognized ? payload.text ?? '' : node.innerText || node.textContent || '';
};
function modelExpectedSubmissionProof(sequence) {
  const proofs = input.expectedSubmissionProofs;
  if (!Array.isArray(proofs) || proofs.length > 2 || Object.keys(proofs).join(',') !== proofs.map((_, index) => String(index)).join(',')) return null;
  for (let index = 0; index < proofs.length; index++) {
    const proof = proofs[index];
    if (!proof || Array.isArray(proof) || typeof proof !== 'object' || Object.keys(proof).sort().join(',') !== 'fingerprint,sequence'
      || !Number.isInteger(proof.sequence) || proof.sequence < 1 || proof.sequence > 10_000
      || typeof proof.fingerprint !== 'string' || !/^[a-f0-9]{64}$/.test(proof.fingerprint)
      || index > 0 && proof.sequence !== proofs[index - 1].sequence + 1) return null;
  }
  return proofs.find(proof => proof.sequence === sequence) || null;
}
const normalizedBody = node => {
  const text = modelUserPayloadText(node);
  return typeof text === 'string' ? text.replace(/\r\n?/g, '\n').normalize('NFC').trim() : '';
};
const submissionOwnershipEnabled = input.submissionMarker !== undefined || input.submissionSequence !== undefined;
if (submissionOwnershipEnabled && (typeof input.submissionMarker !== 'string' || !/^[a-f0-9-]{36}$/i.test(input.submissionMarker)
  || !Number.isInteger(input.submissionSequence) || input.submissionSequence < 0 || input.submissionSequence > 10_000))
  return modelSubmissionFailure(null, 'invalid_input');
const submissionEditorActions = ['insert', 'sendReady', 'submit'];
// Stop is an owned input too: prove the latest rendered body before clicking,
// then return a freshly checked proof for native cleanup to validate.
const submissionObservedActions = ['inspect', 'prepare', 'verifyModel', 'stop', ...submissionEditorActions];

function modelSubmissionDiagnostic(record, stage) {
  // Diagnostic predicates cannot grant proof, change state, or expose values.
  // A missing/throwing diagnostic never changes the authoritative failure.
  try {
    const stages = ['invalid_input', 'begin_initial', 'begin_admission', 'begin_digest', 'claim_admission',
      'observe_state', 'observe_record', 'observe_parent', 'observe_pending', 'observe_count', 'observe_body',
      'observe_text', 'observe_digest', 'observe_final'];
    const actions = ['inspect', 'prepare', 'insert', 'sendReady', 'submit', 'verifyModel', 'stop',
      'discoverModels', 'selectModel', 'modelDiagnostic', 'enableTemporary', 'unknown'];
    const phases = ['none', 'insert_claimed', 'inserted', 'send_claimed', 'verified', 'unknown'];
    const boundedSequence = value => Number.isInteger(value) && value >= 0 && value <= 10_000 ? value : null;
    const state = globalThis.__computaGeminiSubmissionState;
    const target = record || state?.pending || state?.lastVerified || null, roots = modelUserRoots();
    const body = boundedSequence(target?.sequence) !== null && target.sequence > 0
      ? modelUserBody(roots[target.sequence - 1]) : null;
    const raw = !stage.startsWith('observe_') && typeof input.prompt === 'string'
      ? input.prompt : body && (body.innerText || body.textContent || '');
    const canonical = typeof raw === 'string' && raw.length <= 180_200 ? raw.replace(/\r\n?/g, '\n').normalize('NFC').trim() : null;
    const marker = target?.marker, markerLine = typeof marker === 'string' && /^[a-f0-9-]{36}$/i.test(marker)
      ? `Computa session marker: ${marker}` : null;
    let contextMatches = false;
    try { contextMatches = modelSubmissionContext(target, input.action === 'submit') === true; } catch { }
    return { kind: 'gemini_submission_v1', stage: stages.includes(stage) ? stage : 'observe_final',
      action: actions.includes(input.action) ? input.action : 'unknown',
      phase: target ? phases.includes(target.phase) ? target.phase : 'unknown' : 'none',
      requestedSequence: boundedSequence(input.submissionSequence), recordSequence: boundedSequence(target?.sequence),
      userCount: Math.min(roots.length, 10_000), statePresent: !!state, recordPresent: !!target, stateRevoked: state?.revoked === true,
      ownerMatches: globalThis.__computaModelOwner === input.ownerToken && (!state || state.owner === input.ownerToken)
        && (!target || target.owner === input.ownerToken),
      documentMatches: !!state && state.document === document && (!target || target.document === document),
      nonceMatches: !!target && typeof input.submissionMarker === 'string' && marker === input.submissionMarker,
      canonicalMatches: canonical !== null && typeof target?.canonical === 'string' && canonical === target.canonical,
      suffixMatches: canonical !== null && markerLine !== null && canonical.split('\n').at(-1) === markerLine
        && canonical.split(markerLine).length === 2,
      contextMatches };
  } catch { return null; }
}
function modelSubmissionBodyDiagnostic(record, body) {
  const result = { kind: 'gemini_submission_body_v1', expectedLength: 0, innerTextLength: 0, textContentLength: 0,
    expectedLines: 0, innerTextLines: 0, textContentLines: 0, innerTextMatches: false, textContentMatches: false,
    innerTextContainsExpected: false, textContentContainsExpected: false, innerTextExpectedOffset: 180_201, textContentExpectedOffset: 180_201,
    firstMismatchIndex: 0, actualCategory: 'end', expectedCategory: 'end', literalDOMAvailable: false,
    literalDOMMatches: false, literalDOMLength: 0, literalDOMUnavailableReason: 'read_failure',
    nodeCount: 0, maximumDepth: 0, paragraphCount: 0, brCount: 0, textNodeCount: 0, spanCount: 0, bodyChildElements: 0 };
  try {
    const normalize = value => typeof value === 'string' && value.length <= 180_200
      ? value.replace(/\r\n?/g, '\n').normalize('NFC').trim() : null;
    const length = value => typeof value === 'string' ? Math.min(value.length, 180_201) : 0;
    const lines = value => typeof value !== 'string' ? 0 : value.length > 180_200 ? 180_201
      : value.split(/\r\n?|\n/).length;
    const expected = record?.canonical, raw = body?.innerText, rawContent = body?.textContent;
    result.expectedLength = length(expected); result.innerTextLength = length(raw); result.textContentLength = length(rawContent);
    result.expectedLines = lines(expected); result.innerTextLines = lines(raw); result.textContentLines = lines(rawContent);
    result.bodyChildElements = Math.min(body?.childElementCount || 0, 8_193);
    const canonical = normalize(expected), actual = normalize(raw), content = normalize(rawContent);
    result.innerTextMatches = canonical !== null && actual === canonical;
    result.textContentMatches = canonical !== null && content === canonical;
    const containedOffset = value => {
      if (canonical === null || !canonical || value === null) return 180_201;
      const index = value.indexOf(canonical);
      return index >= 0 && index <= 180_200 && value.indexOf(canonical, index + 1) === -1 ? index : 180_201;
    };
    result.innerTextExpectedOffset = containedOffset(actual); result.textContentExpectedOffset = containedOffset(content);
    result.innerTextContainsExpected = result.innerTextExpectedOffset !== 180_201;
    result.textContentContainsExpected = result.textContentExpectedOffset !== 180_201;
    if (canonical !== null && actual !== null) {
      let index = 0;
      while (index < Math.min(actual.length, canonical.length) && actual[index] === canonical[index]) index++;
      result.firstMismatchIndex = Math.min(index, 180_201);
      const category = (text, position) => position >= text.length ? 'end' : text[position] === '\n' ? 'linefeed'
        : text[position] === '\r' ? 'carriage_return' : text[position] === ' ' ? 'space'
        : ['"', "'", '`'].includes(text[position]) ? 'quote' : ['[', ']'].includes(text[position]) ? 'bracket'
        : ['{', '}'].includes(text[position]) ? 'brace' : text[position] === '\\' ? 'backslash' : 'other';
      result.actualCategory = category(actual, index); result.expectedCategory = category(canonical, index);
    }
    // This fixed known-node stream is diagnostic only. Unknown or hidden
    // markup, controls and budget exhaustion cannot establish availability.
    const parts = [];
    const fail = reason => { result.literalDOMUnavailableReason = reason; throw new Error('unavailable'); };
    if (!body) fail('missing_body');
    if (canonical === null || actual === null || content === null) fail('length_budget');
    const append = text => {
      if (typeof text !== 'string') fail('read_failure');
      if (result.literalDOMLength + text.length > 180_200) { result.literalDOMLength = 180_201; fail('length_budget'); }
      parts.push(text); result.literalDOMLength += text.length;
    };
    const walk = (node, depth) => {
      result.nodeCount = Math.min(result.nodeCount + 1, 8_193);
      result.maximumDepth = Math.max(result.maximumDepth, Math.min(depth, 65));
      if (result.nodeCount > 8_192) fail('node_budget');
      if (depth > 64) fail('depth_budget');
      if (node.nodeType === 3) { result.textNodeCount++; append(node.data); return; }
      if (node.nodeType !== 1) fail('unsupported_markup');
      if (node.closest('[inert]')) fail('inert');
      const style = getComputedStyle(node);
      if (node.hidden || node.closest('[hidden], [aria-hidden="true"]') || style.display === 'none'
        || ['hidden', 'collapse'].includes(style.visibility)
        || node.tagName !== 'BR' && node.getClientRects().length === 0) fail('hidden');
      if (['BUTTON', 'INPUT', 'TEXTAREA', 'SELECT', 'OPTION', 'A', 'SUMMARY'].includes(node.tagName)
        || ['button', 'textbox', 'link', 'menuitem', 'slider', 'combobox'].includes(node.getAttribute('role'))
        || node.closest('[contenteditable="true"]')) fail('control');
      if (!['DIV', 'SPAN', 'P', 'BR'].includes(node.tagName) || node !== body && node.tagName === 'DIV'
        || node.tagName === 'P' && node !== body && node.parentElement !== body) fail('unsupported_markup');
      if (node.tagName === 'SPAN') result.spanCount++;
      if (node.tagName === 'BR') { result.brCount++; append('\n'); return; }
      if (node.tagName === 'P') { result.paragraphCount++; if (node !== body && parts.length) append('\n'); }
      for (const child of node.childNodes) walk(child, depth + 1);
    };
    walk(body, 0);
    result.literalDOMAvailable = true; result.literalDOMUnavailableReason = 'none';
    result.literalDOMMatches = normalize(parts.join('')) === canonical;
    return result;
  } catch { return result; }
}
function modelFirstFailureProjection(value) {
  // A cache is diagnostic data, including when private test state is malformed.
  // Reconstruct only fixed scalar fields; it is never an ownership input.
  try {
    const keys = ['firstFailureKind', 'stage', 'action', 'sequence', 'digestDiagnostic'];
    const stages = ['begin_digest', 'claim_admission', 'observe_record', 'observe_parent', 'observe_pending',
      'observe_count', 'observe_body', 'observe_text', 'observe_digest', 'observe_final'];
    const actions = ['inspect', 'prepare', 'insert', 'sendReady', 'submit', 'verifyModel', 'stop',
      'discoverModels', 'selectModel', 'modelDiagnostic', 'enableTemporary'];
    if (!value || Object.keys(value).length !== keys.length || keys.some(key => !Object.hasOwn(value, key))
      || value.firstFailureKind !== 'gemini_submission_first_failure_v1' || !stages.includes(value.stage)
      || !actions.includes(value.action) || !Number.isInteger(value.sequence) || value.sequence < 1 || value.sequence > 10_000) return null;
    let digestDiagnostic = null;
    if (value.digestDiagnostic !== null) {
      const digest = value.digestDiagnostic;
      const flags = ['stateSame', 'stateRevoked', 'recordRetained', 'parentRequired', 'parentIntact',
        'remountRequired', 'remountIntact', 'contextMatches', 'rootCountMatches', 'rootsSame', 'firstRootSame',
        'currentRootSame', 'rootConnected', 'bodyConnected', 'bodySame', 'payloadAvailable', 'payloadWithinLimit',
        'bodyTextUnchanged', 'bodyCanonicalMatches', 'priorIntact', 'digestMatches'];
      if (value.stage !== 'observe_digest' || !digest || Object.keys(digest).length !== flags.length + 2
        || digest.kind !== 'gemini_submission_digest_v1' || !Number.isInteger(digest.projectedLength)
        || digest.projectedLength < 0 || digest.projectedLength > 180_201
        || flags.some(key => typeof digest[key] !== 'boolean')
        || !digest.payloadAvailable && digest.projectedLength !== 0
        || digest.payloadWithinLimit !== (digest.payloadAvailable && digest.projectedLength <= 180_200)
        || !digest.payloadWithinLimit && (digest.bodyTextUnchanged || digest.bodyCanonicalMatches)
        || !digest.parentRequired && !digest.parentIntact || !digest.remountRequired && !digest.remountIntact) return null;
      digestDiagnostic = Object.freeze({ kind: digest.kind, projectedLength: digest.projectedLength,
        ...Object.fromEntries(flags.map(key => [key, digest[key]])) });
    }
    return Object.freeze({ firstFailureKind: value.firstFailureKind, stage: value.stage,
      action: value.action, sequence: value.sequence, digestDiagnostic });
  } catch { return null; }
}
function modelRetainedFirstFailure(state, record = null, stage = null, digestDiagnostic = null) {
  try {
    if (!state || globalThis.__computaGeminiSubmissionState !== state || state.document !== document
      || state.owner !== input.ownerToken || globalThis.__computaModelOwner !== input.ownerToken) return null;
    let cache = globalThis.__computaGeminiSubmissionFailures;
    if (cache === undefined && record && !state.revoked) {
      cache = new WeakMap(); globalThis.__computaGeminiSubmissionFailures = cache;
    }
    if (!(cache instanceof WeakMap)) return null;
    const bound = target => target && (state.pending === target || state.lastVerified === target)
      && target.document === document && target.owner === input.ownerToken
      && target.sequence === input.submissionSequence && target.marker === input.submissionMarker
      && typeof target.canonical === 'string' && typeof target.fingerprint === 'string';
    if (!cache.has(state) && record && !state.revoked && bound(record)) {
      const bundle = modelFirstFailureProjection({ firstFailureKind: 'gemini_submission_first_failure_v1',
        stage, action: input.action, sequence: record.sequence, digestDiagnostic });
      if (bundle) cache.set(state, Object.freeze({ state, record, document, owner: input.ownerToken,
        sequence: record.sequence, marker: record.marker, canonical: record.canonical, fingerprint: record.fingerprint, bundle }));
    }
    const saved = cache.get(state);
    if (!saved || saved.state !== state || saved.document !== document || saved.owner !== input.ownerToken || !bound(saved.record)
      || record && saved.record !== record || saved.sequence !== saved.record.sequence || saved.marker !== saved.record.marker
      || saved.canonical !== saved.record.canonical || saved.fingerprint !== saved.record.fingerprint) return null;
    return modelFirstFailureProjection(saved.bundle);
  } catch { return null; }
}
function modelSubmissionFailure(record = null, stage = 'observe_final', body = null, digestDiagnostic = null) {
  // A superseded read must not poison the newer invocation's private state.
  if (!submissionReadActive()) return { error: 'conversation_changed', detail: 'submission_message' };
  const state = globalThis.__computaGeminiSubmissionState;
  const firstFailure = modelRetainedFirstFailure(state, record, stage, digestDiagnostic);
  if (record && state && (state.pending === record || state.lastVerified === record)) state.revoked = true;
  const error = { error: 'conversation_changed', detail: 'submission_message' };
  const diagnostic = modelSubmissionDiagnostic(record, stage);
  const bodyDiagnostic = stage === 'observe_text' && body ? modelSubmissionBodyDiagnostic(record, body) : null;
  let structure = null;
  if (stage === 'observe_text' && body) {
    try { structure = modelFirstUserStructure('submission_text', false, { body, record }); } catch { }
  }
  return { ...error, ...(diagnostic ? { submissionDiagnostic: diagnostic } : {}),
    ...(firstFailure ? { submissionFirstFailure: firstFailure } : {}),
    ...(bodyDiagnostic ? { submissionBodyDiagnostic: bodyDiagnostic } : {}),
    ...(structure ? { debugSubmissionStructure: structure } : {}) };
}
function modelSubmissionContext(record = null, allowSubmitted = false) {
  return window === window.top && location.origin === 'https://gemini.google.com' && modelURLAllowed()
    && document.URL === input.expectedURL && globalThis.__computaModelOwner === input.ownerToken
    && modelTemporaryVerified() && (!record || record.document === document && record.owner === input.ownerToken)
    && (!firstSnapshot || snapshotUnchanged(allowSubmitted));
}
function modelPreviousSubmissionIntact(sequence) {
  if (sequence === 0) return modelUserRoots().length === 0;
  const state = globalThis.__computaGeminiSubmissionState, record = state?.lastVerified, roots = modelUserRoots();
  return !!record && !state.revoked && record.sequence === sequence && record.phase === 'verified'
    && modelSubmissionContext(record) && roots.length === sequence && roots[sequence - 1] === record.root
    && record.body.isConnected && modelUserBody(record.root) === record.body && normalizedBody(record.body) === record.canonical;
}
function modelSubmissionNodesDiagnostic(record, root, body, raw, cause) {
  try {
    return { kind: 'gemini_submission_nodes_v1', cause,
      rootSame: !!root && record.root === root, bodySame: !!body && record.body === body,
      oldRootConnected: !!record.root?.isConnected, oldBodyConnected: !!record.body?.isConnected,
      currentRootConnected: !!root?.isConnected, currentBodyConnected: !!body?.isConnected,
      remountCertificatePresent: !!record.remount,
      projectedCanonicalMatches: !!body && typeof raw === 'string' && raw.length <= 180_200
        && normalizedBody(body) === record.canonical };
  } catch { return null; }
}
function modelSubmissionDigestDiagnostic(state, record, pendingParent, parentValid, remount, remountAllowed,
  roots, current, root, body, text, fingerprint, priorIntact) {
  // Capture only finite post-decision facts, before failure revokes the record.
  // These reads cannot replace the authoritative predicate or grant a proof.
  try {
    const raw = modelUserPayloadText(body);
    const withinLimit = typeof raw === 'string' && raw.length <= 180_200;
    const canonical = withinLimit ? raw.replace(/\r\n?/g, '\n').normalize('NFC').trim() : null;
    return { kind: 'gemini_submission_digest_v1',
      stateSame: globalThis.__computaGeminiSubmissionState === state, stateRevoked: state.revoked === true,
      recordRetained: state.pending === record || state.lastVerified === record,
      parentRequired: parentValid, parentIntact: !parentValid || state.pending === pendingParent
        && pendingParent.phase === 'send_claimed' && pendingParent.sequence === input.submissionSequence
        && pendingParent.marker === input.submissionMarker,
      remountRequired: remountAllowed, remountIntact: !remountAllowed || record.remount === remount,
      contextMatches: modelSubmissionContext(record, input.action === 'submit') === true,
      rootCountMatches: current.length === record.sequence,
      rootsSame: current.length === roots.length && current.every((node, index) => node === roots[index]),
      firstRootSame: current[0] === roots[0], currentRootSame: current[record.sequence - 1] === root,
      rootConnected: root.isConnected === true, bodyConnected: body.isConnected === true,
      bodySame: modelUserBody(root) === body,
      payloadAvailable: typeof raw === 'string', payloadWithinLimit: withinLimit,
      projectedLength: typeof raw === 'string' ? Math.min(raw.length, 180_201) : 0,
      bodyTextUnchanged: canonical !== null && canonical === text,
      bodyCanonicalMatches: canonical !== null && canonical === record.canonical,
      priorIntact: priorIntact() === true, digestMatches: fingerprint === record.fingerprint };
  } catch { return null; }
}
async function modelRecoverVerifiedSubmission(record) {
  // Only one persisted verified record participates. The native pair is an
  // expected-byte pin, never a source of message text or an unsent draft.
  const state = globalThis.__computaGeminiSubmissionState, proof = modelExpectedSubmissionProof(record.sequence);
  const roots = modelUserRoots(), root = roots[record.sequence - 1], body = root && modelUserBody(root);
  const parent = state?.pending, certificate = record.remount;
  const parentCanonical = parent?.canonical ?? null, parentFingerprint = parent?.fingerprint ?? null;
  if (!submissionReadCurrent() || !['inspect', 'verifyModel'].includes(input.action) || !state || state.revoked || state.lastVerified !== record
    || record.phase !== 'verified' || record.document !== document || record.owner !== input.ownerToken
    || proof?.fingerprint !== record.fingerprint || input.allowFirstUserBinding !== false
    || input.expectedFirstUserFingerprint !== firstUserFingerprint
    || globalThis.__computaModelFirstProof?.fingerprint !== firstUserFingerprint
    || globalThis.__computaModelFirstProof?.marker !== input.expectedFirstUserMarker
    || !firstSnapshot || !modelSubmissionContext(record) || !record.root || !record.body
    || record.root.isConnected || record.body.isConnected || !root || !body || root === record.root || body === record.body
    || roots.length < record.sequence || roots.length > record.sequence + 1
    || parent && (parent.sequence !== record.sequence + 1 || parent.sequence !== input.submissionSequence
      || parent.marker !== input.submissionMarker || parent.phase !== 'send_claimed')
    || !parent && (roots.length !== record.sequence || input.submissionSequence !== record.sequence || input.submissionMarker !== record.marker)) return null;
  if (certificate && (certificate.kind !== 'submission' || input.action !== 'inspect'
    || certificate.sequence !== record.sequence || certificate.fingerprint !== proof.fingerprint
    || certificate.previousRoot !== record.root || certificate.previousBody !== record.body
    || certificate.root !== root || certificate.body !== body || certificate.pendingParent !== parent
    || certificate.parentCanonical !== parentCanonical || certificate.parentFingerprint !== parentFingerprint
    || !Array.isArray(certificate.roots) || certificate.roots.length > roots.length
    || certificate.roots.some((node, index) => roots[index] !== node)
    || roots.length > certificate.roots.length && !(parent && roots.length === certificate.roots.length + 1))) return null;
  const oldRoot = record.root, oldBody = record.body, canonical = record.canonical, marker = record.marker;
  const read = () => {
    const payload = modelQueryPayload(body, { record, root, body });
    const text = payload.recognized ? payload.text : body.innerText || body.textContent || '';
    return typeof text === 'string' && text.length <= 180_200 ? text.replace(/\r\n?/g, '\n').normalize('NFC').trim() : null;
  };
  const text = read(), markerLine = `Computa session marker: ${marker}`;
  if (text !== canonical || text.split('\n').at(-1) !== markerLine || text.split(markerLine).length !== 2) return null;
  const digest = await crypto.subtle.digest('SHA-256', new TextEncoder().encode(text));
  const fingerprint = [...new Uint8Array(digest)].map(byte => byte.toString(16).padStart(2, '0')).join('');
  const current = modelUserRoots();
  const sameRoots = current.length === roots.length && roots.every((node, index) => current[index] === node);
  const append = !sameRoots && parent && current.length === roots.length + 1 && roots.length === record.sequence
    && roots.every((node, index) => current[index] === node)
    && websiteModelAcknowledgedUserAppend(input, roots.length, current.length,
      { snapshotIntact: snapshotUnchanged(true), fingerprint: firstUserFingerprint, identity: firstUserIdentity }, modelTemporaryVerified());
  if (!submissionReadCurrent() || !sameRoots && !append || globalThis.__computaGeminiSubmissionState !== state || state.revoked
    || state.lastVerified !== record || state.pending !== parent || record.phase !== 'verified'
    || parent && (parent.phase !== 'send_claimed' || parent.sequence !== record.sequence + 1
      || parent.sequence !== input.submissionSequence || parent.marker !== input.submissionMarker
      || parent.canonical !== parentCanonical || parent.fingerprint !== parentFingerprint)
    || record.root !== oldRoot || record.body !== oldBody || oldRoot.isConnected || oldBody.isConnected
    || record.canonical !== canonical || record.marker !== marker || record.fingerprint !== proof.fingerprint
    || record.remount !== certificate || modelExpectedSubmissionProof(record.sequence)?.fingerprint !== proof.fingerprint
    || !root.isConnected || !body.isConnected || current[record.sequence - 1] !== root || modelUserBody(root) !== body
    || read() !== text || fingerprint !== proof.fingerprint || !modelSubmissionContext(record, !!append)) return null;
  if (certificate) {
    // A fresh inspect is the only consumer. Continue normal current/pending
    // proof checks afterwards; no answer or new-round proof is supplied here.
    record.root = root; record.body = body; record.remount = null;
    return append || {};
  }
  record.remount = { kind: 'submission', sequence: record.sequence, fingerprint,
    previousRoot: oldRoot, previousBody: oldBody, root, body, roots: current, pendingParent: parent, parentCanonical, parentFingerprint };
  return { error: 'submission_observation_replaced', detail: 'readonly_model_observation',
    replacementSubmissionProof: { sequence: record.sequence, fingerprint } };
}
async function modelObserveSubmission(sequence, allowPending = false, pendingParent = null) {
  if (!submissionReadActive()) return { error: 'conversation_changed', detail: 'submission_message' };
  const state = globalThis.__computaGeminiSubmissionState;
  if (sequence === 0) return modelUserRoots().length === 0 ? {} : modelSubmissionFailure(null, 'observe_count');
  if (!state || state.revoked || state.document !== document || state.owner !== input.ownerToken) return modelSubmissionFailure(null, 'observe_state');
  const bound = state.lastVerified;
  if (bound?.phase === 'verified' && input.expectedSubmissionProofs !== undefined && ['inspect', 'verifyModel'].includes(input.action)
    && (bound.remount?.kind === 'submission' || !bound.root.isConnected && !bound.body.isConnected)) {
    const recovered = await modelRecoverSubmissionOnce(bound);
    if (!submissionReadActive()) return { error: 'conversation_changed', detail: 'submission_message' };
    if (recovered?.error) return recovered;
  }
  const record = state.lastVerified?.sequence === sequence ? state.lastVerified : state.pending?.sequence === sequence ? state.pending : null;
  if (!record || !['send_claimed', 'verified'].includes(record.phase)) return modelSubmissionFailure(record, 'observe_record');
  const parentValid = !!pendingParent && state.pending === pendingParent && pendingParent.phase === 'send_claimed'
    && pendingParent.sequence === sequence + 1 && pendingParent.sequence === input.submissionSequence
    && pendingParent.marker === input.submissionMarker && state.lastVerified === record && record.phase === 'verified';
  if (pendingParent && !parentValid) return modelSubmissionFailure(record, 'observe_parent');
  if (!submissionEditorActions.includes(input.action) && input.submissionMarker !== record.marker && !parentValid)
    return modelSubmissionFailure(record, 'observe_parent');
  const roots = modelUserRoots();
  if (allowPending && record.phase === 'send_claimed' && roots.length === sequence - 1
    && modelSubmissionContext(record, input.action === 'submit')) {
    // No proof for the unrendered round. Recheck only the previous whole body
    // so native can retain its already-confirmed count during this pending read.
    const previous = sequence > 1 ? await modelObserveSubmission(sequence - 1, false, record) : {};
    return previous.error ? previous : { ...previous, pending: true };
  }
  if (roots.length !== sequence || !modelSubmissionContext(record, input.action === 'submit')) return modelSubmissionFailure(record, 'observe_count');
  const root = roots[sequence - 1], body = modelUserBody(root);
  const raw = body && modelUserPayloadText(body);
  const remount = record.remount;
  const remountAllowed = sequence === 1 && input.action === 'inspect' && input.allowFirstUserBinding === false
    && remount?.kind !== 'submission'
    && (input.expectedSubmissionProofs === undefined || modelExpectedSubmissionProof(sequence)?.fingerprint === record.fingerprint)
    && remount?.root === root && remount.body === body && remount.previousRoot === record.root
    && remount.previousBody === record.body && !record.root.isConnected && !record.body.isConnected
    && input.expectedFirstUserFingerprint === record.fingerprint
    && globalThis.__computaModelFirstProof?.fingerprint === record.fingerprint
    && globalThis.__computaModelFirstProof?.marker === record.marker;
  const bodyCause = !body ? 'body_missing' : typeof raw !== 'string' ? 'payload_type' : raw.length > 180_200 ? 'payload_limit'
    : record.root && (record.root !== root || record.body !== body) && !remountAllowed
      || sequence > 1 && (root === roots[0] || body === modelUserBody(roots[0])) ? 'physical_replaced' : null;
  if (bodyCause) {
    // A first root can be replaced after the preceding invocation returned.
    // Use its persisted OLD physical snapshot to obtain the existing discard
    // receipt; only the next fresh inspect may consume that certificate.
    if (bodyCause === 'physical_replaced' && sequence === 1 && input.expectedSubmissionProofs === undefined && ['inspect', 'verifyModel'].includes(input.action)
      && state.lastVerified === record && state.pending === null && record.phase === 'verified' && !record.remount
      && record.root && record.body && !record.root.isConnected && !record.body.isConnected
      && firstSnapshot?.root === root && firstSnapshot.body === body && snapshotUnchanged()
      && firstUserFingerprint === record.fingerprint && input.expectedFirstUserFingerprint === record.fingerprint
      && globalThis.__computaModelFirstProof?.fingerprint === record.fingerprint
      && globalThis.__computaModelFirstProof?.marker === record.marker) {
      const discarded = await modelFirstUserReplacementObservation({ root: record.root, body: record.body,
        text: record.canonical, identity: firstUserIdentity });
      if (discarded) return discarded;
    }
    const submissionNodesDiagnostic = modelSubmissionNodesDiagnostic(record, root, body, raw, bodyCause);
    return { ...modelSubmissionFailure(record, 'observe_body'),
      ...(submissionNodesDiagnostic ? { submissionNodesDiagnostic } : {}) };
  }
  const text = normalizedBody(body), markerLine = `Computa session marker: ${record.marker}`;
  if (text !== record.canonical || text.split('\n').at(-1) !== markerLine || text.split(markerLine).length !== 2)
    return modelSubmissionFailure(record, 'observe_text', body);
  const previous = state.lastVerified;
  const priorIntact = () => !previous || previous === record || previous.sequence !== sequence - 1
    || roots[previous.sequence - 1] === previous.root && previous.body.isConnected
      && modelUserBody(previous.root) === previous.body && normalizedBody(previous.body) === previous.canonical;
  if (!priorIntact()) return modelSubmissionFailure(record, 'observe_pending');
  const digest = await crypto.subtle.digest('SHA-256', new TextEncoder().encode(text));
  const fingerprint = [...new Uint8Array(digest)].map(byte => byte.toString(16).padStart(2, '0')).join('');
  const current = modelUserRoots();
  if (parentValid && current.length === sequence + 1) {
    const append = websiteModelAcknowledgedUserAppend(input, ownedUserCount, current.length,
      firstSnapshot ? { snapshotIntact: snapshotUnchanged(true), fingerprint: firstUserFingerprint, identity: firstUserIdentity } : null,
      modelTemporaryVerified());
    return append || (firstSnapshot && !snapshotUnchanged(true) ? modelFirstUserFailure('snapshot_before_action') : modelSubmissionFailure(record, 'observe_pending'));
  }
  if (globalThis.__computaGeminiSubmissionState !== state || state.revoked
    || state.pending !== record && state.lastVerified !== record
    || parentValid && (state.pending !== pendingParent || pendingParent.phase !== 'send_claimed'
      || pendingParent.sequence !== input.submissionSequence || pendingParent.marker !== input.submissionMarker)
    || remountAllowed && record.remount !== remount
    || !modelSubmissionContext(record, input.action === 'submit')
    || current.length !== sequence || current.some((node, index) => node !== roots[index])
    || !root.isConnected || !body.isConnected || modelUserBody(root) !== body || normalizedBody(body) !== text
    || !priorIntact() || fingerprint !== record.fingerprint) {
    // Already verified current queries can remount while SHA-256 yields.
    // Discard only after the existing helper proves the entire replacement;
    // the native single fresh-inspect budget still owns any later rebinding.
    const firstRemountCurrent = () => sequence === 1 && ['inspect', 'verifyModel'].includes(input.action)
      && !submissionRecoveryAttempted && submissionReadCurrent() && input.allowFirstUserBinding === false
      && globalThis.__computaGeminiSubmissionState === state && !state.revoked
      && state.lastVerified === record && state.pending === null && !pendingParent
      && record.sequence === 1 && record.phase === 'verified' && record.document === document && record.owner === input.ownerToken
      && record.root === root && record.body === body && record.remount === null
      && firstSnapshot?.root === root && firstSnapshot.body === body && firstSnapshot.text === text
      && !root.isConnected && !body.isConnected && modelUserRoots().length === 1 && modelUserRoots()[0] !== root
      && record.canonical === text && record.marker === input.submissionMarker && record.marker === input.expectedFirstUserMarker
      && fingerprint === record.fingerprint && modelExpectedSubmissionProof(1)?.fingerprint === fingerprint
      && input.expectedFirstUserFingerprint === fingerprint && firstUserFingerprint === fingerprint;
    if (firstRemountCurrent()) {
      // The old first snapshot is necessarily detached, so its context check
      // cannot pass. The existing helper proves owner/route/mode and all new
      // bytes instead; the guard also prevents a crossed await certifying state.
      const discarded = await modelFirstUserReplacementObservation(firstSnapshot, firstRemountCurrent);
      if (discarded) return discarded;
    }
    if (sequence > 1 && !submissionRecoveryAttempted && submissionReadCurrent()
      && globalThis.__computaGeminiSubmissionState === state && !state.revoked
      && state.lastVerified === record && state.pending === null && !pendingParent
      && record.phase === 'verified' && record.root === root && record.body === body && record.remount === null
      && !root.isConnected && !body.isConnected && current.length === sequence
      && current[sequence - 1] !== root && current.every((node, index) => index === sequence - 1 || node === roots[index])
      && modelSubmissionContext(record) && priorIntact() && fingerprint === record.fingerprint) {
      const recovered = await modelRecoverSubmissionOnce(record);
      if (recovered?.error === 'submission_observation_replaced') return recovered;
    }
    if (!submissionReadActive()) return { error: 'conversation_changed', detail: 'submission_message' };
    const diagnostic = modelSubmissionDigestDiagnostic(state, record, pendingParent, parentValid, remount, remountAllowed,
      roots, current, root, body, text, fingerprint, priorIntact);
    return { ...modelSubmissionFailure(record, 'observe_digest', null, diagnostic),
      ...(diagnostic ? { submissionDigestDiagnostic: diagnostic } : {}) };
  }
  record.root = root; record.body = body; record.phase = 'verified'; record.remount = null;
  state.lastVerified = record; if (state.pending === record) state.pending = null;
  return { submissionProof: { sequence, fingerprint } };
}
async function modelBeginSubmission(prompt, composer) {
  if (!submissionOwnershipEnabled) return {};
  const sequence = input.submissionSequence, marker = input.submissionMarker;
  const canonical = prompt.replace(/\r\n?/g, '\n').normalize('NFC').trim(), markerLine = `Computa session marker: ${marker}`;
  let state = globalThis.__computaGeminiSubmissionState;
  if (!state) {
    if (sequence !== 1 || ownedUserCount !== 0) return modelSubmissionFailure(null, 'begin_initial');
    state = { document, owner: input.ownerToken, lastVerified: null, pending: null, markers: new Set(), revoked: false };
    globalThis.__computaGeminiSubmissionState = state;
  }
  if (state.revoked || state.document !== document || state.owner !== input.ownerToken || state.pending
    || sequence !== (state.lastVerified?.sequence || 0) + 1 || ownedUserCount !== sequence - 1
    || state.markers.has(marker) || sequence === 1 && marker !== input.expectedFirstUserMarker
    || sequence > 1 && marker === input.expectedFirstUserMarker || canonical.split('\n').at(-1) !== markerLine
    || canonical.split(markerLine).length !== 2 || !canonical.endsWith(`\n\n${markerLine}`)
    || !modelSubmissionContext()) return modelSubmissionFailure(null, 'begin_admission');
  const record = { sequence, marker, canonical, document, owner: input.ownerToken, phase: 'insert_claimed', fingerprint: null, root: null, body: null };
  state.pending = record; state.markers.add(marker);
  const roots = modelUserRoots();
  const digest = await crypto.subtle.digest('SHA-256', new TextEncoder().encode(canonical));
  const current = modelUserRoots(), value = composer instanceof HTMLTextAreaElement ? composer.value : composer.innerText;
  if (globalThis.__computaGeminiSubmissionState !== state || state.pending !== record || state.revoked
    || !modelSubmissionContext(record) || current.length !== sequence - 1 || current.some((node, index) => node !== roots[index])
    || !modelEnabled(composer) || value?.trim() || !modelPreviousSubmissionIntact(sequence - 1)) return modelSubmissionFailure(record, 'begin_digest');
  record.fingerprint = [...new Uint8Array(digest)].map(byte => byte.toString(16).padStart(2, '0')).join('');
  return {};
}
function modelClaimSubmission(prompt) {
  if (!submissionOwnershipEnabled) return {};
  const state = globalThis.__computaGeminiSubmissionState, record = state?.pending;
  if (!state || state.revoked || !record || record.phase !== 'inserted'
    || record.sequence !== input.submissionSequence || record.marker !== input.submissionMarker
    || record.canonical !== prompt.replace(/\r\n?/g, '\n').normalize('NFC').trim()
    || ownedUserCount !== record.sequence - 1 || !modelSubmissionContext(record)
    || !modelPreviousSubmissionIntact(record.sequence - 1)) return modelSubmissionFailure(record, 'claim_admission');
  record.phase = 'send_claimed'; return {};
}
async function modelSubmissionResult(observed) {
  if (!submissionOwnershipEnabled || observed.error) return observed;
  const capability = { submissionOwnershipCapability: 'per_submission_ownership_v1' };
  if (!submissionObservedActions.includes(input.action)) return { ...observed, ...capability };
  // The claimed click acknowledges dispatch only. Rendering can append or
  // remount messages after it; a fresh read must prove every submitted body.
  // Never hash, rebind or revoke a body from the post-Send mutation result.
  if (input.action === 'submit' && observed.submitted === true)
    return { ...observed, ...capability, submissionPending: true, text: '', answerComplete: false };
  const sequence = input.submissionSequence - (['insert', 'sendReady'].includes(input.action) ? 1 : 0);
  const proof = await modelObserveSubmission(sequence, ['inspect', 'verifyModel', 'submit'].includes(input.action));
  if (proof.error) return proof;
  if (input.action === 'stop' && !submissionReadCurrent()) return { error: 'conversation_changed', detail: 'submission_message' };
  return { ...observed, ...capability, ...(proof.submissionProof ? { submissionProof: proof.submissionProof } : {}),
    ...(proof.pending ? { submissionPending: true } : {}),
    ...(proof.pending && ['inspect', 'verifyModel'].includes(input.action) ? { text: '', answerComplete: false, pending: true } : {}) };
}
function modelFirstUserStructure(reason, allowSubmittedUser = false, submission = null) {
  const roots = modelUserRoots();
  const bodyScoped = reason === 'submission_text' && submission?.body && submission?.record;
  const body = bodyScoped ? submission.body : roots[0] && modelUserBody(roots[0]);
  const root = bodyScoped ? body.closest('user-query') : roots[0];
  const queryPayload = body ? modelQueryPayload(body) : null;
  const selectedBodyScope = bodyScoped || queryPayload?.recognized === true;
  const rendered = body ? normalizedBody(body) : '', lines = rendered.split('\n');
  const marker = bodyScoped ? submission.record.marker : input.expectedFirstUserMarker;
  const markerLine = typeof marker === 'string' && /^[a-f0-9-]{36}$/i.test(marker) ? `Computa session marker: ${marker}` : null;
  const utilities = ['block', 'flex', 'inline-flex', 'relative', 'truncate', 'whitespace-pre-wrap', 'whitespace-normal',
    'break-words', 'overflow-hidden', 'overflow-auto', 'hidden', 'text-sm', 'items-center', 'min-w-0', 'w-full'];
  const shape = node => ({ tag: node && /^[a-zA-Z][a-zA-Z0-9-]{0,31}$/.test(node.tagName) ? node.tagName.toLowerCase() : 'none',
    classes: node ? [...node.classList].filter(name => /^[a-zA-Z0-9_-]{1,48}$/.test(name)
      && (/^(?:query-|user-query-|gds-|mat-|cdk-|ng-)/.test(name) || utilities.includes(name))
      && !rendered.includes(name) && !(globalThis.__computaModelFirstPrompt || '').includes(name)
      && !(bodyScoped ? submission.record.canonical : '').includes(name)).slice(0, 6) : [] });
  const boundedSubmissionNodeText = value => {
    if (typeof value !== 'string' || value.length > 180_200) return null;
    const text = value.replace(/\r\n?/g, '\n').normalize('NFC').trim();
    return text.length <= 180_200 ? text : null;
  };
  const scopeRoot = selectedBodyScope ? body : root;
  const descendants = [], queue = scopeRoot ? [...scopeRoot.children].filter(node => node.nodeType === 1)
    .map((node, index) => ({ node, path: [Math.min(index, 1_000)] })) : [];
  for (let index = 0; index < queue.length && descendants.length < 16; index++) {
    const { node, path } = queue[index];
    const text = bodyScoped ? boundedSubmissionNodeText(node.innerText || node.textContent || '') : normalizedBody(node);
    descendants.push({ ...shape(node), path, childElements: Math.min(node.childElementCount, 1_000),
      controls: Math.min(node.querySelectorAll('button, [role="button"]').length, 1_000),
      textLength: text === null ? 220_001 : Math.min(text.length, 220_001), markerExact: markerLine !== null && text === markerLine,
      markerContained: markerLine !== null && text !== null && text.includes(markerLine), visible: modelVisible(node),
      editable: node.getAttribute('contenteditable') === 'true',
      ...(node.classList.contains('cdk-visually-hidden') ? modelQueryHeadingFacts(node) : {}),
      ...(bodyScoped ? {
        outboundInnerTextMatches: text !== null && text === submission.record.canonical,
        outboundTextContentMatches: boundedSubmissionNodeText(node.textContent || '') === submission.record.canonical
      } : {}) });
    if (path.length < 16) [...node.children].filter(child => child.nodeType === 1).slice(0, 16)
      .forEach((child, childIndex) => queue.push({ node: child, path: [...path, childIndex] }));
  }
  const pinned = globalThis.__computaModelFirstProof;
  const diagnostic = { kind: 'first_user_structure', provider: 'gemini', reason, userCount: Math.min(roots.length, 1_000),
    root: shape(root), body: shape(body), textLength: Math.min(rendered.length, 220_001), lineCount: Math.min(lines.length, 220_001),
    markerFinalLine: markerLine !== null && lines.at(-1) === markerLine,
    markerOccurrences: Math.min(markerLine === null ? 0 : lines.filter(line => line === markerLine).length, 1_000),
    controlDescendants: Math.min(body ? body.querySelectorAll('button, [role="button"]').length : 0, 1_000),
    submitted: globalThis.__computaModelFirstSubmitted === true,
    markerMatches: bodyScoped ? input.submissionMarker === marker : globalThis.__computaModelFirstMarker === marker,
    ...(selectedBodyScope ? { descendantScope: 'selected_body' } : {}),
    ...(queryPayload?.queryTemplate ? { queryTemplate: queryPayload.queryTemplate } : {}), descendants };
  if (firstUserFingerprint !== null) {
    if (typeof pinned?.fingerprint === 'string') diagnostic.pinnedFingerprintMatch = pinned.fingerprint === firstUserFingerprint;
    if (typeof input.expectedFirstUserFingerprint === 'string') diagnostic.nativeFingerprintMatch = input.expectedFirstUserFingerprint === firstUserFingerprint;
  }
  if (firstSnapshot) diagnostic.snapshot = { rootSame: roots[0] === firstSnapshot.root,
    bodySame: !!roots[0] && modelUserBody(roots[0]) === firstSnapshot.body, bodyConnected: firstSnapshot.body.isConnected,
    textSame: normalizedBody(firstSnapshot.body) === firstSnapshot.text,
    countSame: roots.length === ownedUserCount || allowSubmittedUser && roots.length === ownedUserCount + 1,
    urlSame: document.URL === input.expectedURL, originSame: location.origin === 'https://gemini.google.com',
    ownerSame: globalThis.__computaModelOwner === input.ownerToken };
  while (JSON.stringify(diagnostic).length > 8_192 && diagnostic.descendants.length) diagnostic.descendants.pop();
  return JSON.stringify(diagnostic);
}
async function modelFirstUserReplacementObservation(snapshot, submissionGuard = null) {
  // Only the existing exact first-lineage discard proof can propose a remount.
  // It still admits no result: native must request one fresh full inspect.
  if (submissionGuard && !submissionGuard()) return null;
  const result = await websiteModelReplacementObservation(input, ownedUserCount, snapshot,
    { roots: modelUserRoots, body: modelUserBody, text: normalizedBody, identity: () => firstUserIdentity, temporary: modelTemporaryVerified });
  if (submissionGuard && !submissionGuard()) return null;
  if (result?.error === 'first_user_observation_replaced' && submissionOwnershipEnabled) {
    const state = globalThis.__computaGeminiSubmissionState, record = state?.lastVerified;
    const roots = modelUserRoots(), root = roots[0], body = root && modelUserBody(root);
    if (state && !state.revoked && record?.sequence === 1 && record.phase === 'verified'
      && record.root === snapshot.root && record.body === snapshot.body && !record.remount
      && record.fingerprint === input.expectedFirstUserFingerprint && body
      && normalizedBody(body) === record.canonical) {
      record.remount = { previousRoot: record.root, previousBody: record.body, root, body };
    }
  }
  return result;
}
function modelFirstUserFailure(reason, allowSubmittedUser = false) {
  return { error: 'conversation_changed', detail: 'first_user_message',
    debugStructure: modelFirstUserStructure(reason, allowSubmittedUser) };
}
let firstSnapshot = null, firstUserFingerprint = null, firstUserIdentity = null;
const snapshotUnchanged = (allowSubmittedUser = false) => {
  const current = modelUserRoots();
  return window === window.top && location.origin === 'https://gemini.google.com' && document.URL === input.expectedURL
    && globalThis.__computaModelOwner === input.ownerToken
    && (current.length === ownedUserCount || allowSubmittedUser && current.length === ownedUserCount + 1)
    && current[0] === firstSnapshot.root && firstSnapshot.body.isConnected
    && modelUserBody(current[0]) === firstSnapshot.body && normalizedBody(firstSnapshot.body) === firstSnapshot.text
    && true;
};
if (ownedUserCount > 0) {
  const marker = input.expectedFirstUserMarker, first = modelUserBody(ownedMessages[0]);
  if (!first) return modelFirstUserFailure('body_empty');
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

  firstSnapshot = { root: ownedMessages[0], body: first, text: rendered, identity: firstUserIdentity };
  websiteModelDiagnosticPhase('first_user_hash');
  const digest = await crypto.subtle.digest('SHA-256', new TextEncoder().encode(rendered));
  const fingerprint = [...new Uint8Array(digest)].map(byte => byte.toString(16).padStart(2, '0')).join('');
  if (!snapshotUnchanged()) {
    const current = modelUserRoots(), pinned = globalThis.__computaModelFirstProof;
    const append = websiteModelAcknowledgedUserAppend(input, ownedUserCount, current.length,
      { snapshotIntact: snapshotUnchanged(true), fingerprint, identity: firstUserIdentity }, modelTemporaryVerified());
    if (append) return append;
    // A single acknowledged continuation can appear while this read awaits SHA.
    // Discard the observation; the next inspect must recheck the complete state.
    if (input.expectedModelChoice == null && input.action === 'inspect' && input.allowFirstUserBinding === false
      && input.expectedUserCounts.length === 2 && input.expectedUserCounts[0] === ownedUserCount
      && input.expectedUserCounts[1] === ownedUserCount + 1 && current.length === ownedUserCount + 1
      && globalThis.__computaModelLastSubmissionCount === ownedUserCount
      && pinned?.marker === marker && pinned.fingerprint === fingerprint && pinned.identity === firstUserIdentity
      && input.expectedFirstUserFingerprint === fingerprint
      && window === window.top && location.origin === 'https://gemini.google.com' && document.URL === input.expectedURL
      && globalThis.__computaModelOwner === input.ownerToken && current[0] === firstSnapshot.root
      && firstSnapshot.body.isConnected && modelUserBody(current[0]) === firstSnapshot.body
      && normalizedBody(firstSnapshot.body) === firstSnapshot.text && modelTemporaryVerified())
      return { error: 'submission_observation_pending' };
    return await modelFirstUserReplacementObservation(firstSnapshot)
      || modelFirstUserFailure('snapshot_before_action');
  }
  if (!modelTemporaryVerified()) return { error: 'temporary_mode_unverified' };
  firstUserFingerprint = fingerprint;
  const pinned = globalThis.__computaModelFirstProof;
  if (pinned) {
    if (pinned.marker !== marker || pinned.fingerprint !== firstUserFingerprint
      || pinned.identity !== firstUserIdentity
      || input.expectedFirstUserFingerprint !== pinned.fingerprint
        && !(input.expectedFirstUserFingerprint == null && input.allowFirstUserBinding === true
          && input.action === 'inspect' && ownedUserCount === 1))
      return modelFirstUserFailure(pinned.fingerprint !== firstUserFingerprint ? 'pinned_fingerprint'
        : input.expectedFirstUserFingerprint !== pinned.fingerprint ? 'native_fingerprint' : 'binding_not_authorized');
  } else if (input.action !== 'inspect' || input.allowFirstUserBinding !== true || ownedUserCount !== 1
    || input.expectedFirstUserFingerprint != null)
    return modelFirstUserFailure('binding_not_authorized');
} else if (input.expectedFirstUserFingerprint != null || globalThis.__computaModelFirstProof)
  return modelFirstUserFailure('first_missing');

async function providerPageAction() {
  websiteModelDiagnosticPhase('page_action');
  if (submissionOwnershipEnabled && submissionObservedActions.includes(input.action)) {
    const sequence = input.submissionSequence - (submissionEditorActions.includes(input.action) ? 1 : 0);
    const prior = await modelObserveSubmission(sequence, ['inspect', 'verifyModel'].includes(input.action));
    if (prior.error) return prior;
    // No later await precedes Stop. A superseded digest must not authorize it.
    if (input.action === 'stop' && !submissionReadCurrent()) return { error: 'conversation_changed', detail: 'submission_message' };
  }
  const modelState = websiteModelPickerState('gemini');
  if (['discoverModels', 'selectModel', 'modelDiagnostic'].includes(input.action))
    return websiteModelPickerAction(modelState, input, ownedUserCount === 0
      && globalThis.__computaModelFirstSubmitted !== true
      && document.querySelectorAll('model-response, .model-response-text').length === 0);
  // verifyModel performs no editor or response action. Its final guard below
  // supplies the fresh selection proof; an earlier proof only opens the same
  // picker twice. Keep both guards for actions that use the observed state.
  if (!['stop', 'verifyModel'].includes(input.action) && input.expectedModelChoice != null) {
    const proof = await websiteModelReadEvidence('gemini', input.expectedModelChoice, null,
      { scope: 'action_precheck', action: input.action });
    if (proof.error) return proof;
    // Reading a freshly mounted picker yields. Before any editor mutation,
    // recheck the same native ownership and first-message snapshot again.
    const currentCount = modelUserRoots().length;
    if (window !== window.top || document.URL !== input.expectedURL || globalThis.__computaModelOwner !== input.ownerToken
      || currentCount !== ownedUserCount) return websiteModelAcknowledgedUserAppend(input, ownedUserCount, currentCount,
        firstSnapshot ? { snapshotIntact: snapshotUnchanged(true), fingerprint: firstUserFingerprint, identity: firstUserIdentity } : null,
        modelTemporaryVerified()) || { error: 'conversation_changed', detail: 'user_count' };
    if (firstSnapshot && !snapshotUnchanged()) return await modelFirstUserReplacementObservation(firstSnapshot)
      || modelFirstUserFailure('snapshot_after_model_read');
    modelState.evidence = proof.modelEvidence;
  }
  if (input.action === 'verifyModel') return { modelEvidence: modelState.evidence };

  const { action, prompt, expectedFirstUserMarker } = input;
  const composer = modelFind(['[contenteditable="true"][aria-label="Enter a prompt for Gemini"]', 'rich-textarea [contenteditable="true"]', 'div.ql-editor[contenteditable="true"]']);
  const candidates = [...document.querySelectorAll('.model-response-text, model-response .markdown')].filter(modelVisible);
  const answers = candidates.filter(node => !candidates.some(other => other !== node && other.contains(node)));
  const answer = answers.at(-1), stop = modelFind(['button[aria-label="Stop response"]', 'button[aria-label="Stop generating"]', 'button[aria-label="Stop"]', 'button.stop-button']);
  const response = answer?.closest('model-response');
  const busy = !!stop || !!response && response.getAttribute('aria-busy') === 'true';
  const interrupted = false;
  const copies = response && answers.filter(node => response === node || response.contains(node)).length === 1
    ? [...response.querySelectorAll('button[aria-label*="Good response"], button[aria-label*="Copy"], button[data-test-id="copy-button"]')] : [];
  const scopedCopies = copies.length, enabledCopies = copies.filter(modelEnabled).length;
  const answerComplete = !busy && enabledCopies > 0;
  const temporary = modelTemporaryVerified();
  const temporaryActionAvailable = !!modelTemporaryAction();
  const state = { modelEvidence: modelState.evidence, url: document.URL, temporary, temporaryActionAvailable, conversationIdentity: null, composer: !!composer,
    responseCount: answers.length, userCount: ownedUserCount, firstUserIdentity, firstUserFingerprint,
    firstUserVerified: ownedUserCount > 0, firstUserMarkerVerified: ownedUserCount > 0,
    busy, interrupted, text: modelResponseText(answer).slice(0, 220_001),
    answerComplete, completionEvidence: { codeStructure: modelResponseStructure(answer), modernMarkers: 0, logicalAnswers: answers.length,
      scopedCopies, enabledCopies, depth: -1 } };
  if (action === 'inspect') {
    const signIn = !composer && [...document.querySelectorAll('a, button')].filter(modelVisible)
      .some(node => /^(?:Log in|Sign in)(?:\s|$)/i.test(node.getAttribute('aria-label') || (node.innerText || '').trim()));
    return { ...state, signIn, debugStructure: modelReadinessStructure() };
  }
  if (action === 'enableTemporary') {
    if (temporary) return { ...state, enabled: true };
    if (ownedUserCount || answers.length || globalThis.__computaModelFirstSubmitted) return { error: 'not_fresh' };
    if (globalThis.__computaModelTemporaryRequested) return { error: 'temporary_mode_unverified' };
    const toggle = modelTemporaryAction();
    if (!toggle) return { error: 'temporary_mode_unavailable' };
    // Claim before the single click. A lost acknowledgment cannot toggle back.
    globalThis.__computaModelTemporaryRequested = true;
    toggle.click();
    return { ...state, enabled: false };
  }
  if (!temporary) return { error: 'temporary_mode_unverified', detail: 'mode_controls_unverified' };
  if (action === 'stop') {
    if (modelEnabled(stop)) stop.click();
    return { ...state, stopped: !!stop };
  }
  if (!modelEnabled(composer) || busy) return { error: 'composer_unavailable',
    detail: !composer ? 'missing_composer' : !modelEnabled(composer) ? 'inactive_composer' : 'response_busy' };
  const value = composer instanceof HTMLTextAreaElement ? composer.value : composer.innerText;
  if (action === 'prepare') {
    if (value?.trim()) return { error: 'composer_not_empty' };
    composer.focus();
    return { ...state, prepared: document.activeElement === composer || composer.contains(document.activeElement) };
  }
  if (typeof prompt !== 'string' || !prompt.trim() || prompt.length > 180_000) return { error: 'prompt_not_inserted' };
  if (action === 'insert') {
    if (value?.trim()) return { error: 'composer_not_empty' };
    const claimed = await modelBeginSubmission(prompt, composer);
    if (claimed.error) return claimed;
    if (ownedUserCount === 0) {
      if (globalThis.__computaModelFirstSubmitted || typeof expectedFirstUserMarker !== 'string'
        || !/^[a-f0-9-]{36}$/i.test(expectedFirstUserMarker)
        || !prompt.endsWith(`\n\nComputa session marker: ${expectedFirstUserMarker}`))
        return modelFirstUserFailure('first_insert');
      globalThis.__computaModelFirstPrompt = prompt;
      globalThis.__computaModelFirstPromptContext = { document, owner: input.ownerToken, marker: expectedFirstUserMarker };
    }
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
      } else if (composer.classList.contains('ql-editor')) {
        // WebKit insertText applies smart punctuation on the live Quill editor.
        // Quill owns one paragraph per line; write literal nodes instead of
        // passing the text through the browser's editing substitutions.
        const paragraphs = prompt.split('\n').map(line => {
          const paragraph = document.createElement('p');
          paragraph.appendChild(line ? document.createTextNode(line) : document.createElement('br'));
          return paragraph;
        });
        composer.replaceChildren(...paragraphs);
        range.selectNodeContents(paragraphs.at(-1)); range.collapse(false);
        selection.removeAllRanges(); selection.addRange(range);
        composer.dispatchEvent(new InputEvent('input', { bubbles: true, inputType: 'insertText', data: prompt }));
      } else if (!document.execCommand('insertText', false, prompt)) return { error: 'insert_command_rejected' };
    }
    if (submissionOwnershipEnabled) globalThis.__computaGeminiSubmissionState.pending.phase = 'inserted';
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
  const send = modelFind(['button[aria-label="Send message"]', 'button[aria-label="Send"]', 'button.send-button']);
  if (action === 'sendReady') return { ...state, sendReady: modelEnabled(send) };
  if (!modelEnabled(send)) return { error: 'send_unavailable' };
  const submission = modelClaimSubmission(prompt);
  if (submission.error) return submission;
  if (globalThis.__computaModelLastSubmissionCount !== undefined
    && ownedUserCount <= globalThis.__computaModelLastSubmissionCount)
    return { error: 'conversation_changed', detail: 'user_count' };
  if (ownedUserCount === 0) {
    if (globalThis.__computaModelFirstSubmitted || globalThis.__computaModelFirstPrompt !== prompt
      || !prompt.endsWith(`\n\nComputa session marker: ${expectedFirstUserMarker}`))
      return modelFirstUserFailure('first_submit');
    globalThis.__computaModelFirstMarker = expectedFirstUserMarker;
    globalThis.__computaModelFirstSubmitted = true;
  }
  globalThis.__computaModelLastSubmissionCount = ownedUserCount;
  send.click();
  return { submitted: true };
}
const observed = await websiteModelFinalGuard('gemini', input, await providerPageAction(), modelTemporaryVerified);
if (!submissionReadActive()) return { error: 'conversation_changed', detail: 'submission_message' };
// A rejected current-submission proof cannot become a first-lineage discard
// merely because the first body still matches its separate pin.
if (observed.error === 'conversation_changed' && observed.detail === 'submission_message') return observed;
if (observed.error === 'first_user_observation_replaced') return observed;
if (observed.error === 'submission_observation_replaced') {
  const record = globalThis.__computaGeminiSubmissionState?.lastVerified, certificate = record?.remount;
  const proof = record && modelExpectedSubmissionProof(record.sequence);
  // This certified discard already checked an exact claimed append edge.
  // Return no observation; the ordinary count guard must not turn it into a
  // different failure before native takes its single fresh full inspection.
  if (certificate?.kind === 'submission' && observed.detail === 'readonly_model_observation'
    && proof?.fingerprint === certificate.fingerprint && certificate.sequence === record.sequence
    && observed.replacementSubmissionProof?.sequence === record.sequence
    && observed.replacementSubmissionProof?.fingerprint === proof.fingerprint) return observed;
}
if (['inspect', 'verifyModel'].includes(input.action) && modelUserRoots().length !== ownedUserCount) {
  const append = websiteModelAcknowledgedUserAppend(input, ownedUserCount, modelUserRoots().length,
    firstSnapshot ? { snapshotIntact: snapshotUnchanged(true), fingerprint: firstUserFingerprint, identity: firstUserIdentity } : null,
    modelTemporaryVerified());
  if (append) return append;
  if (!firstSnapshot) return { error: 'conversation_changed', detail: 'user_count' };
}
if (firstSnapshot) {
  if (!snapshotUnchanged(input.action === 'submit')) return await modelFirstUserReplacementObservation(firstSnapshot)
    || modelFirstUserFailure('snapshot_after_action', input.action === 'submit');
  if (!modelTemporaryVerified()) return { error: 'temporary_mode_unverified' };
  if (observed.error) return observed;
  const firstBound = !globalThis.__computaModelFirstProof;
  if (!globalThis.__computaModelFirstProof) {
    if (observed.temporary !== true) return { error: 'temporary_mode_unverified' };
    globalThis.__computaModelFirstProof = { marker: input.expectedFirstUserMarker, fingerprint: firstUserFingerprint,
      identity: firstUserIdentity };
  }
  // Submit intentionally exposes its acknowledgment only, as in the native contract.
  if (input.action === 'submit') return await modelSubmissionResult(observed);
  return await modelSubmissionResult({ ...observed, firstUserVerified: true, firstUserFingerprint, firstUserMarkerVerified: true,
    ...(firstBound ? { debugStructure: modelFirstUserStructure('first_bound') } : {}) });
}
return await modelSubmissionResult({ ...observed, firstUserVerified: false, firstUserFingerprint: null });
