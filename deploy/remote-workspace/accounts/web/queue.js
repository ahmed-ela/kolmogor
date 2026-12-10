export const MAX_QUEUE_ITEMS = 32;
export const MAX_QUEUE_ITEM_BYTES = 200_000;

function byteLength(text) {
  if (typeof text !== 'string') return 0;
  if (typeof TextEncoder !== 'undefined') return new TextEncoder().encode(text).length;
  return text.length;
}

export function normalizeQueuePromptText(raw) {
  if (typeof raw !== 'string') return null;
  const trimmed = raw.trim();
  if (!trimmed || byteLength(trimmed) > MAX_QUEUE_ITEM_BYTES) return null;
  return trimmed;
}

export function createQueueItem(rawText, { id, model = null, codexProfile, browserMode, imageIds = [], images = [] } = {}) {
  const validImageIds = Array.isArray(imageIds) ? imageIds.filter((x) => typeof x === 'string' && x.trim()) : [];
  const text = normalizeQueuePromptText(rawText) ?? (validImageIds.length > 0 ? '' : null);
  if (text === null) throw new Error('Enter a message to queue.');
  const itemId =
    typeof id === 'string' && id.trim()
      ? id.trim()
      : typeof crypto !== 'undefined' && typeof crypto.randomUUID === 'function'
        ? crypto.randomUUID()
        : 'q-' + Date.now() + '-' + Math.random().toString(16).slice(2, 10);
  return {
    id: itemId,
    text,
    status: 'queued',
    error: null,
    deliveryUncertain: false,
    model: typeof model === 'string' && model.trim() ? model.trim() : null,
    ...(codexProfile && { codexProfile, browserMode }),
    ...(validImageIds.length ? { imageIds: validImageIds } : {}),
    ...(Array.isArray(images) && images.length ? { images } : {}),
  };
}

export function appendQueueItem(items, rawText, opts = {}) {
  const list = Array.isArray(items) ? items.slice() : [];
  if (list.length >= MAX_QUEUE_ITEMS) {
    throw new Error('This chat already has 32 queued messages.');
  }
  list.push(createQueueItem(rawText, opts));
  return list;
}

export function editQueueItem(items, id, rawText) {
  const text = normalizeQueuePromptText(rawText);
  if (!text) throw new Error('Queued message cannot be empty.');
  let found = false;
  const next = (Array.isArray(items) ? items : []).map((item) => {
    if (item.id !== id) return item;
    found = true;
    const clearFailure = item.status === 'failed' && item.deliveryUncertain === false;
    return {
      ...item,
      text,
      ...(clearFailure ? { status: 'queued', error: null, deliveryUncertain: false } : {}),
    };
  });
  return found ? next : null;
}

export function moveQueueItem(items, id, direction) {
  const list = Array.isArray(items) ? items.slice() : [];
  const idx = list.findIndex((item) => item.id === id);
  const target = idx + direction;
  if (idx < 0 || target < 0 || target >= list.length) return null;
  const [moved] = list.splice(idx, 1);
  list.splice(target, 0, moved);
  return list;
}

export function removeQueueItem(items, id) {
  const list = Array.isArray(items) ? items : [];
  const next = list.filter((item) => item.id !== id);
  return next.length === list.length ? null : next;
}

export function queueItemStatusLabel(item) {
  if (item.source === 'server-queue') return 'Queued on server';
  if (item.status === 'failed') {
    return item.deliveryUncertain ? 'Delivery uncertain' : 'Failed';
  }
  return 'Queued';
}

export function queueBannerMessage({ items = [], paused = false, serverQueue = [], queueHeld = false, working = false, workingSource = null } = {}) {
  const hasUncertain = items.some((item) => item.status === 'failed' && item.deliveryUncertain);
  const hasFailed = items.some((item) => item.status === 'failed');
  if (queueHeld) {
    return 'Server queue is paused after an interruption. Review and resume when ready.';
  }
  if (hasUncertain) {
    return 'Delivery is uncertain and may already have happened. Review before sending again.';
  }
  if (hasFailed) {
    return 'A queued message failed to send. Edit, send one message, or resume the queue.';
  }
  if (paused && items.length > 0) {
    return working
      ? 'Queue is paused while the current reply finishes.'
      : 'Queue is paused. Tap Start queued or Send on a message to run it.';
  }
  if (working && (items.length > 0 || serverQueue.length > 0)) {
    return 'Follow-ups will run automatically when this reply finishes.';
  }
  return '';
}

export function sanitizeSyncedQueueForWire(items) {
  return (Array.isArray(items) ? items : []).map((item) => ({
    id: item.id,
    text: item.text ?? '',
    status: item.status === 'failed' ? 'failed' : 'queued',
    error: item.error ?? null,
    deliveryUncertain: Boolean(item.deliveryUncertain),
    ...(item.codexProfile && { codexProfile: item.codexProfile, browserMode: item.browserMode }),
    ...(item.model ? { model: item.model } : {}),
    ...(Array.isArray(item.imageIds) && item.imageIds.length ? { imageIds: item.imageIds } : {}),
  }));
}
