import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import test from 'node:test';

const css = readFileSync(new URL('../web/account.css', import.meta.url), 'utf8');

function ruleBody(selector) {
  const escaped = selector.replace(/[.*+?^${}()|[\]\\]/g, '\\$&');
  const match = new RegExp(`${escaped}\\s*\\{([^}]*)\\}`).exec(css);
  assert.ok(match, `Expected CSS rule for ${selector}`);
  return match[1];
}

test('expanded thinking/activity disclosure prevents horizontal overflow on mobile', () => {
  const scrollArea = ruleBody('.scroll-area');
  assert.match(scrollArea, /overflow-y:\s*auto/);
  assert.match(scrollArea, /overflow-x:\s*hidden/);

  const activityBody = ruleBody('.turn-activity-body');
  assert.match(activityBody, /grid-template-columns:\s*minmax\(0,\s*1fr\)/);
  assert.match(activityBody, /min-width:\s*0/);
  assert.match(activityBody, /overflow-x:\s*hidden/);

  const activityItem = ruleBody('.activity-item');
  assert.match(activityItem, /grid-template-columns:\s*minmax\(0,\s*1fr\)/);
  assert.match(activityItem, /min-width:\s*0/);

  const activityHead = ruleBody('.activity-item-head');
  assert.match(activityHead, /min-width:\s*0/);

  const activityTitle = ruleBody('.activity-item-head strong');
  assert.match(activityTitle, /min-width:\s*0/);
  assert.match(activityTitle, /text-overflow:\s*ellipsis/);

  const activityCopy = ruleBody('.activity-item-copy');
  assert.match(activityCopy, /min-width:\s*0/);
  assert.match(activityCopy, /overflow-wrap:\s*anywhere/);
  assert.match(activityCopy, /overflow-x:\s*hidden/);
});
