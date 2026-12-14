import { defineConfig } from 'vite';
import { octane } from 'octane/compiler/vite';
import tailwindcss from '@tailwindcss/vite';
import { woff2Styles } from '../deploy/remote-workspace/accounts/web/reply-math.js';

export default defineConfig(({ command }) => ({
  base: './',
  plugins: [
    {
      name: 'katex-woff2',
      enforce: 'pre',
      transform(code, id) {
        if (id.endsWith('/katex/dist/katex.css')) return woff2Styles(code);
      },
    },
    octane(),
    tailwindcss(),
    {
      name: 'computa-production-csp',
      generateBundle(_options, bundle) {
        // Native shadcn ports must not silently introduce a second UI runtime.
        for (const output of Object.values(bundle)) {
          if (output.type !== 'chunk') continue;
          for (const moduleID of Object.keys(output.modules)) {
            if (/[/\\]node_modules[/\\](?:react|react-dom)[/\\]/.test(moduleID)) {
              this.error(`Unexpected React runtime in the Octane client: ${moduleID}`);
            }
          }
        }
      },
      transformIndexHtml(html) {
        if (command !== 'build') return html;
        return html.replace(
          "connect-src 'self' http://127.0.0.1:* ws://127.0.0.1:*",
          "connect-src 'none'",
        );
      },
    },
  ],
  build: {
    outDir: '../Sources/Computa/Resources/WebUI',
    emptyOutDir: true,
    sourcemap: false,
    target: 'safari17',
  },
}));
