// Return only the quota windows applicable to this model. Provider payloads stay on the server.
function durationLabel(minutes, slot) {
  if (minutes === 10080) return 'Weekly';
  if (Number.isSafeInteger(minutes) && minutes > 0) {
    for (const [size,unit] of [[10080,'week'],[1440,'day'],[60,'hour'],[1,'minute']]) {
      if (minutes % size === 0) return (minutes / size) + '-' + unit;
    }
  }
  return slot === 'primary' ? 'Primary window' : 'Secondary window';
}
function window(label, left, reset, now) {
  if (!Number.isFinite(left) || left < 0 || left > 100) return [];
  const resetsAt = typeof reset === 'string' ? Date.parse(reset) : typeof reset === 'number' ? reset * 1000 : undefined;
  if (reset != null && (!Number.isFinite(resetsAt) || resetsAt <= now || resetsAt > 8.64e15)) return [];
  return [{label, remaining: Math.round(left * 100) / 100, ...(resetsAt && {resetsAt})}];
}
function left(used) { return Number.isFinite(used) ? 100 - used : undefined; }
function words(raw) { return raw.toLowerCase().split(/[^a-z0-9]+/).filter(Boolean).join(' '); }

export function usageWindows(provider, model, usage, now = Date.now()) {
  if (!usage) return [];
  if (provider === 'codex') {
    const limits = usage.rateLimitsByLimitId ?? {};
    const bucket = Object.hasOwn(limits,model) ? limits[model] : limits.codex ??
      ([null,undefined,'codex',model].includes(usage.rateLimits?.limitId) ? usage.rateLimits : undefined);
    return ['primary','secondary'].flatMap(k => {
      const row = bucket?.[k];
      return row ? window(durationLabel(row.windowDurationMins,k),left(row.usedPercent),row.resetsAt,now) : [];
    });
  }
  if (provider === 'claude') {
    if (usage.rate_limits_available !== true || !usage.rate_limits) return [];
    const limits = usage.rate_limits;
    const read = (label,row) => row ? window(label,left(row.utilization),row.resets_at,now) : [];
    const rows = [...read('5-hour',limits.five_hour), ...read('Weekly',limits.seven_day)];
    const parts = model.split('-');
    for (const family of ['sonnet','opus']) {
      if (parts.includes(family)) rows.push(...read('Weekly · ' + family,limits['seven_day_' + family]));
    }
    for (const item of Array.isArray(limits.model_scoped) ? limits.model_scoped : []) {
      if (typeof item?.display_name === 'string' && parts.includes(item.display_name.toLowerCase()))
        rows.push(...read('Weekly · ' + item.display_name,item));
    }
    return rows;
  }
  if (provider !== 'gemini' || !Array.isArray(usage.groups)) return [];
  const name = words(model.replace(/^gemini\//,'')).replace(/ (low|medium|high|xhigh|thinking)$/,'');
  const prefix = 'Models within this group: ';
  const groups = usage.groups.filter(g => typeof g?.description === 'string' && g.description.startsWith(prefix) &&
    g.description.slice(prefix.length).split(',').some(id => words(id) === name));
  if (groups.length !== 1 || !Array.isArray(groups[0].buckets)) return [];
  return [['5h','5-hour'],['weekly','Weekly']].flatMap(([id,label]) => {
    const matching = groups[0].buckets.filter(b => b?.window === id);
    const row = matching[0];
    return matching.length === 1 && Number.isFinite(row.remaining_fraction)
      ? window(label,100 * row.remaining_fraction,row.reset_time,now) : [];
  });
}

// Share concurrent CLI reads only inside the same account namespace and provider.
export function workspaceUsage(broker) {
  const entries = new Map();
  return async (target,provider,model,email) => {
    const now = Date.now(), key = JSON.stringify([target,provider,email]);
    for (const [id,entry] of entries) if (entry.expires <= now) entries.delete(id);
    if (!entries.has(key)) {
      const result = broker.call(target,'chat-usage',provider).catch(() => ({}));
      entries.set(key,{result,expires:now + 30_000});
    }
    const report = await entries.get(key).result;
    if (email && report.account?.trim().toLowerCase() !== email.trim().toLowerCase()) return [];
    return usageWindows(provider,model,report.usage);
  };
}
