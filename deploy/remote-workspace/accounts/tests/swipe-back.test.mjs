import assert from 'node:assert/strict';
import test from 'node:test';
import {
  BACK_COOLDOWN_MS,
  EDGE_ZONE_PX,
  classifyEdgeSwipeMove,
  createEdgeSwipeBackController,
  shouldCompleteEdgeSwipe,
  shouldStartEdgeSwipe,
} from '../web/swipe-back.js';

test('edge swipe start and direction classification match iOS back ergonomics', () => {
  assert.equal(shouldStartEdgeSwipe({ startX: 0, touchCount: 1, canGoBack: true }), true);
  assert.equal(shouldStartEdgeSwipe({ startX: EDGE_ZONE_PX, touchCount: 1, canGoBack: true }), true);
  assert.equal(shouldStartEdgeSwipe({ startX: EDGE_ZONE_PX + 1, touchCount: 1, canGoBack: true }), false);
  assert.equal(shouldStartEdgeSwipe({ startX: 12, touchCount: 2, canGoBack: true }), false);
  assert.equal(shouldStartEdgeSwipe({ startX: 12, touchCount: 1, canGoBack: false }), false);
  assert.equal(shouldStartEdgeSwipe({ startX: 12, touchCount: 1, canGoBack: true, blocked: true }), false);

  assert.equal(classifyEdgeSwipeMove({ dx: 4, dy: 2 }), 'pending');
  assert.equal(classifyEdgeSwipeMove({ dx: 20, dy: 6 }), 'horizontal');
  assert.equal(classifyEdgeSwipeMove({ dx: 12, dy: 14 }), 'cancel');
  assert.equal(classifyEdgeSwipeMove({ dx: -20, dy: 2 }), 'cancel');

  assert.equal(shouldCompleteEdgeSwipe({ dx: 100, velocityX: 0.1, viewportWidth: 390 }), true);
  assert.equal(shouldCompleteEdgeSwipe({ dx: 40, velocityX: 0.6, viewportWidth: 390 }), true);
  assert.equal(shouldCompleteEdgeSwipe({ dx: 40, velocityX: 0.1, viewportWidth: 390 }), false);
  assert.equal(shouldCompleteEdgeSwipe({ dx: 12, velocityX: 0.9, viewportWidth: 390 }), false);
});

test('edge swipe controller drags, triggers back, snaps back on short drag, and deduplicates native bridge', () => {
  const listeners = new Map();
  const root = {
    addEventListener(type, fn) {
      listeners.set(type, fn);
    },
    removeEventListener(type) {
      listeners.delete(type);
    },
  };
  const classes = new Set();
  const target = {
    style: { transform: '', transition: '' },
    classList: {
      add(name) { classes.add(name); },
      remove(name) { classes.delete(name); },
    },
    addEventListener() {},
    removeEventListener() {},
  };

  let clock = 1000;
  let canBack = true;
  let backCalls = 0;

  const controller = createEdgeSwipeBackController({
    root,
    getTarget: () => target,
    canGoBack: () => canBack,
    onBack: () => { backCalls += 1; },
    getViewportWidth: () => 390,
    now: () => clock,
  });

  // 1. Short swipe should snap back without firing onBack
  listeners.get('touchstart')({
    touches: [{ identifier: 1, clientX: 10, clientY: 200 }],
    target: {},
  });
  clock += 30;
  let prevented = false;
  listeners.get('touchmove')({
    touches: [{ identifier: 1, clientX: 35, clientY: 202 }],
    cancelable: true,
    preventDefault() { prevented = true; },
  });
  assert.equal(prevented, true);
  assert.equal(classes.has('is-edge-swiping'), true);
  assert.equal(target.style.transform, 'translate3d(25px, 0, 0)');
  clock += 80;
  listeners.get('touchend')({
    changedTouches: [{ identifier: 1, clientX: 38, clientY: 202 }],
  });
  assert.equal(backCalls, 0);

  // 2. Full left-edge swipe fires onBack and clears inline styles
  clock += 500;
  listeners.get('touchstart')({
    touches: [{ identifier: 2, clientX: 8, clientY: 220 }],
    target: {},
  });
  clock += 20;
  listeners.get('touchmove')({
    touches: [{ identifier: 2, clientX: 40, clientY: 222 }],
    cancelable: true,
    preventDefault() {},
  });
  clock += 40;
  listeners.get('touchmove')({
    touches: [{ identifier: 2, clientX: 120, clientY: 224 }],
    cancelable: true,
    preventDefault() {},
  });
  listeners.get('touchend')({
    changedTouches: [{ identifier: 2, clientX: 120, clientY: 224 }],
  });
  assert.equal(backCalls, 1);
  assert.equal(target.style.transform, '');
  assert.equal(classes.has('is-edge-swiping'), false);

  // 3. Simultaneous native gesture within cooldown is deduplicated
  clock += 50;
  assert.equal(controller.triggerFromNative(), false);
  assert.equal(backCalls, 1);

  // 4. Native gesture after cooldown triggers back cleanly (e.g. physical bezel touch)
  clock += BACK_COOLDOWN_MS + 20;
  assert.equal(controller.triggerFromNative(), true);
  assert.equal(backCalls, 2);

  // 5. Native gesture does nothing when already on root (canGoBack === false)
  clock += BACK_COOLDOWN_MS + 20;
  canBack = false;
  assert.equal(controller.triggerFromNative(), false);
  assert.equal(backCalls, 2);

  // 6. Vertically scrolling near the left edge cancels cleanly without preventing default
  canBack = true;
  clock += 500;
  listeners.get('touchstart')({
    touches: [{ identifier: 3, clientX: 10, clientY: 200 }],
    target: {},
  });
  let scrollPrevented = false;
  listeners.get('touchmove')({
    touches: [{ identifier: 3, clientX: 12, clientY: 240 }],
    cancelable: true,
    preventDefault() { scrollPrevented = true; },
  });
  assert.equal(scrollPrevented, false);

  // 7. Horizontally scrolled element (scrollLeft > 0) blocks edge swipe so user can scroll back
  listeners.get('touchstart')({
    touches: [{ identifier: 4, clientX: 10, clientY: 200 }],
    target: { nodeType: 1, tagName: 'PRE', scrollWidth: 800, clientWidth: 350, scrollLeft: 120, parentElement: root },
  });
  let codePrevented = false;
  listeners.get('touchmove')({
    touches: [{ identifier: 4, clientX: 120, clientY: 200 }],
    cancelable: true,
    preventDefault() { codePrevented = true; },
  });
  assert.equal(codePrevented, false);

  controller.destroy();
  assert.equal(listeners.size, 0);
});
