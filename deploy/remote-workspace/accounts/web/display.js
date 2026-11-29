import RFB from '@novnc/novnc';
export function view(target, password, disconnected, profile = 'primary', mobileRoute, inset = 0, connected) {
  const url = new URL(mobileRoute || '/api/display', location.origin);
  const viewId = mobileRoute && crypto.randomUUID();
  const size = () => ({width:Math.max(240,Math.min(800,target.clientWidth)),height:Math.max(140,Math.min(900,target.clientHeight))});
  if (mobileRoute) {
    const {width,height} = size();
    url.searchParams.set('width',width);
    url.searchParams.set('height',height);
    url.searchParams.set('view',viewId);
  } else url.searchParams.set('profile', profile);
  url.protocol = location.protocol === 'https:' ? 'wss:' : 'ws:';
  let surface = target;
  if (mobileRoute && Number.isInteger(inset) && inset>0 && inset<=240) {
    surface = document.createElement('div');
    surface.style.cssText = 'width:100%;height:calc(100% + '+inset+'px);transform:translateY(-'+inset+'px)';
    target.replaceChildren(surface);
  }
  const rfb = new RFB(surface, url.href, { credentials: { password } });
  rfb.scaleViewport = !mobileRoute;
  rfb.clipViewport = Boolean(mobileRoute);
  const events = new AbortController();
  if (connected) rfb.addEventListener('connect',connected,{once:true,signal:events.signal});
  let observer, timer, lastSize = size(), pending = false;
  if (mobileRoute) {
    async function sync() {
      if (events.signal.aborted || pending) return;
      const {width,height} = size();
      if (lastSize.width===width && lastSize.height===height) return;
      pending = true;
      let retry=false;
      try {
        const res = await fetch(mobileRoute+'/size',{method:'POST',body:new URLSearchParams({width,height,view:viewId}),signal:events.signal});
        if (res.ok) lastSize={width,height};
        retry=res.status===429;
      } catch { /* A closed viewer has no viewport to update. */ }
      finally { pending=false; }
      if (!events.signal.aborted && (retry || size().width!==width || size().height!==height))
        timer=setTimeout(sync,250);
    }
    rfb.addEventListener('connect',()=>{
      observer=new ResizeObserver(()=>{clearTimeout(timer);timer=setTimeout(sync,220);});
      observer.observe(target);
    },{once:true,signal:events.signal});
  }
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
    observer?.disconnect();
    clearTimeout(timer);
    const canvas = target.querySelector('canvas');
    if (canvas && canvas === document.activeElement) canvas.blur();
  };
  rfb.addEventListener('disconnect',event => { stop(); disconnected(event); }, {once:true});
  return () => { stop(); rfb.disconnect(); };
}
