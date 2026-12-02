import assert from 'node:assert/strict';
import test from 'node:test';
import {usageWindows,workspaceUsage} from '../usage.mjs';

test('Codex uses the matching bucket, falls back to its plan, and preserves zero', () => {
  const raw = {rateLimitsByLimitId:{codex:{primary:{usedPercent:12},secondary:{usedPercent:100}},
    special:{primary:{usedPercent:27}},unrelated:{primary:{usedPercent:99}}}};
  assert.deepEqual(usageWindows('codex','standard',raw).map(x=>x.remaining),[88,0]);
  assert.deepEqual(usageWindows('codex','special',raw).map(x=>x.remaining),[73]);
  assert.equal(usageWindows('codex','standard',{rateLimits:{primary:{usedPercent:0,windowDurationMins:43200}}})[0].label,'30-day');
  assert.deepEqual(usageWindows('codex','standard',{rateLimits:{limitId:'unrelated',primary:{usedPercent:0}}}),[]);
});
test('Claude filters families and ignores expired, malformed and unavailable windows', () => {
  const usage = {rate_limits_available:true,rate_limits:{five_hour:{utilization:23,resets_at:'2020-01-01'},
    seven_day:{utilization:0},seven_day_opus:{utilization:98},seven_day_sonnet:{utilization:'19'}}};
  assert.deepEqual(usageWindows('claude','claude/claude-opus-4',usage).map(x=>x.remaining),[100,2]);
  assert.deepEqual(usageWindows('claude','claude/claude-sonnet-5',usage).map(x=>x.remaining),[100]);
  assert.deepEqual(usageWindows('claude','claude/claude-opus-4',{...usage,rate_limits_available:false}),[]);
});
test('Gemini matches the model group exactly across effort presets and rejects ambiguous groups', () => {
  const g={description:'Models within this group: Gemini 4 Hydrogen, Gemini 3.8 Flash',buckets:[
    {window:'5h',remaining_fraction:0.31},{window:'weekly',remaining_fraction:.1264}]};
  const other={...g,description:'Models within this group: Other Model'};
  const read=groups=>usageWindows('gemini','gemini/gemini-4-hydrogen-xhigh',{groups});
  assert.deepEqual(read([other,g]).map(x=>x.remaining),[31,12.64]);
  assert.deepEqual(read([g,g]),[]);
  assert.deepEqual(read([other]),[]);
});
test('quota reads are shared per provider and credential namespace and enforce the expected account', async () => {
  const calls=[];
  const read=workspaceUsage({async call(ns,op,p) {
    calls.push([ns,op,p]);
    return {account:ns,usage:{rateLimits:{primary:{usedPercent:ns==='first' ? 20 : 90}}}};
  }});
  const counts=(await Promise.all([read('first','codex','a','first'),read('first','codex','b','first'),
    read('second','codex','b','second'),read('first','codex','a','second')])).map(v=>v.map(w=>w.remaining));
  assert.deepEqual(counts,[[80],[80],[10],[]]);
  assert.equal(calls.length,3);
});
