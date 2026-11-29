import MarkdownIt from 'markdown-it';

const markdown = new MarkdownIt({ html: false, linkify: true });
markdown.validateLink = (href) => {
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
// A reply can describe an image without making a network request on the reader's behalf.
markdown.renderer.rules.image = (tokens, index, options, env, renderer) =>
  markdown.utils.escapeHtml(renderer.renderInlineAsText(tokens[index].children, options, env));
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
