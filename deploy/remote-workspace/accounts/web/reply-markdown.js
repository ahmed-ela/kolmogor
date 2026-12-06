import MarkdownIt from 'markdown-it';

const sameOriginChatImage = /^\/api\/chats\/images\/[a-f0-9]{8}-[a-f0-9]{4}-[a-f0-9]{4}-[a-f0-9]{4}-[a-f0-9]{12}$/i;

const markdown = new MarkdownIt({ html: false, linkify: true });
markdown.validateLink = (href) => {
  if (sameOriginChatImage.test(href)) return true;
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
  if (sameOriginChatImage.test(src)) {
    const safeSrc = markdown.utils.escapeHtml(src);
    const safeAlt = markdown.utils.escapeHtml(alt || 'Image preview');
    return (
      `<span class="reply-image-wrap">` +
      `<button type="button" class="reply-image-btn" data-image-url="${safeSrc}" data-image-alt="${safeAlt}" aria-label="View ${safeAlt}">` +
      `<img class="reply-image-preview" src="${safeSrc}" alt="${safeAlt}" loading="lazy" decoding="async">` +
      `</button></span>`
    );
  }
  return markdown.utils.escapeHtml(alt);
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
