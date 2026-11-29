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
  const events = new AbortController();
  if (mobileRoute && navigator.maxTouchPoints > 0) {
    rfb.addEventListener('connect',() => {
      const canvas = target.querySelector('canvas');
      canvas?.setAttribute('role','application');
      canvas?.setAttribute('aria-label','Workspace browser');
    },{once:true,signal:events.signal});
    // WebKit shows the system keyboard only for an editable view focused by a user
    // gesture. Let noVNC handle keys on its actual canvas, over the existing RFB session.
    target.addEventListener('touchstart',event => {
      const canvas = event.target;
      if (!(canvas instanceof HTMLCanvasElement) || event.touches.length !== 1) return;
      canvas.contentEditable = 'true';
      canvas.inputMode = 'numeric';
      canvas.spellcheck = false;
      canvas.setAttribute('autocapitalize','off');
      canvas.setAttribute('autocorrect','off');
      canvas.focus({preventScroll:true});
    },{capture:true,passive:true,signal:events.signal});
    // The canvas paints the remote page. Never accumulate text in its fallback DOM.
    target.addEventListener('beforeinput',event=>event.preventDefault(),{signal:events.signal});
  }
  const stop = () => {
    events.abort();
    const canvas = target.querySelector('canvas');
    if (canvas && canvas === document.activeElement) canvas.blur();
  };
  rfb.addEventListener('disconnect',event => { stop(); disconnected(event); }, {once:true});
  return () => { stop(); rfb.disconnect(); };
}
