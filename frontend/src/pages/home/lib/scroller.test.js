import { describe, test, expect, vi } from 'vitest';
import { getScroller } from './scroller.js';

// A tiny fake page. rootBox models the app's #root; null means no #root.
function fakePage({ rootBox, winY = 0 } = {}) {
  const winListeners = [];
  const root = rootBox && {
    id: 'root', scrollTop: rootBox.top || 0, scrollHeight: rootBox.sh, clientHeight: rootBox.ch,
    scrollTo: vi.fn(), getBoundingClientRect: () => ({ top: 0 }),
  };
  const doc = { documentElement: { scrollHeight: 5000 }, getElementById: (id) => (id === 'root' ? root : null) };
  const win = {
    scrollY: winY, innerHeight: 800, scrollTo: vi.fn(),
    getComputedStyle: () => ({ overflowY: (rootBox && rootBox.overflowY) || 'visible' }),
    addEventListener: (t, fn, o) => winListeners.push({ t, fn, o }),
    removeEventListener: (t, fn) => { const i = winListeners.findIndex((l) => l.fn === fn); if (i >= 0) winListeners.splice(i, 1); },
  };
  return { win, doc, root, winListeners };
}

describe('getScroller', () => {
  test('uses #root when it is a scrolling box taller than itself (the built app)', () => {
    const { win, doc, root } = fakePage({ rootBox: { sh: 4000, ch: 800, overflowY: 'auto', top: 300 } });
    const sc = getScroller(win, doc);
    expect(sc.isRoot).toBe(true);
    expect(sc.el).toBe(root);
    expect(sc.y()).toBe(300);
    expect(sc.viewH()).toBe(800);
    expect(sc.height()).toBe(4000);
    sc.scrollTo(120, 'smooth');
    expect(root.scrollTo).toHaveBeenCalledWith({ top: 120, behavior: 'smooth' });
    expect(win.scrollTo).not.toHaveBeenCalled();
  });
  test('falls back to the window when #root does not overflow or is not a scroll container', () => {
    for (const rootBox of [{ sh: 800, ch: 800, overflowY: 'auto' }, { sh: 4000, ch: 800, overflowY: 'visible' }, null]) {
      const { win, doc } = fakePage({ rootBox, winY: 77 });
      const sc = getScroller(win, doc);
      expect(sc.isRoot).toBe(false);
      expect(sc.y()).toBe(77);
      expect(sc.viewH()).toBe(800);
      expect(sc.height()).toBe(5000);
      sc.scrollTo(10);
      expect(win.scrollTo).toHaveBeenCalledWith({ top: 10, behavior: 'auto' });
    }
  });
  test('offsetOf gives document-space top for both scrollers', () => {
    const el = { getBoundingClientRect: () => ({ top: 150 }) };
    expect(getScroller(...Object.values(fakePage({ rootBox: { sh: 4000, ch: 800, overflowY: 'auto', top: 300 } })).slice(0, 2)).offsetOf(el)).toBe(450);
    const p = fakePage({ winY: 200 });
    expect(getScroller(p.win, p.doc).offsetOf(el)).toBe(350);
  });
  test('onScroll reacts to window or #root scrolls only, and unsubscribes', () => {
    const { win, doc, root, winListeners } = fakePage({ rootBox: { sh: 4000, ch: 800, overflowY: 'auto' } });
    const fn = vi.fn();
    const off = getScroller(win, doc).onScroll(fn);
    const l = winListeners[0];
    expect(l.t).toBe('scroll');
    expect(l.o.capture).toBe(true);
    l.fn({ target: root });
    l.fn({ target: doc });
    l.fn({ target: { id: 'cols' } });
    expect(fn).toHaveBeenCalledTimes(2);
    off();
    expect(winListeners).toHaveLength(0);
  });
  test('no window (prerender) gives null', () => {
    expect(getScroller(null, null)).toBe(null);
  });
});
