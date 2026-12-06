const EFFORT_SUFFIXES = ['xhigh', 'high', 'medium', 'low'];

function normalizeEffort(raw) {
  if (!raw) return null;
  const lower = String(raw).trim().toLowerCase().replace(/[\s_-]+/g, '');
  if (lower === 'xhigh' || lower === 'extrahigh') return 'xhigh';
  if (lower === 'high') return 'high';
  if (lower === 'medium' || lower === 'med') return 'medium';
  if (lower === 'low') return 'low';
  return null;
}

function splitSlugAndEffort(rawSlug) {
  const trimmed = String(rawSlug || '').trim();
  if (!trimmed) return { slug: '', effort: null };
  const sepMatch = /^(.+?)[:@]([a-zA-Z0-9_-]+)$/.exec(trimmed);
  if (sepMatch) {
    const effort = normalizeEffort(sepMatch[2]);
    if (effort) return { slug: sepMatch[1], effort };
  }
  const dashMatch = /^(.+?)-(xhigh|extra_high|extra-high|high|medium|low)$/i.exec(trimmed);
  if (dashMatch) {
    return { slug: dashMatch[1], effort: normalizeEffort(dashMatch[2]) };
  }
  return { slug: trimmed, effort: null };
}

function findExact(catalog, candidate) {
  if (!candidate) return null;
  const exact = catalog.find((m) => m?.id === candidate);
  if (exact) return exact.id;
  const lower = candidate.toLowerCase();
  const ci = catalog.find((m) => typeof m?.id === 'string' && m.id.toLowerCase() === lower);
  return ci ? ci.id : null;
}

