import type { AppSnapshot } from './types';

// One lane per WebView. The native side is authoritative; offsets cannot be
// guessed across navigation, recovery, a replaced item or a lost frame.
export class LiveReplyChannel {
  private revision = -1;
  private task?: string;
  private entries = new Map<string, { body: string; bytes: number }>();
  private encoder = new TextEncoder();
  private listeners = new Set<(task: string, item: string, text: string, reset: boolean) => void>();

  baseline(s: AppSnapshot) {
    const task = s.tasks.find(t => t.id === s.selectedTaskID);
    const old = this.task === task?.id ? this.entries : undefined;
    this.revision = s.revision;
    this.task = task?.id;
    this.entries = new Map();
    if (!task) return;
    for (const entry of task.entries) {
      if (entry.kind !== 'assistant' || !entry.isStreaming) continue;
      const previous = old?.get(entry.id);
      if (previous?.body === entry.body) { this.entries.set(entry.id, previous); continue; }
      this.entries.set(entry.id, { body: entry.body, bytes: this.encoder.encode(entry.body).length });
      if (previous) {
        const reset = !entry.body.startsWith(previous.body);
        for (const fn of this.listeners) fn(task.id, entry.id, reset ? entry.body : entry.body.slice(previous.body.length), reset);
      }
    }
  }
  body(task: string, item: string) {
    return task === this.task ? this.entries.get(item)?.body : undefined;
  }
  append(revision: number, task: string, item: string, offset: number, delta: string) {
    const c = this.entries.get(item);
    if (!c || this.revision !== revision || this.task !== task || c.bytes !== offset ||
        typeof delta !== 'string' || !delta) return false;
    c.body += delta;
    c.bytes += this.encoder.encode(delta).length;
    for (const fn of this.listeners) fn(task, item, delta, false);
    return true;
  }
  listen(fn: (task: string, item: string, delta: string, reset: boolean) => void) {
    this.listeners.add(fn);
    return () => { this.listeners.delete(fn); };
  }
}
export const liveReply = new LiveReplyChannel();

// Find paragraph boundaries without rescanning a growing answer. A fence
// containing blank lines stays together, even if its delimiter spans deltas.
export class MarkdownBoundary {
  private line = '';
  private fence = '';
  consume(delta: string): number {
    let from = 0, last = 0, nl: number;
    while ((nl = delta.indexOf('\n', from)) !== -1) {
      this.line += delta.slice(from, nl);
      const fence = /^ {0,3}([\x60]{3,}|~{3,})(.*)$/.exec(this.line.trimEnd());
      if (this.fence) {
        if (fence && fence[1].startsWith(this.fence) && !fence[2].trim()) this.fence = '';
      } else if (fence) this.fence = fence[1];
      else if (!this.line.trim()) last = nl + 1;
      from = nl + 1;
      this.line = '';
    }
    this.line += delta.slice(from);
    return last;
  }
}
