const durationUnits = [
  { label: 'w', seconds: 7 * 24 * 60 * 60 },
  { label: 'd', seconds: 24 * 60 * 60 },
  { label: 'h', seconds: 60 * 60 },
  { label: 'm', seconds: 60 },
  { label: 's', seconds: 1 },
];

export function formatWorkedFor(seconds) {
  let remaining = Number.isFinite(seconds) ? Math.max(0, Math.floor(seconds)) : 0;
  const parts = [];
  for (const unit of durationUnits) {
    const count = Math.floor(remaining / unit.seconds);
    if (count > 0) parts.push(`${count}${unit.label}`);
    remaining %= unit.seconds;
    if (parts.length === 2) break;
  }
  return parts.length > 0 ? parts.join(' ') : '0s';
}

export function formatElapsedDuration(seconds) {
  const elapsed = Number.isFinite(seconds) ? Math.max(0, Math.floor(seconds)) : 0;
  if (elapsed >= 3600) return `${Math.floor(elapsed / 3600)}h`;
  if (elapsed >= 60) return `${Math.floor(elapsed / 60)}m`;
  return `${elapsed}s`;
}

export function activityLabel(turn, nowMs = Date.now()) {
  if (typeof turn?.workedForSeconds === 'number' && Number.isFinite(turn.workedForSeconds) && turn.workedForSeconds >= 0) {
    return `Worked for ${formatWorkedFor(turn.workedForSeconds)}`;
  }
  if (turn?.state === 'working') {
    const startedAt = typeof turn.startedAt === 'number' && Number.isFinite(turn.startedAt) && turn.startedAt > 0
      ? turn.startedAt
      : null;
    if (startedAt !== null) {
      return `Working for ${formatWorkedFor((nowMs - startedAt) / 1000)}`;
    }
    return 'Working…';
  }
  return 'Worked';
}

export function agentWorkingPreview(activeChat, nowMs = Date.now()) {
  if (!activeChat?.working) return '';
  const startedAt = typeof activeChat.workingStartedAt === 'number' && activeChat.workingStartedAt > 0
    ? activeChat.workingStartedAt
    : null;
  if (startedAt !== null) {
    return `Working for ${formatWorkedFor((nowMs - startedAt) / 1000)}`;
  }
  return 'Working…';
}

export function normalizeActivityItems(raw) {
  if (!Array.isArray(raw)) return [];
  const out = [];
  for (const item of raw) {
    if (!item || typeof item !== 'object') continue;
    const kind = item.kind === 'tool' ? 'tool' : item.kind === 'reasoning' ? 'reasoning' : null;
    if (!kind) continue;
    const title = typeof item.title === 'string' && item.title.trim() ? item.title.trim() : kind === 'reasoning' ? 'Thinking' : 'Tool';
    const body = typeof item.body === 'string' ? item.body.trim() : '';
    if (!title && !body) continue;
    out.push({
      id: typeof item.id === 'string' && item.id ? item.id : `${kind}-${out.length}`,
      kind,
      title,
      body,
      status: typeof item.status === 'string' ? item.status : null,
    });
  }
  return out;
}

export function shouldShowActivityDisclosure(turn) {
  if (!turn) return false;
  if (turn.state === 'working') return true;
  if (typeof turn.workedForSeconds === 'number' && Number.isFinite(turn.workedForSeconds) && turn.workedForSeconds >= 0) {
    return true;
  }
  return normalizeActivityItems(turn.activity).length > 0;
}
