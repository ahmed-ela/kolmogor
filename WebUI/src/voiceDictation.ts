export interface DictationInsertionResult {
  value: string;
  caret: number;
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
