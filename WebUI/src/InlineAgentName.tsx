import { useLayoutEffect, useRef, useState } from 'octane';
import type { NativeAction } from './types';

type Post = (action: NativeAction) => void;

export function InlineAgentName({ id, original, post, done }: {
  id: string; original: string; post: Post; done: () => void;
}) {
  const field = useRef<HTMLInputElement | null>(null);
  const settled = useRef(false);
  useLayoutEffect(() => {
    const input = field.current;
    if (!input) return;
    input.value = original;
    input.focus({ preventScroll: true });
    input.select();
  }, []);
  const finish = (save: boolean) => {
    if (settled.current) return;
    settled.current = true;
    const name = field.current?.value.trim();
    if (save && name && name !== original && new TextEncoder().encode(name).length <= 256) {
      post({ action: 'renameAgent', taskID: id, name });
    }
    done();
  };
  return <input ref={field} type="text" className="inline-agent-name" aria-label="Rename agent" maxLength={256}
    autoComplete="off" onBlur={() => finish(true)} onKeyDown={event => {
      if (event.isComposing || event.keyCode === 229 || !['Enter', 'Escape'].includes(event.key)) return;
      event.preventDefault();
      event.stopPropagation();
      finish(event.key === 'Enter');
    }} />;
}

export function ThreadTitle({ id, name, post }: { id: string; name: string; post: Post }) {
  const target = useRef<HTMLSpanElement | null>(null);
  const [original, setOriginal] = useState<string | null>(null);
  // The rest of the native title bar is a window drag target, not WebKit content.
  useLayoutEffect(() => {
    const node = target.current;
    if (!node || !window.webkit?.messageHandlers?.localCodex) return;
    const publish = () => {
      const { x, y, width, height } = node.getBoundingClientRect();
      post({ action: 'threadTitleBounds', taskID: id, rect: { x, y, width, height } });
    };
    const observer = new ResizeObserver(publish);
    observer.observe(node);
    const toolbar = node.closest('header');
    if (toolbar) observer.observe(toolbar);
    publish();
    return () => {
      observer.disconnect();
      post({ action: 'threadTitleBounds', taskID: id });
    };
  }, [id]);
  return <span ref={target} className="thread-title-target">
    {original !== null ? <InlineAgentName id={id} original={original} post={post} done={() => setOriginal(null)} />
      : <button type="button" className="thread-title" title="Double-click to rename agent"
          onDoubleClick={() => setOriginal(name)} onClick={event => { if (!event.detail) setOriginal(name); }}>
          <strong>{name}</strong>
        </button>}
  </span>;
}
