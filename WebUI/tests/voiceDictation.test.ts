import { describe, expect, test } from 'bun:test';
import {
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
