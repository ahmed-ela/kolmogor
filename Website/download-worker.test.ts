import { expect, test } from 'bun:test';
import worker, { atomAlphaTags, newestMacDownload, resolveMacDownload } from './download-worker.js';

const base = 'https://github.com/ahmed-ela/kolmogor/releases';
function alpha(build: number, overrides = {}) {
  const version = '0.8.0-alpha.' + build;
  return { tag_name: 'v' + version, published_at: '2026-11-18', draft: false,
    assets: [{ name: 'Kolmogor-' + version + '-arm64-signed-test.dmg', state: 'uploaded', size: 123 }],
    ...overrides };
}
test('selects the highest published build with a ready macOS package', () => {
  expect(newestMacDownload([alpha(590, { draft: true }), alpha(588, { published_at: null }),
    alpha(587, { assets: [] }), alpha(363), alpha(584), alpha(585, { tag_name: 'broken' })]))
    .toBe(base + '/download/v0.8.0-alpha.584/Kolmogor-0.8.0-alpha.584-arm64-signed-test.dmg');
});
test('prefers a notarized package and falls back to public releases when none are ready', () => {
  const release = alpha(584);
  release.assets.push({ ...release.assets[0], name: 'Kolmogor-0.8.0-alpha.584-arm64.dmg' });
  expect(newestMacDownload([alpha(600), release, alpha(601)])).toBe(base + '/download/v0.8.0-alpha.584/Kolmogor-0.8.0-alpha.584-arm64.dmg');
  expect(newestMacDownload([])).toBe(base);
});

test('the update feed only follows published alphas with both a notarized disk image and an appcast', () => {
  function withFeed(n: number) {
    const r = alpha(n);
    r.assets[0].name = r.assets[0].name.replace('-signed-test', '');
    r.assets.push({ name: 'appcast.xml', state: 'uploaded', size: 128 });
    return r;
  }
  const missing = withFeed(590); missing.assets.pop();
  const signedTest = alpha(589); signedTest.assets.push({ name: 'appcast.xml', state: 'uploaded', size: 128 });
  const candidates = [missing, { ...withFeed(591), draft: true }, signedTest];
  expect(newestMacDownload(candidates, true)).toBe(null);
  expect(newestMacDownload([...candidates, withFeed(587), withFeed(586)], true)).toBe(base + '/download/v0.8.0-alpha.587/appcast.xml');
});

test('existing Computa clients follow the same signed release across the rename', () => {
  const legacy = alpha(626);
  legacy.assets[0].name = legacy.assets[0].name.replace('Kolmogor-', 'Computa-').replace('-signed-test', '');
  legacy.assets.push({ name: 'appcast.xml', state: 'uploaded', size: 128 });
  const renamed = alpha(627);
  renamed.assets[0].name = renamed.assets[0].name.replace('-signed-test', '');
  renamed.assets.push({ name: 'appcast.xml', state: 'uploaded', size: 128 });
  expect(newestMacDownload([legacy])).toEndWith('/' + legacy.assets[0].name);
  expect(newestMacDownload([legacy], true)).toEndWith('/' + legacy.tag_name + '/appcast.xml');
  expect(newestMacDownload([renamed, legacy])).toEndWith('/' + renamed.assets[0].name);
  expect(newestMacDownload([legacy, renamed], true)).toEndWith('/' + renamed.tag_name + '/appcast.xml');
});

test('only the old homepage redirects to the canonical host', async () => {
  const assets = { ASSETS: { fetch: () => new Response('Kolmogor') } };
  const response = await worker.fetch(new Request('https://computa.wtf/?ref=share'), assets);
  expect(response.status).toBe(301);
  expect(response.headers.get('location')).toBe('https://kolmogor.com/?ref=share');
  const homepage = await worker.fetch(new Request('https://kolmogor.com/'), assets);
  expect(await homepage.text()).toBe('Kolmogor');
});

