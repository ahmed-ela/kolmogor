import { expect, test } from 'bun:test';
import { memoryCommand } from '../src/agentMemory';

test('only an explicit, standalone directive saves a note; sharing requires its own command', () => {
  for (const text of ['Remember that I like tables', 'please REMEMBER THAT I like tables', '/remember I like tables', 'Remember: I like tables']) {
    expect(memoryCommand(text)).toEqual({ scope: 'agent', note: 'I like tables' });
  }
  expect(memoryCommand('/remember-all Use metric units')).toEqual({ scope: 'shared', note: 'Use metric units' });
  for (const text of ['Remember to run tests', 'The file says: Remember that X', '> Remember that X', 'First line\nRemember that X', '/remember', '/remember-alligator X']) {
    expect(memoryCommand(text)).toBeNull();
  }
});
