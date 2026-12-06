import type { VoiceDictationStreamEvent } from './types';

export interface DictationInsertionResult {
  value: string;
  caret: number;
}

export interface LiveDictationAnchor {
  sessionID: string;
  taskID: string;
  baseValue: string;
  start: number;
  end: number;
  lastRenderedValue: string;
  hasPartial: boolean;
  detached: boolean;
}

const NO_LEADING_SPACE_BEFORE = /[\s([{"'“‘/-]$/;
const NO_TRAILING_SPACE_AFTER = /^[\s.,!?;:)\]}"'”’/-]/;

/**
 * Inserts a dictated transcript cleanly into a composer draft at the given
 * selection range, adding single spaces only where word boundaries need them.
 */
export function insertDictationTranscript(
  current: string,
  selectionStart: number | null | undefined,
  selectionEnd: number | null | undefined,
  rawTranscript: string,
): DictationInsertionResult {
  const transcript = rawTranscript.trim();
  const length = current.length;
  const fallbackPos = length;
  const rawStart = typeof selectionStart === 'number' && Number.isFinite(selectionStart) ? selectionStart : fallbackPos;
  const rawEnd = typeof selectionEnd === 'number' && Number.isFinite(selectionEnd) ? selectionEnd : rawStart;
  const start = Math.max(0, Math.min(length, Math.min(rawStart, rawEnd)));
  const end = Math.max(0, Math.min(length, Math.max(rawStart, rawEnd)));

  if (!transcript) {
    return { value: current, caret: end };
  }

  const prefix = current.slice(0, start);
  const suffix = current.slice(end);
  const needsLeadingSpace = prefix.length > 0 && !NO_LEADING_SPACE_BEFORE.test(prefix) && !NO_TRAILING_SPACE_AFTER.test(transcript);
  const needsTrailingSpace = suffix.length > 0 && !NO_TRAILING_SPACE_AFTER.test(suffix);

  const inserted = `${needsLeadingSpace ? ' ' : ''}${transcript}${needsTrailingSpace ? ' ' : ''}`;
  const value = prefix + inserted + suffix;
  const caret = prefix.length + (needsLeadingSpace ? 1 : 0) + transcript.length;
  return { value, caret };
}

export function formatDictationElapsed(seconds: number): string {
  const clamped = Math.max(0, Math.floor(Number.isFinite(seconds) ? seconds : 0));
  const mins = Math.floor(clamped / 60);
  const secs = clamped % 60;
  return `${mins}:${secs.toString().padStart(2, '0')}`;
}

const BAR_WEIGHTS = [0.55, 0.85, 1.0, 0.82, 0.58];

export function dictationMeterHeights(level: number, phaseTick = 0): number[] {
  const clamped = Math.max(0, Math.min(1, Number.isFinite(level) ? level : 0));
  return BAR_WEIGHTS.map((weight, index) => {
    const ripple = clamped > 0.03 ? 0.86 + 0.14 * Math.sin(phaseTick * 0.9 + index * 1.35) : 1;
    const active = clamped * weight * ripple;
    return Math.round(4 + active * 12);
  });
}

export function beginLiveDictation(
  sessionID: string,
  taskID: string,
  currentDraft: string,
  selectionStart: number | null | undefined,
  selectionEnd: number | null | undefined,
): LiveDictationAnchor {
  const length = currentDraft.length;
  const rawStart = typeof selectionStart === 'number' && Number.isFinite(selectionStart) ? selectionStart : length;
  const rawEnd = typeof selectionEnd === 'number' && Number.isFinite(selectionEnd) ? selectionEnd : rawStart;
  const start = Math.max(0, Math.min(length, Math.min(rawStart, rawEnd)));
  const end = Math.max(0, Math.min(length, Math.max(rawStart, rawEnd)));
  return {
    sessionID,
    taskID,
    baseValue: currentDraft,
    start,
    end,
    lastRenderedValue: currentDraft,
    hasPartial: false,
    detached: false,
  };
}

export function applyLiveDictationPartial(
  anchor: LiveDictationAnchor | null,
  rawText: string,
): { anchor: LiveDictationAnchor; result: DictationInsertionResult } | null {
  if (!anchor || anchor.detached) return null;
  const trimmed = rawText.trim();
  if (!trimmed) return null;
  const result = insertDictationTranscript(anchor.baseValue, anchor.start, anchor.end, trimmed);
  return {
    anchor: {
      ...anchor,
      lastRenderedValue: result.value,
      hasPartial: true,
    },
    result,
  };
}

export function commitLiveDictation(
  anchor: LiveDictationAnchor | null,
  currentDraft: string,
  selectionStart: number | null | undefined,
  selectionEnd: number | null | undefined,
  deliverySessionID: string | undefined,
  rawText: string,
): DictationInsertionResult {
  if (anchor && !anchor.detached && deliverySessionID && anchor.sessionID === deliverySessionID) {
    return insertDictationTranscript(anchor.baseValue, anchor.start, anchor.end, rawText);
  }
  return insertDictationTranscript(currentDraft, selectionStart, selectionEnd, rawText);
}

export function cancelLiveDictation(
  anchor: LiveDictationAnchor | null,
): DictationInsertionResult | null {
  if (!anchor || anchor.detached || !anchor.hasPartial) return null;
  return { value: anchor.baseValue, caret: anchor.end };
}

export function detachLiveDictationIfEdited(
  anchor: LiveDictationAnchor | null,
  taskID: string,
  nextValue: string,
): LiveDictationAnchor | null {
  if (!anchor || anchor.detached || anchor.taskID !== taskID) return anchor;
  if (nextValue === anchor.lastRenderedValue) return anchor;
  return { ...anchor, detached: true };
}

type LevelListener = (level: number) => void;
const levelListeners = new Set<LevelListener>();

export function subscribeDictationLevel(listener: LevelListener): () => void {
  levelListeners.add(listener);
  return () => {
    levelListeners.delete(listener);
  };
}

export function dispatchDictationLevel(level: number): void {
  const clamped = Math.max(0, Math.min(1, Number.isFinite(level) ? level : 0));
  for (const listener of levelListeners) {
    listener(clamped);
  }
}

type StreamListener = (event: VoiceDictationStreamEvent) => void;
const streamListeners = new Set<StreamListener>();

export function subscribeDictationStream(listener: StreamListener): () => void {
  streamListeners.add(listener);
  return () => {
    streamListeners.delete(listener);
  };
}

export function dispatchDictationStream(event: VoiceDictationStreamEvent): void {
  if (!event || typeof event !== 'object') return;
  for (const listener of streamListeners) {
    listener(event);
  }
}
