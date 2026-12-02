import { describe, expect, test } from 'bun:test';
import {
  composerKeyAction,
  composerPrimaryAction,
  dropQueuedPrompt,
  queueEdgeStep,
  isValidPrompt,
  moveQueuedPrompt,
  reorderQueuedPrompts,
  resolvePromptReceipt,
  shouldSubmitPromptKey,
} from '../src/promptQueue';

const key = (overrides: Partial<Parameters<typeof shouldSubmitPromptKey>[0]> = {}) => ({
  key: 'Enter',
  shiftKey: false,
  isComposing: false,
  keyCode: 13,
  repeat: false,
  ...overrides,
});

describe('prompt keyboard behavior', () => {
  test('only Cmd+Enter steers instead of queueing; idle submission stays unchanged', () => {
    expect(composerKeyAction(key(), true)).toBe('submit');
    expect(composerKeyAction(key({ ctrlKey: true }), true)).toBe('submit');
    expect(composerKeyAction(key({ metaKey: true }), true)).toBe('steer');
    expect(composerKeyAction(key({ metaKey: true }), false)).toBe('submit');
    for (const modifier of [{ shiftKey: true }, { isComposing: true }, { keyCode: 229 }, { repeat: true }]) {
      expect(composerKeyAction(key({ metaKey: true, ...modifier }), true)).toBeNull();
    }
  });

  test('Enter and Cmd+Enter submit while Shift+Enter stays a newline', () => {
    expect(shouldSubmitPromptKey(key())).toBe(true);
    expect(shouldSubmitPromptKey(key({ metaKey: true }))).toBe(true);
    expect(shouldSubmitPromptKey(key({ shiftKey: true }))).toBe(false);
  });

  test('IME composition, keyCode 229, and repeats never submit', () => {
    expect(shouldSubmitPromptKey(key({ isComposing: true }))).toBe(false);
    expect(shouldSubmitPromptKey(key({ keyCode: 229 }))).toBe(false);
    expect(shouldSubmitPromptKey(key({ repeat: true }))).toBe(false);
  });

  test('validates the native UTF-8 byte limit rather than only character count', () => {
    expect(isValidPrompt(' hello ')).toBe(true);
    expect(isValidPrompt('   ')).toBe(false);
    expect(isValidPrompt('a'.repeat(200_000))).toBe(true);
    expect(isValidPrompt('é'.repeat(100_001))).toBe(false);
  });
});

describe('composer primary action', () => {
  test('a running turn shows Stop until the user has a draft to queue', () => {
    expect(composerPrimaryAction(true, '', true)).toBe('stop');
    expect(composerPrimaryAction(true, 'Follow-up', true)).toBe('queue');
    // A nonempty draft shows the arrow even while the draft is invalid.
    expect(composerPrimaryAction(true, ' ', true)).toBe('queue');
  });

  test('an accepted follow-up restores Stop only if the draft clears and the turn is still running', () => {
    const pending = { requestID: 'request-1', draft: 'Follow-up' };
    const receipts = [{ id: 'request-1', accepted: true }];
    const accepted = resolvePromptReceipt(pending.draft, pending, receipts)!;
    expect(composerPrimaryAction(true, accepted.draft, true)).toBe('stop');
    expect(composerPrimaryAction(false, accepted.draft, false)).toBe('send');
    expect(composerPrimaryAction(false, accepted.draft, true)).toBe('queue');
    const edited = resolvePromptReceipt('Different draft', pending, receipts)!;
    expect(composerPrimaryAction(true, edited.draft, true)).toBe('queue');
  });
});

describe('prompt submission receipts', () => {
  const pending = { requestID: 'request-1', draft: 'Original draft' };

  test('clears only the exact accepted draft', () => {
    expect(resolvePromptReceipt('Original draft', pending, [{ id: 'request-1', accepted: true }]))
      .toEqual({ accepted: true, draft: '' });
    expect(resolvePromptReceipt('Original draft plus new text', pending, [{ id: 'request-1', accepted: true }]))
      .toEqual({ accepted: true, draft: 'Original draft plus new text' });
  });

  test('preserves rejected drafts and ignores unrelated receipts', () => {
    expect(resolvePromptReceipt('Original draft', { ...pending, steering: true }, [{ id: 'request-1', accepted: false }]))
      .toEqual({ accepted: false, draft: 'Original draft', error: 'The turn could not take this message. Your draft was not queued.' });
    expect(resolvePromptReceipt('Original draft', pending, [{ id: 'request-1', accepted: false }]))
      .toEqual({ accepted: false, draft: 'Original draft', error: 'Message was not accepted. Try again.' });
    expect(resolvePromptReceipt('Original draft', pending, [{ id: 'other', accepted: true }])).toBeNull();
  });
});

describe('queued prompt ordering', () => {
  const items = [{ id: 'a' }, { id: 'b' }, { id: 'c' }];

  test('autoscroll is directional and accelerates nearer either edge', () => {
    const h = 228;
    expect(queueEdgeStep(0, h)).toBe(-14);
    expect(queueEdgeStep(30, h)).toBeLessThan(0);
    expect(queueEdgeStep(30, h)).toBeGreaterThan(queueEdgeStep(5, h));
    expect(queueEdgeStep(h - 30, h)).toBe(-queueEdgeStep(30, h));
    expect(queueEdgeStep(h, h)).toBe(14);
    for (const y of [-1, 44, 110, h - 44, h + 1]) expect(queueEdgeStep(y, h)).toBe(0);
  });

  test('a short list viewport keeps a stationary middle zone', () => {
    expect(queueEdgeStep(5, 60)).toBeLessThan(0);
    expect(queueEdgeStep(23, 60)).toBe(0);
    expect(queueEdgeStep(36, 60)).toBe(0);
    expect(queueEdgeStep(54, 60)).toBeGreaterThan(0);
    expect(queueEdgeStep(0, 0)).toBe(0);
  });

  test('inserts before an item or at the end using the native contract', () => {
    expect(reorderQueuedPrompts(items, 'c', 'a').map(({ id }) => id)).toEqual(['c', 'a', 'b']);
    expect(reorderQueuedPrompts(items, 'a', null).map(({ id }) => id)).toEqual(['b', 'c', 'a']);
  });

  test('maps keyboard moves to stable before IDs', () => {
    expect(moveQueuedPrompt(items, 'b', -1)).toEqual({ items: [{ id: 'b' }, { id: 'a' }, { id: 'c' }], beforeID: 'a' });
    expect(moveQueuedPrompt(items, 'b', 1)).toEqual({ items: [{ id: 'a' }, { id: 'c' }, { id: 'b' }], beforeID: null });
    expect(moveQueuedPrompt(items, 'a', -1)).toBeNull();
  });

  test('maps pointer drops before and after a row', () => {
    expect(dropQueuedPrompt(items, 'a', 'b', true)?.items.map(({ id }) => id)).toEqual(['b', 'a', 'c']);
    expect(dropQueuedPrompt(items, 'c', 'a', false)?.items.map(({ id }) => id)).toEqual(['c', 'a', 'b']);
  });
});