test('atomAlphaTags extracts unique alpha tags sorted by descending build and ignores escaped content', () => {
  const xml = `<feed>
    <entry>
      <link rel="alternate" type="text/html" href="${base}/tag/v0.59.0-alpha.749"/>
      <content type="html">&lt;link href="${base}/tag/v9.9.9-alpha.9999"/&gt;</content>
    </entry>
    <entry><link rel="alternate" type="text/html" href="${base}/tag/v0.59.1-alpha.750"/></entry>
    <entry><link rel="alternate" type="text/html" href="${base}/tag/v0.59.1-alpha.750"/></entry>
    <entry><link rel="alternate" type="text/html" href="${base}/tag/v1.0.0"/></entry>
  </feed>`;
  expect(atomAlphaTags(xml)).toEqual([
    { tag: 'v0.59.1-alpha.750', build: 750 },
    { tag: 'v0.59.0-alpha.749', build: 749 },
  ]);
});

test('resolveMacDownload supplements REST list lag from Atom feed without querying older tags', async () => {
  function notarized(build: number, version = '0.59.0') {
    const label = `${version}-alpha.${build}`;
    return {
      tag_name: `v${label}`, published_at: '2026-12-02T16:56:09Z', draft: false,
      assets: [
        { name: `Kolmogor-${label}-arm64.dmg`, state: 'uploaded', size: 1000 },
        { name: 'appcast.xml', state: 'uploaded', size: 699 },
      ],
    };
  }
  const r749 = notarized(749, '0.59.0');
  const r750 = notarized(750, '0.59.1');
  const atomXML = `<feed>
    <entry><link rel="alternate" type="text/html" href="${base}/tag/v0.59.1-alpha.750"/></entry>
    <entry><link rel="alternate" type="text/html" href="${base}/tag/v0.59.0-alpha.749"/></entry>
    <entry><link rel="alternate" type="text/html" href="${base}/tag/v0.56.1-alpha.741"/></entry>
  </feed>`;
  const calls: string[] = [];
  const fetcher = async (url: string) => {
    calls.push(url);
    if (url.endsWith('/releases?per_page=100')) return new Response(JSON.stringify([r749]), { status: 200 });
    if (url.endsWith('/releases.atom')) return new Response(atomXML, { status: 200 });
    if (url.endsWith('/releases/tags/v0.59.1-alpha.750')) return new Response(JSON.stringify(r750), { status: 200 });
    return new Response('Not Found', { status: 404 });
  };
  expect(await resolveMacDownload(true, fetcher)).toBe(`${base}/download/v0.59.1-alpha.750/appcast.xml`);
  expect(await resolveMacDownload(false, fetcher)).toBe(`${base}/download/v0.59.1-alpha.750/Kolmogor-0.59.1-alpha.750-arm64.dmg`);
  expect(calls.some(url => url.includes('741'))).toBe(false);

  // When REST is already up to date, zero by-tag lookups are made.
  const noLagCalls: string[] = [];
  const upToDateFetcher = async (url: string) => {
    noLagCalls.push(url);
    if (url.endsWith('/releases?per_page=100')) return new Response(JSON.stringify([r750, r749]), { status: 200 });
    if (url.endsWith('/releases.atom')) return new Response(atomXML, { status: 200 });
    throw new Error(`Unexpected tag lookup: ${url}`);
  };
  expect(await resolveMacDownload(true, upToDateFetcher)).toBe(`${base}/download/v0.59.1-alpha.750/appcast.xml`);
  expect(noLagCalls).toHaveLength(2);

  // When REST /releases fails completely, Atom + by-tag still serves the newest published release.
  const outageFetcher = async (url: string) => {
    if (url.endsWith('/releases?per_page=100')) return new Response('Service Unavailable', { status: 503 });
    if (url.endsWith('/releases.atom')) return new Response(atomXML, { status: 200 });
    if (url.endsWith('/releases/tags/v0.59.1-alpha.750')) return new Response(JSON.stringify(r750), { status: 200 });
    return new Response('Not Found', { status: 404 });
  };
  expect(await resolveMacDownload(true, outageFetcher)).toBe(`${base}/download/v0.59.1-alpha.750/appcast.xml`);
});
