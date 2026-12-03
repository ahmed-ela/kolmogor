import { useEffect, useLayoutEffect, useRef, useState } from 'octane';

type Group = { nodes: Text[]; starts: number[]; hits: number[]; size: number };
const activeKey = 'agent-find-active', allKey = 'agent-find-matches';

// Group adjacent inline runs so a phrase can span Markdown emphasis or a link,
// but not unrelated paragraphs, hidden disclosures, or message actions.
function scan(root: HTMLElement, query: string): Group[] {
  const pattern = new RegExp(query.replace(/[.*+?^$\x7b\x7d()|[\]\\]/g, '\\$&'), 'giu');
  const groups: Group[] = [];
  let block: Element | null = null, nodes: Text[] = [], starts: number[] = [], pieces: string[] = [], length = 0;
  const flush = () => {
    const text = pieces.join(''), hits: number[] = [];
    pattern.lastIndex = 0;
    for (let m = pattern.exec(text); m; m = pattern.exec(text)) hits.push(m.index);
    if (hits.length) groups.push({ nodes, starts, hits, size: query.length });
    nodes = []; starts = []; pieces = []; length = 0;
  };
  const walker = document.createTreeWalker(root, NodeFilter.SHOW_TEXT);
  for (let n = walker.nextNode() as Text | null; n; n = walker.nextNode() as Text | null) {
    const e = n.parentElement;
    if (!e || !n.length || e.closest('[hidden], [inert], [aria-hidden="true"], .sr-only, button, svg, .message-actions, .empty-conversation')) continue;
    const closed = e.closest('details:not([open])');
    if (closed && !closed.querySelector(':scope > summary')?.contains(e)) continue;
    const parent = e.closest('p, li, pre, td, th, h1, h2, h3, h4, h5, h6, summary, div, article');
    if (parent !== block) { flush(); block = parent; }
    starts.push(length); length += n.length; nodes.push(n); pieces.push(n.data);
  }
  flush();
  return groups;
}
function rangeAt(group: Group, i: number): Range {
  const start = group.hits[i], end = start + group.size;
  const point = (offset: number) => {
    let lo = 0, hi = group.starts.length;
    while (lo + 1 < hi) { const mid = (lo + hi) >>> 1; if (group.starts[mid] <= offset) lo = mid; else hi = mid; }
    return lo;
  };
  const a = point(start), b = point(end - 1), range = document.createRange();
  range.setStart(group.nodes[a], start - group.starts[a]);
  range.setEnd(group.nodes[b], end - group.starts[b]);
  return range;
}

export function ChatFind({ taskID, content }: { taskID: string; content: { current: HTMLDivElement | null } }) {
  const [open, setOpen] = useState(false);
  const [label, setLabel] = useState('');
  const field = useRef<HTMLInputElement | null>(null);
  const previous = useRef<HTMLElement | null>(null);
  const step = useRef<(direction: number) => void>(() => {});
  useEffect(() => {
    const show = (event: Event) => {
      if ((event as CustomEvent).detail !== taskID || document.querySelector('dialog[open]')) return;
      if (field.current) { field.current.focus(); field.current.select(); return; }
      previous.current = document.activeElement as HTMLElement | null;
      setOpen(true);
    };
    document.addEventListener('kolmogor-find-in-chat', show);
    const hide = () => setOpen(false);
    document.addEventListener('kolmogor-end-chat-find', hide);
    return () => {
      document.removeEventListener('kolmogor-find-in-chat', show);
      document.removeEventListener('kolmogor-end-chat-find', hide);
    };
  }, [taskID]);
  useLayoutEffect(() => {
    const input = field.current, root = content.current;
    if (!open || !input || !root) return;
    input.focus({ preventScroll: true });
    let groups: Group[] = [], index = 0, count = 0, dirty = false;
    // A streaming reply invalidates its own row, not thousands of older messages.
    let cached = new WeakMap<Element, Group[]>();
    let query = '', timer: number | undefined;
    const paint = (scroll: boolean) => {
      CSS.highlights.delete(activeKey);
      let remaining = index;
      for (const group of groups) {
        if (remaining >= group.hits.length) { remaining -= group.hits.length; continue; }
        const range = rangeAt(group, remaining);
        CSS.highlights.set(activeKey, new Highlight(range));
        if (scroll) {
          const scroller = root.parentElement!, box = scroller.getBoundingClientRect(), match = range.getBoundingClientRect();
          if (match.top < box.top || match.bottom > box.bottom) scroller.scrollTop += match.top - box.top - box.height / 2;
        }
        break;
      }
      setLabel(query ? count ? (index + 1) + ' of ' + count : 'No matches' : '');
    };
    const refresh = (scroll: boolean) => {
      clearTimeout(timer); dirty = false;
      if (input.value !== query) { index = 0; cached = new WeakMap(); }
      query = input.value;
      groups = query ? Array.from(root.children).flatMap(row => {
        let matches = cached.get(row);
        if (!matches) { matches = scan(row as HTMLElement, query); cached.set(row, matches); }
        return matches;
      }) : [];
      count = groups.reduce((sum, group) => sum + group.hits.length, 0);
      index = Math.max(0, Math.min(index, count - 1));
      const visible = new Highlight();
      for (const group of groups) {
        if (visible.size >= 200) break;
        for (let i = 0; i < group.hits.length && visible.size < 200; i++) visible.add(rangeAt(group, i));
      }
      CSS.highlights.set(allKey, visible);
      paint(scroll);
    };
    step.current = direction => {
      if (query !== input.value) { refresh(true); if (direction > 0) return; }
      else if (dirty) refresh(false);
      if (count) { index = (index + direction + count) % count; paint(true); }
    };
    const changed = () => { clearTimeout(timer); dirty = true; timer = window.setTimeout(() => refresh(true), 80); };
    const observer = new MutationObserver(records => {
      if (!input.value) return;
      for (const record of records) {
        let row = record.target instanceof Element ? record.target : record.target.parentElement;
        while (row && row !== root && row.parentElement !== root) row = row.parentElement;
        if (row && row !== root) cached.delete(row);
      }
      if (dirty) return;
      dirty = true; timer = window.setTimeout(() => refresh(false), 350);
    });
    observer.observe(root, { subtree: true, childList: true, characterData: true, attributes: true, attributeFilter: ['open', 'hidden'] });
    input.addEventListener('input', changed);
    setLabel('');
    return () => {
      observer.disconnect(); clearTimeout(timer); input.removeEventListener('input', changed);
      step.current = () => {};
      CSS.highlights.delete(allKey); CSS.highlights.delete(activeKey);
    };
  }, [open, taskID]);
  const close = () => {
    setOpen(false);
    if (previous.current?.isConnected) previous.current.focus({ preventScroll: true });
  };
  return open ? <div className="chat-find" role="search" aria-label="Find in conversation" onKeyDown={event => {
    if (event.isComposing) return;
    if (event.key === 'Escape') { event.preventDefault(); event.stopPropagation(); close(); }
    else if ((event.key === 'Enter' && event.target === field.current) || (event.metaKey && event.key.toLowerCase() === 'g')) {
      event.preventDefault(); event.stopPropagation(); step.current(event.shiftKey ? -1 : 1);
    }
  }}>
    <input ref={field} type="text" aria-label="Find in conversation" placeholder="Find in conversation" autoComplete="off" />
    <span aria-live="polite">{label}</span>
    <button aria-label="Previous match" onClick={() => step.current(-1)}>↑</button>
    <button aria-label="Next match" onClick={() => step.current(1)}>↓</button>
    <button aria-label="Close Find" onClick={close}>×</button>
  </div> : null;
}
