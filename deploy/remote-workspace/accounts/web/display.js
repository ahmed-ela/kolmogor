import RFB from '@novnc/novnc';
export function view(target, password, disconnected, profile = 'primary', mobileRoute) {
  const url = new URL(mobileRoute || '/api/display', location.origin);
  if (mobileRoute) {
    url.searchParams.set('width',Math.max(240,Math.min(800,target.clientWidth)));
    url.searchParams.set('height',Math.max(200,Math.min(900,target.clientHeight)));
  } else url.searchParams.set('profile', profile);
  url.protocol = location.protocol === 'https:' ? 'wss:' : 'ws:';
  const rfb = new RFB(target, url.href, { credentials: { password } });
  rfb.scaleViewport = !mobileRoute;
  rfb.clipViewport = Boolean(mobileRoute);
  rfb.addEventListener('disconnect', disconnected, { once: true });
  return () => rfb.disconnect();
}
