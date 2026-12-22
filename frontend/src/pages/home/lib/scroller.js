// Which element actually scrolls the page. The app's global CSS gives
// html, body and #root a 100% height with overflow-x hidden, which makes #root
// the scroll container in the built app (window.scrollY stays 0). In other
// setups (jsdom, prerender, a future CSS change) the window scrolls. Every
// Home scroll feature goes through this one helper so they all agree.
// Resolved on each call (cheap), so it stays right after layout or CSS changes.

const SCROLLING = /^(auto|scroll|overlay)$/;

function rootScrolls(win, root) {
  if (!root || !(root.scrollHeight > root.clientHeight + 1)) return false;
  const cs = win.getComputedStyle ? win.getComputedStyle(root) : null;
  return !!cs && SCROLLING.test(cs.overflowY);
}

// win/doc default to the globals; pass fakes in tests. Returns null when there
// is no window (prerender), so callers can bail out.
export function getScroller(win = typeof window === 'undefined' ? null : window,
  doc = typeof document === 'undefined' ? null : document) {
  if (!win || !doc) return null;
  const root = doc.getElementById('root');
  const el = rootScrolls(win, root) ? root : null;
  const de = doc.documentElement;
  const self = {
    el,
    isRoot: !!el,
    y: () => (el ? el.scrollTop : (win.scrollY || 0)),
    viewH: () => (el ? el.clientHeight : win.innerHeight),
    height: () => (el ? el.scrollHeight : de.scrollHeight),
    // Document-space top of an element (stable while scrolling).
    offsetOf(node) {
      const top = node.getBoundingClientRect().top;
      const base = el ? el.getBoundingClientRect().top : 0;
      return top - base + self.y();
    },
    scrollTo(top, behavior = 'auto') {
      const target = el || win;
      if (typeof target.scrollTo === 'function') target.scrollTo({ top, behavior });
      else if (el) el.scrollTop = top;
    },
    // Fires for the window or #root scrolling, ignores inner scrollers (the
    // stat columns slide sideways). Window capture sees both, because scroll
    // events do not bubble.
    onScroll(fn) {
      const handler = (e) => {
        const t = e.target;
        if (t === win || t === doc || t === doc.documentElement || (t && t.id === 'root')) fn(e);
      };
      win.addEventListener('scroll', handler, { passive: true, capture: true });
      return () => win.removeEventListener('scroll', handler, { capture: true });
    },
  };
  return self;
}
