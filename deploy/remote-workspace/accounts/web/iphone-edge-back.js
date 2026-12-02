// Commit Back on finger-up so reversing the swipe leaves the current screen open.
export function installEdgeBack(screen, currentBack) {
  let start;
  const cancel = () => { start = undefined; };
  const options = { passive: true, capture: true };
  screen.addEventListener('touchstart', event => {
    cancel();
    const touch = event.touches[0];
    if (event.touches.length !== 1 || touch.clientX > 24 || window.visualViewport?.scale > 1) return;
    if (event.target.closest('input, textarea, select, [contenteditable], pre, table, .browser-display')) return;
    if (!window.getSelection()?.isCollapsed) return;
    const back = currentBack();
    if (back) start = { ...back, id: touch.identifier, x: touch.clientX, y: touch.clientY };
  }, options);
  screen.addEventListener('touchmove', event => {
    if (!start) return;
    const touch = event.touches[0];
    if (event.touches.length !== 1 || touch.identifier !== start.id) return cancel();
    const dx = touch.clientX - start.x, dy = Math.abs(touch.clientY - start.y);
    if (dx < -8 || (dy > 10 && dy > dx)) cancel();
  }, options);
  screen.addEventListener('touchend', event => {
    const origin = start;
    cancel();
    if (!origin || event.touches.length) return;
    const touch = event.changedTouches[0];
    if (touch.identifier !== origin.id) return;
    const dx = touch.clientX - origin.x, dy = Math.abs(touch.clientY - origin.y);
    if (dx < Math.min(100, window.innerWidth * 0.25) || dx < 2 * dy) return;
    const back = currentBack();
    if (back?.button === origin.button && back.version === origin.version) back.button.click();
  }, options);
  screen.addEventListener('touchcancel', cancel, options);
  document.addEventListener('visibilitychange', cancel);
}
