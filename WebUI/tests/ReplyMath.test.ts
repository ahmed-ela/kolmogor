import { expect, test } from 'bun:test';
import { renderToStaticMarkup } from 'octane/server';
import { ResponseMarkdown } from '../src/ResponseMarkdown';

const render = (text: string) => renderToStaticMarkup(ResponseMarkdown({ text })).html;

test('display math takes precedence over a list marker between delimiters', () => {
  const html = render('Result:\n$$\na_b+c\n- d\n$$\nThen \\[x^2\\] matters.');
  expect(html.match(/<math\b/g)).toHaveLength(2);
  expect(html).not.toContain('<li>');
  expect(html).toContain('matters.');
});

test('handles TeX before Markdown can consume escapes and subscripts', () => {
  const text = String.raw`Given \(x_k\) and $y_j$, compute:

$$
\bar x = \frac{\sum_{k=1}^n x_k}{n}
$$

\[\boxed{\sqrt{x_k^2 + y_j^2}}\]`;
  const html = render(text);
  expect(html.match(/<math\b/g)).toHaveLength(4);
  expect(html.match(/class="reply-equation"/g)).toHaveLength(2);
  expect(html).toContain('<mfrac>');
  expect(html).toContain('<msqrt>');
  expect(html).toContain('application/x-tex');
  expect(html).not.toContain('$$');
});

test('preserves currency, escaped dollars, code, and Markdown context', () => {
  const html = render('Pay $5 or $10. \\$x\\$ and `$x$`.\n\n~~~tex\n$$x$$\n~~~\n\n**Result**: $x$.');
  expect(html).toContain('Pay $5 or $10. $x$');
  expect(html).toContain('<code>$x$</code>');
  expect(html).toContain('<code>$$x$$</code>');
  expect(html).toContain('<strong>Result</strong>');
  expect(html.match(/<math\b/g)).toHaveLength(1);
});

test('untrusted and invalid equations stay inert without breaking subsequent math', () => {
  const html = render(String.raw`$$\bad{<img src=x onerror=run()>}$$

$\href{javascript:run()}{x}$ $\includegraphics{https://example.com/x}$ $\htmlClass{injected}{x}$

$\def\f{\f}\f$ then $x^2$`);
  expect(html).toContain('&lt;img');
  expect(html).not.toMatch(/<(?:a|img|script|iframe)\b|class="injected"/);
  expect(html).toContain('<msup>');
});

test('math renders in lists and tables, preserving incomplete dollar input', () => {
  const html = render('- $t^2$\n\n| Measure |\n|---|\n| \\(t_i\\) |\n\n$$\nunfinished');
  expect(html.match(/<math\b/g)).toHaveLength(2);
  expect(html).toContain('<li>');
  expect(html).toContain('<td>');
  expect(html).toContain('$$');
  expect(html).toContain('unfinished');
});
