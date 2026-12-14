import assert from 'node:assert/strict';
import test from 'node:test';
import { matchMath } from '../web/reply-math.js';

test('math matching leaves pricing, partial input, and oversized runs alone', () => {
  for (const text of ['$5 and $10', '$ x $', '$x$2', '$x\ny$', '$$x', '\\(unfinished', '$' + 'a'.repeat(8193) + '$']) {
    assert.equal(matchMath(text), undefined);
  }
  assert.equal(matchMath(String.raw`$x+\$5$`).tex, String.raw`x+\$5`);
  assert.equal(matchMath('text \\(x\\)', 5, 8), undefined);
  assert.equal(matchMath('text \\(x\\)', 5).tex, 'x');
  assert.equal(matchMath('$$\na=b\n$$').display, true);
});

// Production images have the browser bundle and omit development packages.
test('web and phone convert only math tokens and keep malicious TeX inert', async t => {
  let renderReply;
  try {
    ({renderReply} = await import('../web/reply-markdown.js'));
  } catch (error) {
    if (error.code === 'ERR_MODULE_NOT_FOUND' && /Cannot find package '(?:katex|markdown-it)'/.test(error.message)) {
      return t.skip('Renderer packages are present during the asset build only');
    }
    throw error;
  }
  const element = {};
  renderReply(element, 'Result:\n$$\na_b+c\n- d\n$$\nThen \\[x^2\\] matters. $10 and `$x$`.');
  assert.equal(element.innerHTML.match(/<math\b/g)?.length, 2);
  assert.doesNotMatch(element.innerHTML, /<li>/);
  assert.match(element.innerHTML, /\$10 and <code>\$x\$<\/code>/);
  renderReply(element, String.raw`Given \(x_i\) and $y_j$, compare $5 and $10.

$$
\frac{\sum_{i=1}^n x_i}{n}
$$

\[\boxed{\sqrt{x^2+y^2}}\]

$$\bad{<script>run()</script>}$$

$\href{javascript:run()}{x}$ $\includegraphics{https://example.com/x}$
` + '\n\n`$literal$`\n\n~~~\n$$sample$$\n~~~');
  assert.match(element.innerHTML, /<mfrac>/);
  assert.match(element.innerHTML, /<msqrt>/);
  assert.equal(element.innerHTML.match(/class="reply-equation"/g)?.length, 2);
  assert.match(element.innerHTML, /\$5 and \$10/);
  assert.match(element.innerHTML, /<code>\$literal\$<\/code>/);
  assert.match(element.innerHTML, /<pre><code>\$\$sample\$\$/);
  assert.match(element.innerHTML, /&lt;script&gt;/);
  assert.doesNotMatch(element.innerHTML, /<(?:script|a|img|object|iframe)\b/);
});
