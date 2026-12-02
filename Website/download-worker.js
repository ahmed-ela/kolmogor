const repo = 'ahmed-ela/kolmogor';
const releasesURL = `https://github.com/${repo}/releases`;
const apiURL = `https://api.github.com/repos/${repo}/releases?per_page=100`;
const tagAPIURL = tag => `https://api.github.com/repos/${repo}/releases/tags/${encodeURIComponent(tag)}`;
const atomURL = `${releasesURL}.atom`;
const alphaTagPattern = /^v\d+\.\d+\.\d+-alpha\.([1-9]\d{0,3})$/;
const atomTagPattern = /<link\b[^>]*\bhref="https:\/\/github\.com\/ahmed-ela\/kolmogor\/releases\/tag\/(v\d+\.\d+\.\d+-alpha\.[1-9]\d{0,3})"/g;
const maxMissingTagLookups = 3;
const cachePolicy = { cacheEverything: true, cacheTtlByStatus: { '200': 60, '400-599': 0 } };
const apiHeaders = { Accept: 'application/vnd.github+json', 'User-Agent': 'kolmogor-download' };
const atomHeaders = { Accept: 'application/atom+xml', 'User-Agent': 'kolmogor-download' };

function selectMacDownload(releases, appcast = false) {
  let newestBuild = 0;
  let notarizedSelected = false;
  let download = appcast ? null : releasesURL;
  for (const release of releases) {
    const match = alphaTagPattern.exec(release?.tag_name ?? '');
    if (!match || release.draft || !release.published_at) continue;
    const suffix = `-${release.tag_name.slice(1)}-arm64`;
    const ready = name => release.assets?.find(item => item.name === name && item.state === 'uploaded' && item.size > 0);
    const dmg = ending => ready('Kolmogor' + suffix + ending) || ready('Computa' + suffix + ending);
    const notarized = dmg('.dmg');
    const asset = appcast ? notarized && ready('appcast.xml') : notarized || dmg('-signed-test.dmg');
    const build = Number(match[1]);
    const prefer = notarized && !notarizedSelected;
    if (asset && (prefer || Boolean(notarized) === notarizedSelected && build > newestBuild)) {
      newestBuild = build;
      notarizedSelected = Boolean(notarized);
      download = `${releasesURL}/download/${release.tag_name}/${asset.name}`;
    }
  }
  return { download, newestBuild, notarizedSelected };
}

// GitHub's "latest" API excludes alpha releases. Kolmogor build numbers increase
// across versions, so publishing an older build later cannot roll downloads back.
export function newestMacDownload(releases, appcast = false) {
  return selectMacDownload(releases, appcast).download;
}

export function atomAlphaTags(xml) {
  const byTag = new Map();
  for (const match of String(xml).matchAll(atomTagPattern)) {
    const tag = match[1];
    const build = Number(alphaTagPattern.exec(tag)[1]);
    if (!byTag.has(tag)) byTag.set(tag, build);
  }
  return [...byTag.entries()]
    .sort((a, b) => b[1] - a[1])
    .map(([tag, build]) => ({ tag, build }));
}

export async function resolveMacDownload(appcast = false, fetcher = fetch) {
  const [apiResult, atomResult] = await Promise.allSettled([
    fetcher(apiURL, { headers: apiHeaders, cf: cachePolicy }),
    fetcher(atomURL, { headers: atomHeaders, cf: cachePolicy }),
  ]);
  let releases = [];
  if (apiResult.status === 'fulfilled' && apiResult.value.ok) {
    try {
      const parsed = await apiResult.value.json();
      if (Array.isArray(parsed)) releases = parsed;
    } catch {
      // Keep empty list so Atom fallback can still resolve published tags.
    }
  }
  const baseline = selectMacDownload(releases, appcast);
  const bestNotarizedBuild = baseline.notarizedSelected ? baseline.newestBuild : 0;
  if (atomResult.status === 'fulfilled' && atomResult.value.ok) {
    try {
      const xml = await atomResult.value.text();
      const seenTags = new Set(releases.map(item => item?.tag_name).filter(Boolean));
      const missing = atomAlphaTags(xml)
        .filter(({ tag, build }) => !seenTags.has(tag) && build > bestNotarizedBuild)
        .slice(0, maxMissingTagLookups);
      if (missing.length > 0) {
        const extra = await Promise.allSettled(
          missing.map(({ tag }) => fetcher(tagAPIURL(tag), { headers: apiHeaders, cf: cachePolicy }))
        );
        for (const result of extra) {
          if (result.status !== 'fulfilled' || !result.value.ok) continue;
          try {
            const release = await result.value.json();
            if (release && typeof release === 'object') releases.push(release);
          } catch {
            // Ignore malformed individual tag responses.
          }
        }
      }
    } catch {
      // Atom feed is supplemental; REST results remain usable.
    }
  }
  return selectMacDownload(releases, appcast).download;
}

export default {
  async fetch(request, env) {
    const url = new URL(request.url);
    const path = url.pathname;
    if (url.hostname === 'computa.wtf' && path === '/') {
      url.hostname = 'kolmogor.com';
      return Response.redirect(url.toString(), 301);
    }
    const appcast = path === '/appcast.xml';
    if (!appcast && path !== '/download' && path !== '/download/') return env.ASSETS.fetch(request);
    if (!['GET', 'HEAD'].includes(request.method)) return new Response(null, { status: 405, headers: { Allow: 'GET, HEAD' } });
    let location = appcast ? null : releasesURL;
    try {
      location = await resolveMacDownload(appcast);
    } catch {
      // The public release list also works when GitHub's API is unavailable.
    }
    if (!location) return new Response(null, { status: 503, headers: { 'Retry-After': '60', 'Cache-Control': 'no-store' } });
    return new Response(null, { status: 302, headers: { Location: location, 'Cache-Control': 'no-store' } });
  },
};
