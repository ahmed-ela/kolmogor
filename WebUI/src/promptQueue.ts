export interface PromptKeyEvent {
  key: string;
  shiftKey: boolean;
  isComposing: boolean;
  keyCode: number;
  repeat: boolean;
  metaKey?: boolean;
  ctrlKey?: boolean;
}

export interface QueueItemIdentity {
  id: string;
}

/** Pixels per tick. The middle stays still; nearer an edge scrolls faster. */
export function queueEdgeStep(y: number, height: number): number {
  if (!(height > 0 && y >= 0 && y <= height)) return 0;
  const band = Math.min(44, height / 3);
  const depth = band - Math.min(y, height - y);
  if (depth <= 0) return 0;
  return (y < height / 2 ? -1 : 1) * Math.ceil(14 * (depth / band) ** 2);
}

/** WebKit can leave the pointer stationary between native dragover events.
 * Keep scrolling only this list; never reorder on a scroll tick. */
export function queueDragScroll(list: HTMLElement, source: HTMLElement) {
  let x = 0, y = 0, timer: number | undefined;
  const stop = () => {
    if (timer !== undefined) window.clearInterval(timer);
    timer = undefined;
  };
  const step = () => {
    if (!list.isConnected || list.hidden || source.parentElement !== list || !source.draggable) return 0;
    const rect = list.getBoundingClientRect();
    if (x < rect.left || x > rect.right) return 0;
    const delta = queueEdgeStep(y - rect.top, rect.height);
    const max = list.scrollHeight - list.clientHeight;
    return (delta < 0 && list.scrollTop > 0) || (delta > 0 && list.scrollTop < max) ? delta : 0;
  };
  return {
    stop,
    update(clientX: number, clientY: number) {
      x = clientX;
      y = clientY;
      if (!step()) { stop(); return; }
      if (timer !== undefined) return;
      timer = window.setInterval(() => {
        const delta = step();
        if (!delta) { stop(); return; }
        const previous = list.scrollTop;
        list.scrollTop += delta;
        if (list.scrollTop === previous) stop(); // Fractional zoom can round at the limit.
      }, 20);
    },
  };
}

export interface PendingPromptSubmission {
  requestID: string;
  draft: string;
  steering?: boolean;
  imageID?: string;
}

export interface PromptReceiptIdentity {
  id: string;
  accepted: boolean;
  error?: string;
}

export const maxPromptBytes = 200_000;

export function isValidPrompt(value: string): boolean {
  const prompt = value.trim();
  return prompt.length > 0 && new TextEncoder().encode(prompt).length <= maxPromptBytes;
}

export function composerPrimaryAction(isRunning: boolean, draft: string, willQueue: boolean): 'stop' | 'queue' | 'send' {
  if (isRunning && draft.length === 0) return 'stop';
  return willQueue ? 'queue' : 'send';
}

export function resolvePromptReceipt(
  currentDraft: string,
  pending: PendingPromptSubmission,
  receipts: readonly PromptReceiptIdentity[],
): { accepted: boolean; draft: string; error?: string } | null {
  const receipt = receipts.find((candidate) => candidate.id === pending.requestID);
  if (!receipt) return null;
  if (!receipt.accepted) {
    return { accepted: false, draft: currentDraft, error: receipt.error ?? (pending.steering
      ? 'The turn could not take this message. Your draft was not queued.'
      : 'Message was not accepted. Try again.') };
  }
  return {
    accepted: true,
    draft: currentDraft === pending.draft ? '' : currentDraft,
  };
}

/** Shared Enter guard for composers and queue editors. Shift+Enter remains a newline. */
export function shouldSubmitPromptKey(event: PromptKeyEvent): boolean {
  return event.key === 'Enter'
    && !event.shiftKey
    && !event.isComposing
    && event.keyCode !== 229
    && !event.repeat;
}

export function composerKeyAction(event: PromptKeyEvent, willQueue: boolean): 'submit' | 'steer' | null {
  if (!shouldSubmitPromptKey(event)) return null;
  return event.metaKey && willQueue ? 'steer' : 'submit';
}

/** Apply the native queue contract: null appends, otherwise insert before the ID. */
export function reorderQueuedPrompts<T extends QueueItemIdentity>(
  items: readonly T[],
  id: string,
  beforeID: string | null,
): T[] {
  const moving = items.find((item) => item.id === id);
  if (!moving || beforeID === id) return [...items];

  const remaining = items.filter((item) => item.id !== id);
  if (beforeID === null) return [...remaining, moving];
  const insertionIndex = remaining.findIndex((item) => item.id === beforeID);
  if (insertionIndex < 0) return [...items];
  return [
    ...remaining.slice(0, insertionIndex),
    moving,
    ...remaining.slice(insertionIndex),
  ];
}

export interface QueueMove<T extends QueueItemIdentity> {
  items: T[];
  beforeID: string | null;
}

/** Resolve an accessible one-step move into the native beforeID representation. */
export function moveQueuedPrompt<T extends QueueItemIdentity>(
  items: readonly T[],
  id: string,
  direction: -1 | 1,
): QueueMove<T> | null {
  const index = items.findIndex((item) => item.id === id);
  const destination = index + direction;
  if (index < 0 || destination < 0 || destination >= items.length) return null;

  const reordered = [...items];
  const [moving] = reordered.splice(index, 1);
  reordered.splice(destination, 0, moving);
  return {
    items: reordered,
    beforeID: reordered[destination + 1]?.id ?? null,
  };
}

/** Convert a pointer drop before/after a row into the same native beforeID contract. */
export function dropQueuedPrompt<T extends QueueItemIdentity>(
  items: readonly T[],
  id: string,
  targetID: string,
  afterTarget: boolean,
): QueueMove<T> | null {
  if (id === targetID || !items.some((item) => item.id === id)) return null;
  const remaining = items.filter((item) => item.id !== id);
  const targetIndex = remaining.findIndex((item) => item.id === targetID);
  if (targetIndex < 0) return null;
  const beforeID = afterTarget ? remaining[targetIndex + 1]?.id ?? null : targetID;
  return { items: reorderQueuedPrompts(items, id, beforeID), beforeID };
}
