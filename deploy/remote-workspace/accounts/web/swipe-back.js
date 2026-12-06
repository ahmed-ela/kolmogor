export const EDGE_ZONE_PX = 36;
export const LOCK_SLOP_PX = 10;
export const HORIZONTAL_BIAS = 1.25;
export const MIN_COMPLETE_RATIO = 0.25;
export const MAX_COMPLETE_PX = 84;
export const MIN_COMPLETE_PX = 48;
export const FLICK_VELOCITY_PX_PER_MS = 0.45;
export const FLICK_MIN_PX = 28;
export const BACK_COOLDOWN_MS = 380;

export function shouldStartEdgeSwipe({ startX, touchCount = 1, canGoBack = false, blocked = false }) {
  if (!canGoBack || blocked) return false;
  if (touchCount !== 1) return false;
  return Number.isFinite(startX) && startX >= 0 && startX <= EDGE_ZONE_PX;
}

export function classifyEdgeSwipeMove({ dx, dy }) {
  const absX = Math.abs(dx);
  const absY = Math.abs(dy);
  if (Math.hypot(dx, dy) < LOCK_SLOP_PX) return 'pending';
  if (dx > 0 && absX > absY * HORIZONTAL_BIAS) return 'horizontal';
  return 'cancel';
}

export function shouldCompleteEdgeSwipe({ dx, velocityX = 0, viewportWidth = 390 }) {
  if (!Number.isFinite(dx) || dx <= 0) return false;
  const width = Number.isFinite(viewportWidth) && viewportWidth > 0 ? viewportWidth : 390;
  const threshold = Math.min(MAX_COMPLETE_PX, Math.max(MIN_COMPLETE_PX, width * MIN_COMPLETE_RATIO));
  if (dx >= threshold) return true;
  return Number.isFinite(velocityX) && velocityX >= FLICK_VELOCITY_PX_PER_MS && dx >= FLICK_MIN_PX;
}

function isSwipeBlocked(target, stopAt) {
  let el = target && target.nodeType === 1 ? target : target?.parentElement || null;
  while (el && el !== stopAt) {
    const tag = el.tagName?.toUpperCase?.() || '';
    if (tag === 'CANVAS' || el.hasAttribute?.('data-no-edge-swipe')) return true;
    if (tag === 'INPUT' && (el.type === 'range' || el.getAttribute?.('type') === 'range')) return true;
    if (
      typeof el.scrollWidth === 'number' &&
      typeof el.clientWidth === 'number' &&
      typeof el.scrollLeft === 'number' &&
      el.scrollWidth > el.clientWidth + 2 &&
      el.scrollLeft > 0
    ) {
      return true;
    }
    el = el.parentElement;
  }
  return false;
}

function prefersReducedMotion() {
  try {
    return Boolean(typeof window !== 'undefined' && window.matchMedia?.('(prefers-reduced-motion: reduce)')?.matches);
  } catch {
    return false;
  }
}

