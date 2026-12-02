import RFB from '@novnc/novnc';
export function view(target, password, disconnected, profile = 'primary') {
  const url = new URL('/api/display', location.origin);
  url.searchParams.set('profile', profile);
  url.protocol = location.protocol === 'https:' ? 'wss:' : 'ws:';
  const rfb = new RFB(target, url.href, { credentials: { password } });
  rfb.scaleViewport = true;
  rfb.clipViewport = false;
  rfb.addEventListener('disconnect', disconnected, { once: true });
  return () => rfb.disconnect();
}
