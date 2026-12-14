import { build } from 'esbuild';
import { readFile, writeFile } from 'node:fs/promises';
import { woff2Styles } from './web/reply-math.js';

await build({
  entryPoints: ['web/display.js'],
  bundle: true,
  format: 'esm',
  minify: true,
  outfile: 'public/display.js',
  banner: {js: '/*! Includes noVNC 1.7.0. Source: https://github.com/novnc/noVNC/tree/v1.7.0 – notices: /viewer-licenses.txt */'},
});
await build({
  entryPoints: ['web/chat.js'],
  bundle: true,
  format: 'esm',
  target: 'safari17.4',
  minify: true,
  outfile: 'public/chat.js',
  banner: { js: '/*! Markdown renderer and dependencies: /chat-licenses.txt */' },
});
// Only WOFF2 is needed on supported browsers. Keep the fonts same-origin.
await build({
  entryPoints: ['node_modules/katex/dist/katex.css', 'web/reply-math.css'],
  bundle: true, minify: true, outdir: 'public', entryNames: '[name]',
  loader: { '.woff2': 'file' }, assetNames: 'math/[name]',
  plugins: [{
    name: 'katex-woff2',
    setup(builder) {
      builder.onLoad({ filter: /\/katex\/dist\/katex\.css$/ }, async ({ path }) => ({
        loader: 'css', resolveDir: path.slice(0, path.lastIndexOf('/')),
        contents: woff2Styles(await readFile(path, 'utf8')),
      }));
    },
  }],
});
const markdownLicenses = ['katex/LICENSE', 'markdown-it/LICENSE', 'entities/LICENSE', 'linkify-it/LICENSE', 'mdurl/LICENSE',
  'punycode.js/LICENSE-MIT.txt', 'uc.micro/LICENSE.txt'];
await writeFile('public/chat-licenses.txt', (await Promise.all(markdownLicenses.map(async file =>
  file + '\n' + await readFile('node_modules/' + file, 'utf8')))).join('\n\n'));
const noVnc = new URL('./node_modules/@novnc/novnc/', import.meta.url);
const files = ['LICENSE.txt', 'AUTHORS', 'docs/LICENSE.MPL-2.0', 'docs/LICENSE.BSD-2-Clause', 'docs/LICENSE.BSD-3-Clause', 'docs/LICENSE.OFL-1.1'];
const notices = await Promise.all(files.map(async file => file+'\n'+await readFile(new URL(file, noVnc), 'utf8')));
await writeFile('public/viewer-licenses.txt', notices.join('\n\n'));

// Build the phone shell from the same markup the browser uses. Its DOM and action handlers stay in sync.
const workspace = await readFile('web/index.html', 'utf8');
await writeFile('public/iphone.html', workspace.replace('<html lang="en">', '<html lang="en" data-ui="iphone">')
  .replace('href="/account.css"', 'href="/iphone.css"'));
await build({
  entryPoints: ['web/iphone.css'], bundle: true, minify: true, outfile: 'public/iphone.css',
  target: 'safari17.4', banner: { css: '/*! Basecoat (shadcn/ui), Tailwind CSS. Licenses: /iphone-notices.txt */' },
});
await writeFile('public/iphone-notices.txt', await readFile('node_modules/basecoat-css/LICENSE.md','utf8'));
