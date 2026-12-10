import 'octane/compiler/register';
import { expect, mock, test } from 'bun:test';
import { createElement as h } from 'octane';
import { renderToStaticMarkup } from 'octane/server';
import { makePreviewSnapshot } from '../src/preview';
mock.module('@octanejs/shadcn/Button', () => ({ Button: ({ variant: _variant, ...props }: Record<string, unknown>) => h('button', props) }));
const { MacProviderAccounts } = await import('../src/MacProviderAccounts');

test('settings distinguishes discovered models, sign-in requirements and configured API providers', () => {
  const snapshot = makePreviewSnapshot();
  snapshot.configuredAPIProviderNames = ['Work API'];
  snapshot.providerSetups = [
    {route:'cli/codex',name:'Codex CLI',connected:true},
    {route:'browser/gemini',name:'Gemini',connected:true,checkStatus:'signInRequired'},
    {route:'browser/claude',name:'Claude',connected:false},
  ];
  const html = renderToStaticMarkup(h(MacProviderAccounts, {snapshot, post:() => {}})).html;
  for (const label of ['Local CLIs','Models available','Provider websites','Sign-in required','Not checked','Work API'])
    expect(html).toContain(label);
  expect(html).not.toContain('Signed in as');
});
