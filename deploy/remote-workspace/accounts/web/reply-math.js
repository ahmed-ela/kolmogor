// Shared by the Marked (Mac) and markdown-it (web and phone) tokenizers.
// Match before Markdown consumes TeX escapes, only at an eligible token
// position. Both parsers still own code spans, fences and escaped openers.
const closers = new Map([['$$', '$$'], ['\\[', '\\]'], ['\\(', '\\)'], ['$', '$']]);

// Both builds target browsers that support WOFF2. Skip duplicate WOFF and
// TTF files from the same font-face declarations in the KaTeX stylesheet.
export function woff2Styles(css) {
  return css.replace(/format\("woff2"\), url\(fonts\/[^;]+;/g, 'format("woff2");');
}

export function matchMath(src, pos = 0, end = src.length) {
  if (src[pos] !== '$' && src[pos] !== '\\') return;
  const pair = src.slice(pos, pos + 2);
  const open = closers.has(pair) ? pair : src[pos];
  const close = closers.get(open);
  if (!close) return;
  const display = open === '$$' || open === '\\[';
  const start = pos + open.length;
  if (open === '$' && /\s/.test(src[start])) return;

  // Bound the scan even when a streamed answer has no closing delimiter.
  const limit = Math.min(end, start + 8192 + close.length);
  for (let i = start; i + close.length <= limit; i++) {
    if (src[i] === '`' || (!display && src[i] === '\n')) return;
    if (src.startsWith(close, i)) {
      const next = i + close.length;
      // Leave ordinary prices such as "$5 and $10" alone.
      if (open === '$' && (/\s/.test(src[i - 1]) || (next < end && /[0-9$]/.test(src[next])))) return;
      const tex = src.slice(start, i).trim();
      if (!tex) return;
      return { raw: src.slice(pos, next), tex, display };
    }
    if (src[i] === '\\') i++;
  }
}

// Give standalone displays precedence over list markers and thematic breaks
// inside the formula. Leave same-line prose to the inline tokenizer.
export function matchDisplay(src, pos = 0, end = src.length) {
  if (!src.startsWith('$$', pos) && !src.startsWith('\\[', pos)) return;
  const math = matchMath(src, pos, end);
  if (!math) return;
  let i = pos + math.raw.length;
  while (i < end && (src[i] === ' ' || src[i] === '\t')) i++;
  if (i === end || src[i] === '\n') return math;
}

// Only this renderer's output can become markup. The caller must use a
// literal text node or HTML escaping for the original source on failure.
export function typesetMath(math, katex) {
  try {
    return katex.renderToString(math.tex, {
      displayMode: math.display, output: 'htmlAndMathml',
      throwOnError: true, strict: 'error', trust: false,
      maxSize: 20, maxExpand: 500,
    });
  } catch {
    return null;
  }
}
