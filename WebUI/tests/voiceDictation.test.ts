import { describe, expect, test } from 'bun:test';
import {
  applyLiveDictationPartial,
  beginLiveDictation,
  cancelLiveDictation,
  commitLiveDictation,
  detachLiveDictationIfEdited,
  dictationMeterHeights,
  formatDictationElapsed,
  insertDictationTranscript,
} from '../src/voiceDictation';

describe('insertDictationTranscript', () => {
  test('inserts into an empty draft without stray spaces', () => {
    expect(insertDictationTranscript('', 0, 0, '  Hello world.  ')).toEqual({
      value: 'Hello world.',
      caret: 12,
    });
  });

  test('appends with a leading space when existing text has no trailing whitespace', () => {
    expect(insertDictationTranscript('Check the build', null, null, 'and deploy it.')).toEqual({
      value: 'Check the build and deploy it.',
      caret: 30,
    });
  });

  test('preserves existing trailing whitespace without doubling spaces', () => {
    expect(insertDictationTranscript('Check the build ', 16, 16, 'right now')).toEqual({
      value: 'Check the build right now',
      caret: 25,
    });
  });

  test('inserts cleanly in the middle of a sentence with surrounding spaces', () => {
    expect(insertDictationTranscript('Fix bug now', 4, 4, 'the dictation')).toEqual({
      value: 'Fix the dictation bug now',
      caret: 17,
    });
  });

  test('replaces selected text and avoids space before punctuation', () => {
    expect(insertDictationTranscript('Run old, please', 4, 7, 'the new script')).toEqual({
      value: 'Run the new script, please',
      caret: 18,
    });
  });

  test('does not insert space after opening parenthesis', () => {
    expect(insertDictationTranscript('Test ()', 6, 6, 'fast path')).toEqual({
      value: 'Test (fast path)',
      caret: 15,
    });
  });

  test('ignores whitespace-only transcripts', () => {
    expect(insertDictationTranscript('Hello', 2, 5, '   ')).toEqual({
      value: 'Hello',
      caret: 5,
    });
  });
});

describe('formatDictationElapsed and dictationMeterHeights', () => {
  test('formats minutes and seconds cleanly', () => {
    expect(formatDictationElapsed(0)).toBe('0:00');
    expect(formatDictationElapsed(7.9)).toBe('0:07');
    expect(formatDictationElapsed(65)).toBe('1:05');
    expect(formatDictationElapsed(-3)).toBe('0:00');
  });

  test('clamps meter bar heights within bounds', () => {
    expect(dictationMeterHeights(0)).toEqual([4, 4, 4, 4, 4]);
    const loud = dictationMeterHeights(2.5, 1);
    expect(loud).toHaveLength(5);
    expect(loud.every((h) => h >= 4 && h <= 16)).toBe(true);
    expect(loud[2]).toBeGreaterThan(loud[0]);
  });
});

describe('live dictation anchor span management', () => {
  test('streams incremental partials into the middle of an existing draft and commits without duplication', () => {
    let anchor = beginLiveDictation('sess-1', 'task-1', 'Please fix now', 10, 10);

    const step1 = applyLiveDictationPartial(anchor, 'the audio');
    expect(step1?.result).toEqual({ value: 'Please fix the audio now', caret: 20 });
    anchor = step1!.anchor;

    const step2 = applyLiveDictationPartial(anchor, 'the audio streaming bug');
    expect(step2?.result).toEqual({ value: 'Please fix the audio streaming bug now', caret: 34 });
    anchor = step2!.anchor;

    // Final commit with matching sessionID replaces only the anchored span cleanly (zero duplication).
    const final = commitLiveDictation(
      anchor,
      step2!.result.value,
      step2!.result.caret,
      step2!.result.caret,
      'sess-1',
      'the audio streaming bug,',
    );
    expect(final).toEqual({ value: 'Please fix the audio streaming bug, now', caret: 35 });
  });

  test('cancelling restores the pre-dictation draft cleanly', () => {
    let anchor = beginLiveDictation('sess-2', 'task-1', 'Keep this', 9, 9);
    const step1 = applyLiveDictationPartial(anchor, 'temporary words');
    expect(step1?.result.value).toBe('Keep this temporary words');
    anchor = step1!.anchor;

    expect(cancelLiveDictation(anchor)).toEqual({ value: 'Keep this', caret: 9 });
  });

  test('manual edits detach the live anchor so late partials and cancel never clobber user typing', () => {
    let anchor = beginLiveDictation('sess-3', 'task-1', '', 0, 0);
    const step1 = applyLiveDictationPartial(anchor, 'Hello world');
    anchor = step1!.anchor;

    // Unchanged value keeps anchor attached; user edit detaches it.
    expect(detachLiveDictationIfEdited(anchor, 'task-1', 'Hello world')?.detached).toBe(false);
    const detached = detachLiveDictationIfEdited(anchor, 'task-1', 'Hello world! Manual edit');
    expect(detached?.detached).toBe(true);
    expect(applyLiveDictationPartial(detached, 'Late partial')).toBeNull();
    expect(cancelLiveDictation(detached)).toBeNull();
  });

  test('batch fallback commit without matching sessionID still inserts at caret', () => {
    const anchor = beginLiveDictation('sess-4', 'task-1', 'Draft', 5, 5);
    const committed = commitLiveDictation(anchor, 'Draft', 5, 5, undefined, 'appended text.');
    expect(committed).toEqual({ value: 'Draft appended text.', caret: 20 });
  });
});
