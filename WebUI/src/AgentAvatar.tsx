import { Icon } from './Icon';
import type { AppSnapshot } from './types';

export function agentAvatarURL(snapshot: AppSnapshot, id: string): string | undefined {
  return snapshot.agentAvatars?.[id] ?? snapshot.agentAvatars?.[id.toLowerCase()];
}

export function AgentAvatar({ src, size = 20, fullSizeGlyph = false }: { src?: string; size?: number; fullSizeGlyph?: boolean }) {
  const style = { width: `${size}px`, height: `${size}px` };
  if (src) {
    return <img className="agent-avatar agent-avatar-img" src={src} alt="" style={style} />;
  }
  return (
    <span className="agent-avatar agent-avatar-default" aria-hidden="true" style={style}>
      <Icon name="bot" size={fullSizeGlyph ? size : Math.max(11, Math.round(size * 0.65))} />
    </span>
  );
}