export function createEdgeSwipeBackController({
  root = typeof document !== 'undefined' ? document : null,
  getTarget,
  canGoBack,
  onBack,
  getViewportWidth = () => (typeof window !== 'undefined' ? window.innerWidth : 390),
  now = () => Date.now(),
}) {
  let state = null;
  let lastTriggeredAt = -Infinity;
  let resetTimer = null;

  function clearTargetStyles(target) {
    if (!target) return;
    target.classList?.remove?.('is-edge-swiping');
    if (target.style) {
      target.style.transition = '';
      target.style.transform = '';
    }
  }

  function animateSnapBack(target) {
    if (!target) return;
    if (prefersReducedMotion() || !target.style) {
      clearTargetStyles(target);
      return;
    }
    target.style.transition = 'transform 180ms cubic-bezier(.22, 1, .36, 1)';
    target.style.transform = 'translate3d(0, 0, 0)';
    clearTimeout(resetTimer);
    const done = () => {
      clearTimeout(resetTimer);
      target.removeEventListener?.('transitionend', done);
      clearTargetStyles(target);
    };
    target.addEventListener?.('transitionend', done, { once: true });
    resetTimer = setTimeout(done, 220);
  }

  function invokeBack(sourceTarget = null) {
    const t = now();
    if (t - lastTriggeredAt < BACK_COOLDOWN_MS) return false;
    if (!canGoBack?.()) return false;
    lastTriggeredAt = t;
    clearTimeout(resetTimer);
    clearTargetStyles(sourceTarget || getTarget?.());
    try {
      const active = typeof document !== 'undefined' ? document.activeElement : null;
      if (active && typeof active.blur === 'function' && active !== document.body) {
        active.blur();
      }
      const usagePopover = typeof document !== 'undefined' ? document.getElementById('usage-detail') : null;
      if (usagePopover && usagePopover.matches?.(':popover-open') && typeof usagePopover.hidePopover === 'function') {
        usagePopover.hidePopover();
      }
    } catch {}
    onBack?.();
    return true;
  }

  function handleTouchStart(event) {
    const touches = event.touches;
    if (!touches || touches.length !== 1) {
      if (state) {
        animateSnapBack(state.target);
        state = null;
      }
      return;
    }
    const touch = touches[0];
    const ok = shouldStartEdgeSwipe({
      startX: touch.clientX,
      touchCount: touches.length,
      canGoBack: Boolean(canGoBack?.()),
      blocked: isSwipeBlocked(event.target, root),
    });
    if (!ok) {
      state = null;
      return;
    }
    const target = getTarget?.() || null;
    clearTimeout(resetTimer);
    const t = now();
    state = {
      id: touch.identifier,
      startX: touch.clientX,
      startY: touch.clientY,
      lastX: touch.clientX,
      lastTime: t,
      velocityX: 0,
      locked: false,
      target,
    };
  }

  function findTrackedTouch(touchList, id) {
    if (!touchList) return null;
    for (let i = 0; i < touchList.length; i++) {
      if (touchList[i].identifier === id) return touchList[i];
    }
    return null;
  }

  function handleTouchMove(event) {
    if (!state) return;
    if (event.touches && event.touches.length > 1) {
      if (state.locked) animateSnapBack(state.target);
      state = null;
      return;
    }
    const touch = findTrackedTouch(event.touches, state.id);
    if (!touch) return;
    const dx = touch.clientX - state.startX;
    const dy = touch.clientY - state.startY;
    if (!state.locked) {
      const decision = classifyEdgeSwipeMove({ dx, dy });
      if (decision === 'pending') return;
      if (decision === 'cancel') {
        state = null;
        return;
      }
      state.locked = true;
      if (state.target && !prefersReducedMotion()) {
        state.target.classList?.add?.('is-edge-swiping');
        if (state.target.style) state.target.style.transition = 'none';
      }
    }
    if (event.cancelable) event.preventDefault();
    const t = now();
    const dt = t - state.lastTime;
    if (dt > 0) {
      const instant = (touch.clientX - state.lastX) / dt;
      state.velocityX = state.velocityX * 0.35 + instant * 0.65;
    }
    state.lastX = touch.clientX;
    state.lastTime = t;
    const clampedDx = Math.max(0, Math.min(getViewportWidth(), dx));
    if (state.target?.style && !prefersReducedMotion()) {
      state.target.style.transform = `translate3d(${clampedDx}px, 0, 0)`;
    }
  }

  function handleTouchEnd(event) {
    if (!state) return;
    const current = state;
    const touch = findTrackedTouch(event.changedTouches, current.id);
    state = null;
    if (!current.locked) return;
    const endX = touch ? touch.clientX : current.lastX;
    const dx = endX - current.startX;
    const sinceLastMove = now() - current.lastTime;
    let releaseVelocity = current.velocityX;
    if (sinceLastMove > 70) {
      releaseVelocity = sinceLastMove > 0 ? Math.max(0, (endX - current.lastX) / sinceLastMove) : 0;
    }
    const shouldBack = shouldCompleteEdgeSwipe({
      dx,
      velocityX: releaseVelocity,
      viewportWidth: getViewportWidth(),
    });
    if (shouldBack) {
      invokeBack(current.target);
    } else {
      animateSnapBack(current.target);
    }
  }

  function handleTouchCancel() {
    if (!state) return;
    const current = state;
    state = null;
    if (current.locked) animateSnapBack(current.target);
  }

  if (root?.addEventListener) {
    root.addEventListener('touchstart', handleTouchStart, { passive: true });
    root.addEventListener('touchmove', handleTouchMove, { passive: false });
    root.addEventListener('touchend', handleTouchEnd, { passive: true });
    root.addEventListener('touchcancel', handleTouchCancel, { passive: true });
  }

  return {
    triggerFromNative() {
      if (state?.locked) {
        clearTargetStyles(state.target);
        state = null;
      }
      return invokeBack();
    },
    destroy() {
      clearTimeout(resetTimer);
      if (state?.target) clearTargetStyles(state.target);
      state = null;
      if (root?.removeEventListener) {
        root.removeEventListener('touchstart', handleTouchStart);
        root.removeEventListener('touchmove', handleTouchMove);
        root.removeEventListener('touchend', handleTouchEnd);
        root.removeEventListener('touchcancel', handleTouchCancel);
      }
    },
  };
}