function matchGeminiCatalog(rawSlug, catalog) {
  const geminiModels = catalog.filter(
    (m) => typeof m?.id === 'string' && (m.provider === 'gemini' || m.id.toLowerCase().startsWith('gemini/')),
  );
  if (!geminiModels.length) return null;

  const stripped = rawSlug.replace(/^gemini\//i, '');
  const exactDirect = findExact(geminiModels, 'gemini/' + stripped);
  if (exactDirect) return exactDirect;

  const { slug, effort } = splitSlugAndEffort(stripped);
  if (!slug) return null;

  if (effort) {
    const withEffort = findExact(geminiModels, `gemini/${slug}-${effort}`);
    if (withEffort) return withEffort;
  }
  const exactBase = findExact(geminiModels, `gemini/${slug}`);
  if (exactBase) return exactBase;

  for (const suffix of EFFORT_SUFFIXES) {
    const match = findExact(geminiModels, `gemini/${slug}-${suffix}`);
    if (match) return match;
  }

  const lowerPrefix = `gemini/${slug.toLowerCase()}-`;
  const prefixMatch = geminiModels.find((m) => m.id.toLowerCase().startsWith(lowerPrefix));
  return prefixMatch ? prefixMatch.id : null;
}

function matchClaudeCatalog(rawSlug, catalog) {
  const claudeModels = catalog.filter(
    (m) => typeof m?.id === 'string' && (m.provider === 'claude' || m.id.toLowerCase().startsWith('claude/')),
  );
  if (!claudeModels.length) return null;

  const stripped = rawSlug.replace(/^claude\//i, '').trim();
  if (!stripped) return null;

  const candidates = [`claude/${stripped}`, stripped.toLowerCase().startsWith('claude-') ? null : `claude/claude-${stripped}`].filter(Boolean);
  for (const candidate of candidates) {
    const hit = findExact(claudeModels, candidate);
    if (hit) return hit;
  }

  const lower = stripped.toLowerCase();
  const family = lower.includes('opus')
    ? 'opus'
    : lower.includes('sonnet')
      ? 'sonnet'
      : lower.includes('haiku')
        ? 'haiku'
        : lower;
  const familyHit = claudeModels.find((m) => m.id.toLowerCase().includes(family));
  return familyHit ? familyHit.id : null;
}

function matchCodexCatalog(rawSlug, catalog) {
  const codexModels = catalog.filter(
    (m) =>
      typeof m?.id === 'string' &&
      (m.provider === 'codex' || (!m.id.toLowerCase().startsWith('gemini/') && !m.id.toLowerCase().startsWith('claude/'))),
  );
  if (!codexModels.length) return null;

  const stripped = rawSlug.trim();
  if (!stripped) return null;

  const exact = findExact(codexModels, stripped);
  if (exact) return exact;

  const { slug } = splitSlugAndEffort(stripped);
  if (slug && slug !== stripped) {
    const baseExact = findExact(codexModels, slug);
    if (baseExact) return baseExact;
  }

  const lower = (slug || stripped).toLowerCase();
  const prefixHit = codexModels.find((m) => m.id.toLowerCase().startsWith(lower));
  return prefixHit ? prefixHit.id : null;
}

/**
 * Infers the remote chat provider (`codex`, `gemini`, or `claude`) for a stored or
 * Desktop-mirrored model ID, or returns null for empty/non-routable IDs.
 */
export function inferModelProvider(rawModel) {
  if (typeof rawModel !== 'string') return null;
  const trimmed = rawModel.trim();
  if (!trimmed) return null;

  const cliMatch = /^cli\/([a-z0-9_-]+)\/model\/.+$/i.exec(trimmed);
  if (cliMatch) {
    const provider = cliMatch[1].toLowerCase();
    if (provider === 'antigravity' || provider === 'gemini') return 'gemini';
    if (provider === 'claude') return 'claude';
    if (provider === 'codex') return 'codex';
    return null;
  }

  if (/^browser\//i.test(trimmed)) return null;
  if (/^gemini[/-]/i.test(trimmed)) return 'gemini';
  if (/^claude[/-]/i.test(trimmed)) return 'claude';
  return 'codex';
}

/**
 * Determines whether the mobile UI should treat the currently opened agent conversation
 * as an empty draft (before its first turn) rather than an existing chat.
 *
 * Crucially, before `historyReady` completes on an existing agent whose `rows` map was
 * just cleared during navigation, we check `agentTurnCount` (and default to non-draft
 * when a `chatId` is already known) so existing conversations never load as Codex-only drafts.
 */
export function shouldTreatAsEmptyDraft({
  agentId,
  chatId = null,
  viewingArchived = false,
  historyReady = false,
  rowsSize = 0,
  agentTurnCount = undefined,
}) {
  if (!agentId || viewingArchived) return false;
  if (historyReady) return rowsSize === 0;
  if (typeof agentTurnCount === 'number' && Number.isFinite(agentTurnCount)) {
    return agentTurnCount === 0;
  }
  return !chatId;
}

/**
 * Resolves a stored or Desktop-mirrored model ID (including `cli/<provider>/model/<slug>`
 * identifiers) to the matching live mobile workspace catalog model ID, or null if truly unavailable.
 */
export function resolveCatalogModelId(rawModel, catalog) {
  if (typeof rawModel !== 'string' || !Array.isArray(catalog) || !catalog.length) return null;
  const trimmed = rawModel.trim();
  if (!trimmed) return null;

  const direct = findExact(catalog, trimmed);
  if (direct) return direct;

  const cliMatch = /^cli\/([a-z0-9_-]+)\/model\/(.+)$/i.exec(trimmed);
  if (cliMatch) {
    const provider = cliMatch[1].toLowerCase();
    const slug = cliMatch[2];
    if (provider === 'antigravity' || provider === 'gemini') {
      return matchGeminiCatalog(slug, catalog);
    }
    if (provider === 'claude') {
      return matchClaudeCatalog(slug, catalog);
    }
    if (provider === 'codex') {
      return matchCodexCatalog(slug, catalog);
    }
    return null;
  }

  if (/^gemini\//i.test(trimmed)) {
    return matchGeminiCatalog(trimmed, catalog);
  }
  if (/^claude\//i.test(trimmed)) {
    return matchClaudeCatalog(trimmed, catalog);
  }
  if (/^gemini-/i.test(trimmed)) {
    return matchGeminiCatalog(trimmed, catalog);
  }
  if (/^claude-/i.test(trimmed)) {
    return matchClaudeCatalog(trimmed, catalog);
  }

  return matchCodexCatalog(trimmed, catalog);
}
