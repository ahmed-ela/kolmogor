import RFB from '@novnc/novnc';
export function view(target, password, disconnected, profile = 'primary', mobileRoute, inset = 0, connected, keyboardControls) {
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
      if (!canvas) return;
      canvas.setAttribute('role','application');
      canvas.setAttribute('aria-label','Workspace browser');
      // noVNC snaps successive taps within 50 px to the first tap for desktop
      // double-clicks. Adjacent form controls need each tap at its own position.
      const capture = {capture:true,signal:events.signal};
      let canceled = false;
      canvas.addEventListener('touchstart',() => { canceled = false; },capture);
      canvas.addEventListener('touchcancel',() => { canceled = true; },capture);
      canvas.addEventListener('gesturestart',event => {
        if (event.detail?.type !== 'onetap') return;
        if (canceled) {
          event.stopImmediatePropagation();
          return;
        }
        // noVNC 1.7 has no public knob for its double-tap position adjustment.
        // Clear only its previous-tap timestamp before its normal pointer handler.
        rfb._gestureLastTapTime = null;
      },capture);
      canvas.inputMode = 'numeric';
      canvas.spellcheck = false;
      canvas.setAttribute('autocapitalize','off');
      canvas.setAttribute('autocorrect','off');
      const keyboard = document.createElement('button');
      keyboard.type = 'button';
      keyboard.className = 'btn';
      keyboard.dataset.variant = 'outline';
      keyboard.textContent = 'Keyboard';
      keyboard.setAttribute('aria-pressed','false');
      if (keyboardControls) keyboardControls.prepend(keyboard);
      else target.before(keyboard);
      // A page tap belongs to noVNC. Only the Keyboard button asks WebKit for a
      // numeric keyboard; showing it on touchstart can move a control mid-tap.
      // iOS may blur the canvas between pointerdown and click, which would
      // otherwise turn a request to hide the keyboard into another show.
      let hideOnClick;
      keyboard.addEventListener('pointerdown',event => {
        hideOnClick = canvas.isContentEditable && canvas === document.activeElement;
        event.preventDefault();
      },{signal:events.signal});
      keyboard.addEventListener('pointercancel',() => { hideOnClick = undefined; },{signal:events.signal});
      keyboard.addEventListener('click',() => {
        const hide = hideOnClick ?? (canvas.isContentEditable && canvas === document.activeElement);
        hideOnClick = undefined;
        if (hide) {
          canvas.blur();
          return;
        }
        canvas.blur();
        canvas.contentEditable = 'true';
        canvas.focus({preventScroll:true});
        keyboard.setAttribute('aria-pressed',String(canvas === document.activeElement));
      },{signal:events.signal});
      canvas.addEventListener('blur',() => {
        canvas.removeAttribute('contenteditable');
        keyboard.setAttribute('aria-pressed','false');
      },{signal:events.signal});
      events.signal.addEventListener('abort',() => keyboard.remove(),{once:true});
    },{once:true,signal:events.signal});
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
