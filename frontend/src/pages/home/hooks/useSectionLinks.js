import { useEffect } from 'react';
import { getScroller } from '../lib/scroller.js';
import { NAV_OFFSET, NAV_OFFSET_PHONE } from '../lib/layout.js';

// Rail, dock, top bar, pill and footer anchors scroll smoothly to their
// section under the fixed bar (instantly under reduced motion). The app uses a
// HashRouter, so these in-page "#section" links must never change the hash.
export function useSectionLinks(rt) {
  useEffect(() => {
    const root = rt.rootRef.current;
    if (!root) return undefined;
    const onClick = (e) => {
      if (e.defaultPrevented || e.button !== 0 || e.metaKey || e.ctrlKey || e.shiftKey || e.altKey) return;
      const a = e.target.closest && e.target.closest('a[href^="#"]');
      if (!a) return;
      const id = a.getAttribute('href').slice(1);
      const el = id ? document.getElementById(id) : null;
      if (!el) return;
      e.preventDefault();
      const { prefs, s } = rt;
      const offset = prefs.current.mobile ? NAV_OFFSET_PHONE : NAV_OFFSET * s.z;
      const sc = getScroller();
      const y = id === 'top' ? 0 : sc.offsetOf(el) - offset;
      sc.scrollTo(Math.max(0, y), prefs.current.reduced ? 'instant' : 'smooth');
    };
    root.addEventListener('click', onClick);
    return () => root.removeEventListener('click', onClick);
  }, [rt]);
}
