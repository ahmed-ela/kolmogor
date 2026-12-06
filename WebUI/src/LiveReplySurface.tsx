import { createRoot, useLayoutEffect, useRef } from 'octane';
import { liveReply, MarkdownBoundary } from './liveReply';
import { buildImagePreviewRoots, markdownContent, previews } from './ResponseMarkdown';

// This subtree owns only the currently streaming answer. Keystrokes and
// deltas never reconcile the workspace; completed Markdown segments stay put.
// The original whole-document renderer takes over on authoritative completion
// (including cross-block constructs such as forward reference definitions).
export function LiveReplySurface({ task, item, body, plain, workspace, artifactDirectory, contentRef }: {
  task: string; item: string; body: string; plain?: boolean; workspace?: string; artifactDirectory?: string; contentRef?: { current: HTMLDivElement | null };
}) {
  const local = useRef<HTMLDivElement | null>(null);
  const ref = contentRef ?? local;
  const rootsRef = useRef<string[]>([]);
  rootsRef.current = buildImagePreviewRoots(workspace, artifactDirectory);
  useLayoutEffect(() => {
    const el = ref.current;
    if (!el) return;
    const para = document.createElement(plain ? 'span' : 'p');
    para.className = 'response-plain-text';
    let tail = document.createTextNode('');
    para.append(tail);
    el.append(para);
    const roots: ReturnType<typeof createRoot>[] = [];
    let boundary = new MarkdownBoundary();
    const context = location.protocol === 'localcodex-app:'
      ? { task, entry: item, roots: () => rootsRef.current }
      : undefined;
    let preview = previews(context);
    const append = (delta: string) => {
      const cut = plain ? 0 : boundary.consume(delta);
      const sel = document.getSelection();
      if (!cut || (sel && !sel.isCollapsed && sel.containsNode(para, true))) {
        tail.appendData(delta);
        return;
      }
      const sealed = tail.data + delta.slice(0, cut);
      const block = document.createElement('div');
      block.className = 'live-markdown-segment';
      el.insertBefore(block, para);
      const root = createRoot(block);
      roots.push(root);
      const content = markdownContent(sealed, preview);
      root.render(() => <>{content}</>);
      tail = document.createTextNode(delta.slice(cut));
      para.replaceChildren(tail);
    };
    append(liveReply.body(task, item) ?? body);
    const off = liveReply.listen((t, id, text, reset) => {
      if (t !== task || id !== item) return;
      if (reset) {
        for (const root of roots.splice(0)) root.unmount();
        el.replaceChildren(para);
        tail.data = '';
        boundary = new MarkdownBoundary();
        preview = previews(context);
      }
      append(text);
    });
    return () => { off(); for (const root of roots) root.unmount(); el.replaceChildren(); };
  }, [task, item, plain]);
  return <div className={plain ? 'inspector-event-copy' : 'assistant-copy'} ref={ref} />;
}
