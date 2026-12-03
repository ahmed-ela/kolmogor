import { expect, test } from 'bun:test';
import { LiveReplyChannel, MarkdownBoundary } from '../src/liveReply';
import type { AppSnapshot } from '../src/types';

const state = (revision: number, id: string, body: string, streaming = true) => ({
  revision, selectedTaskID: id, tasks: [{ id, entries: [
    { kind: 'assistant', id: 'answer', isStreaming: streaming, body },
    { kind: 'system', id: 'after', body: 'An unrelated event' },
  ] }],
}) as AppSnapshot;

test('an append belongs to one window revision, task, entry and exact UTF-8 offset', () => {
  const lane = new LiveReplyChannel();
  lane.baseline(state(8, 'a', '🦊'));
  for (const args of [[7,'a','answer',4], [8,'b','answer',4], [8,'a','after',4], [8,'a','answer',2]] as const)
    expect(lane.append(args[0], args[1], args[2], args[3], 'bad')).toBe(false);
  expect(lane.append(8,'a','answer',4,'é')).toBe(true);
  expect(lane.append(8,'a','answer',4,'twice')).toBe(false);
  expect(lane.append(8,'a','answer',6,'!')).toBe(true);
  expect(lane.body('a','answer')).toBe('🦊é!');
  lane.baseline(state(9, 'b', 'other'));
  expect(lane.body('a','answer')).toBeUndefined();
  expect(lane.append(8,'a','answer',7,'late')).toBe(false);
});

test('full frames extend, replace, settle or discard without duplicating live text', () => {
  const lane = new LiveReplyChannel(), seen: unknown[] = [];
  const off = lane.listen((_t, _id, text, reset) => { seen.push([text, reset]); });
  lane.baseline(state(1,'a','one'));
  lane.append(1,'a','answer',3,' two');
  lane.baseline(state(2,'a','one two'));
  lane.baseline(state(3,'a','one two three'));
  lane.baseline(state(4,'a','revised'));
  lane.baseline(state(5,'a','final',false));
  expect(lane.append(4,'a','answer',7,' late')).toBe(false);
  expect(seen).toEqual([[' two',false],[' three',false],['revised',true]]);
  off();
});

test('chunk boundaries and interior code-fence whitespace do not seal unfinished Markdown', () => {
  const b = new MarkdownBoundary();
  expect(b.consume('intro\n')).toBe(0);
  expect(b.consume('\n~~')).toBe(1);
  expect(b.consume('~swift\ncode\n\n')).toBe(0);
  expect(b.consume('~~~\n\nend')).toBe(5);
  expect(b.consume(' of line')).toBe(0);
});
