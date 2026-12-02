export type MemoryScope = 'agent' | 'shared';
export interface AgentMemories { agent: string[]; shared: string[] }

// Parse only a standalone human composer gesture. Never mine a transcript, a
// forwarded message, a tool result, a queued follow-up, or an assistant reply.
export function memoryCommand(text: string): { scope: MemoryScope; note: string } | null {
  const value = text.trim();
  if (/[\r\n]/.test(value)) return null;
  const command = /^(\/remember-all|\/remember|(?:please )?remember that|remember:)\s+(.+)$/i.exec(value);
  return command ? { scope: command[1].toLowerCase() === '/remember-all' ? 'shared' : 'agent', note: command[2].trim() } : null;
}
