import { cloneElement, createElement, isValidElement, type ElementDescriptor, type OctaneNode } from 'octane';
import { Marked, type MarkedToken, type Token, type Tokens } from 'marked';
import { decodeHTMLStrict } from 'entities/decode';
import katex from 'katex';
import { matchDisplay, matchMath, typesetMath, type ReplyMath } from '../../deploy/remote-workspace/accounts/web/reply-math.js';
import { chatPngBudget } from './chatPngPreview';

const element = (tag: string, children: OctaneNode, props: Record<string, unknown> = {}) =>
  createElement(tag, { ...props, children });

const markdown = new Marked({
  gfm: true, breaks: false,
  extensions: [{
    name: 'replyDisplay', level: 'block',
    start(src) {
      const i = src.search(/\n {0,3}(?:\$\$|\\\[)/);
      return i < 0 ? -1 : i + 1;
    },
    tokenizer(src) {
      const indent = /^ {0,3}/.exec(src)![0].length;
      const math = matchDisplay(src, indent);
      if (!math) return;
      const length = indent + math.raw.length;
      const suffix = /^[ \t]*\n?/.exec(src.slice(length))![0];
      return { type: 'replyMath', raw: src.slice(0, length + suffix.length), math };
    },
  }, {
    name: 'replyMath', level: 'inline',
    start: src => src.search(/\$|\\[([]/),
    tokenizer(src) {
      const math = matchMath(src);
      if (math) return { type: 'replyMath', raw: math.raw, math };
    },
  }],
});

function safeLink(href: string): string | null {
  try {
    const url = new URL(href);
    return url.protocol === 'https:' || url.protocol === 'http:' ? url.href : null;
  } catch {
    return null;
  }
}

type Preview = (href: string) => string | null;
export type ImageContext = {
  task: string;
  entry: string;
  roots?: readonly string[] | (() => readonly string[]);
};

const allowedImageExtension = /\.(?:png|jpe?g|webp)$/i;
const unsafeEncodedPath = /%(?:2e|2f|5c|00)/i;
const controlOrBadChars = /[\x00-\x1f\x7f\\?#]/;

export function buildImagePreviewRoots(workspace?: string, artifactDirectory?: string): string[] {
  const roots: string[] = [];
  if (workspace && workspace.startsWith('/') && workspace !== '/') roots.push(workspace);
  if (artifactDirectory && artifactDirectory.startsWith('/') && artifactDirectory !== '/') roots.push(artifactDirectory);
  return roots;
}

function isSafeRelativeSegments(relative: string): boolean {
  const parts = relative.split('/');
  if (!parts.length || parts.length > 8) return false;
  return parts.every(p =>
    p.length > 0 && p.length <= 128 && p[0] !== '.' &&
    !p.includes('%') && !controlOrBadChars.test(p)
  );
}

function normalizeRoot(root: string): string | null {
  if (!root || !root.startsWith('/') || root === '/') return null;
  return root.endsWith('/') ? root.slice(0, -1) : root;
}

function matchesAuthorizedPreviewPath(href: string, roots?: readonly string[]): boolean {
  if (!href || href.length > 2048 || controlOrBadChars.test(href) || unsafeEncodedPath.test(href)) return false;
  let candidate = href;
  if (/^file:\/\//i.test(href)) {
    if (!/^file:\/\/\//i.test(href)) return false;
    try {
      candidate = decodeURIComponent(href.slice('file://'.length));
    } catch {
      return false;
    }
    if (!candidate.startsWith('/') || controlOrBadChars.test(candidate)) return false;
  } else if (href.includes('://') || href.startsWith('//')) {
    return false;
  } else if (href.startsWith('/')) {
    if (href.includes('%')) {
      try {
        candidate = decodeURIComponent(href);
      } catch {
        return false;
      }
      if (!candidate.startsWith('/') || controlOrBadChars.test(candidate)) return false;
    }
  } else if (href.includes('%')) {
    return false;
  }

  if (!allowedImageExtension.test(candidate)) return false;

  if (candidate.startsWith('/')) {
    if (!roots || roots.length === 0) return false;
    for (const rawRoot of roots) {
      const root = normalizeRoot(rawRoot);
      if (!root) continue;
      if (candidate.startsWith(root + '/')) {
        return isSafeRelativeSegments(candidate.slice(root.length + 1));
      }
    }
    return false;
  }

  return isSafeRelativeSegments(candidate.replace(/^\.\//, ''));
}

export function previews(context?: ImageContext): Preview {
  const embedded = chatPngBudget();
  let remaining = 4;
  return href => {
    if (!remaining) return null;
    let src: string;
    if (embedded(href)) src = href;
    else {
      if (!context) return null;
      const roots = typeof context.roots === 'function' ? context.roots() : context.roots;
      if (!matchesAuthorizedPreviewPath(href, roots)) return null;
      src = `localcodex-app://ui/chat-preview?task=${encodeURIComponent(context.task)}&entry=${encodeURIComponent(context.entry)}&path=${encodeURIComponent(href)}`;
    }
    remaining--;
    return src;
  };
}

function tableCell(cell: Tokens.TableCell, heading: boolean, index: number, preview: Preview): ElementDescriptor {
  return element(heading ? 'th' : 'td', renderTokens(cell.tokens, preview), {
    key: index,
    ...(heading ? { scope: 'col' } : {}),
    ...(cell.align ? { style: { textAlign: cell.align } } : {}),
  });
}

function renderTokens(tokens: Token[], preview: Preview): OctaneNode[] {
  return tokens.map((token, index): OctaneNode => {
    const content = renderToken(token, preview);
    return isValidElement(content) ? cloneElement(content, { key: `${token.type}-${index}` }) : content;
  });
}

function renderToken(token: Token, preview: Preview): OctaneNode {
    if (token.type === 'replyMath') {
      const math: ReplyMath = token.math;
      const html = typesetMath(math, katex);
      if (!html) return token.raw;
      return createElement('span', {
        className: math.display ? 'reply-equation' : 'reply-notation',
        dangerouslySetInnerHTML: { __html: html },
      });
    }
    const node = token as MarkedToken;
    switch (node.type) {
      case 'space':
      case 'def':
        return null;
      case 'paragraph':
        return element('p', renderTokens(node.tokens, preview));
      case 'text':
        // Decode the original spelling exactly once: the lexer may already
        // decode numeric references in `text`, but retain named references.
        return node.tokens ? renderTokens(node.tokens, preview) : decodeHTMLStrict(node.raw);
      case 'escape':
        return node.text;
      case 'strong':
      case 'em':
      case 'del':
        return element(node.type, renderTokens(node.tokens, preview));
      case 'heading':
        return element(`h${Math.max(1, Math.min(6, node.depth))}`, renderTokens(node.tokens, preview));
      case 'br':
        return element('br', null);
      case 'hr':
        return element('hr', null);
      case 'codespan':
        return element('code', node.text);
      case 'code':
        // Preserve indentation and interior blank lines exactly, including an
        // unfinished fence. Never trim token fragments or syntax-highlight HTML.
        return element('pre', element('code', node.text), { tabIndex: 0 });
      case 'blockquote':
        return element('blockquote', renderTokens(node.tokens, preview));
      case 'list':
        return element(node.ordered ? 'ol' : 'ul', node.items.map((item, index) =>
          element('li', [
            item.task ? (item.checked ? '☑ ' : '☐ ') : null,
            renderTokens(item.tokens, preview),
          ], { key: index })), node.ordered ? { start: typeof node.start === 'number' ? node.start : 1 } : {});
      case 'link': {
        const href = safeLink(node.autolink ? node.href : decodeHTMLStrict(node.href));
        const label = node.autolink ? node.text : renderTokens(node.tokens, preview);
        return href
          ? element('a', label, { href, rel: 'noreferrer noopener', title: node.title ? decodeHTMLStrict(node.title) : undefined })
          : element('span', label);
      }
      case 'image': {
        const src = preview(node.href);
        if (src) return element('img', null, {
          src, alt: decodeHTMLStrict(node.text || 'Image preview'),
          className: 'chat-image-preview', loading: 'lazy', decoding: 'async',
        });
        return element('span', `[Image: ${node.text || 'image'}]`);
      }
      case 'html':
        // The model is untrusted. Literal HTML remains escaped Octane text.
        return element(node.block ? 'p' : 'span', node.text);
      case 'table':
        return element('div', element('table', [
          element('thead', element('tr', node.header.map((cell, index) => tableCell(cell, true, index, preview))), { key: 'head' }),
          element('tbody', node.rows.map((row, index) => element('tr', row.map((cell, cellIndex) => tableCell(cell, false, cellIndex, preview)), { key: index })), { key: 'body' }),
        ]), { className: 'response-table', role: 'region', 'aria-label': 'Response table', tabIndex: 0 });
      default:
        return token.raw;
    }
}

export function markdownContent(text: string, preview: Preview): OctaneNode {
  // Parsing the complete body removes presentation-only blank-line tokens. Raw
  // runtime/state/inspector text is never rewritten, and code whitespace survives.
  try {
    return renderTokens(markdown.lexer(text), preview);
  } catch {
    return element('p', text, { className: 'response-plain-text' });
  }
}

export function ResponseMarkdown({ text, contentRef, imageContext }: { text: string; contentRef?: { current: HTMLDivElement | null }; imageContext?: ImageContext }): ElementDescriptor {
  return element('div', markdownContent(text, previews(imageContext)), { className: 'assistant-copy', ref: contentRef });
}
