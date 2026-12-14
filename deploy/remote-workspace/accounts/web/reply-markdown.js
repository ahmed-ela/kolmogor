import katex from 'katex';
import { matchDisplay, matchMath, typesetMath } from './reply-math.js';
import MarkdownIt from 'markdown-it';
import { isSameOriginChatImageUrl, renderSafeReplyImageMarkup } from './chat-images.js';

const markdown = new MarkdownIt({ html: false, linkify: true });
markdown.block.ruler.before('fence', 'replyDisplay', (state, start, end, silent) => {
  if (state.sCount[start] - state.blkIndent >= 4) return false;
  const pos = state.bMarks[start] + state.tShift[start];
  const math = matchDisplay(state.src, pos, state.eMarks[end - 1]);
  if (!math) return false;
  if (silent) return true;
  let next = start + 1;
  while (next < end && state.eMarks[next - 1] < pos + math.raw.length) next++;
  const token = state.push('replyMath', 'span', 0);
  token.meta = math;
  token.map = [start, next];
  token.block = true;
  state.line = next;
  return true;
}, { alt: ['paragraph', 'reference', 'blockquote', 'list'] });
markdown.inline.ruler.before('escape', 'replyMath', (state, silent) => {
  const math = matchMath(state.src, state.pos, state.posMax);
  if (!math) return false;
  if (!silent) state.push('replyMath', 'span', 0).meta = math;
  state.pos += math.raw.length;
  return true;
});
markdown.renderer.rules.replyMath = (tokens, index) => {
  const math = tokens[index].meta;
  const html = typesetMath(math, katex);
  if (!html) return markdown.utils.escapeHtml(math.raw);
  const className = math.display ? 'reply-equation' : 'reply-notation';
  return '<span class="' + className + '">' + html + '</span>';
};
markdown.validateLink = (href) => {
  if (isSameOriginChatImageUrl(href)) return true;
  if (!/^https?:\/\//i.test(href)) return false;
  try {
    const url = new URL(href);
    return !url.username && !url.password;
  } catch {
    return false;
  }
};
markdown.renderer.rules.link_open = (tokens, index, options, env, renderer) => {
  tokens[index].attrSet('rel', 'noopener noreferrer');
  tokens[index].attrSet('target', '_blank');
  return renderer.renderToken(tokens, index, options);
};
// Render authenticated same-origin chat images inline while blocking third-party image fetches.
markdown.renderer.rules.image = (tokens, index, options, env, renderer) => {
  const token = tokens[index];
  const src = token.attrGet('src') || '';
  const alt = renderer.renderInlineAsText(token.children, options, env).trim();
  return renderSafeReplyImageMarkup(src, alt);
};
markdown.renderer.rules.table_open = () => '<div class="reply-table" role="region" aria-label="Response table" tabindex="0"><table>\n';
markdown.renderer.rules.table_close = () => '</table></div>\n';

export function renderReply(element, text) {
  try {
    // HTML input is disabled. Only the renderer supplies markup.
    element.innerHTML = markdown.render(text);
    element.className = 'reply-markdown';
  } catch {
    element.className = '';
    element.textContent = text;
  }
}
