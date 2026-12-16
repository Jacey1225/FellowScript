import { useIsoLayoutEffect } from './useIsoLayoutEffect.js';
import {
  revealSupported, probeReveal, shouldReveal, REVEAL_ROOT_MARGIN, REVEAL_FALLBACK_MS,
} from '../lib/goldEdge.js';

// Effect D: the four section headings wipe in behind a gold edge. Headings
// are plain visible text unless every guard passes (no reduced motion,
// IntersectionObserver, clip-path and @property support); only then does the
// root get .rvjs, which is what hides them until they arrive.
export function useGoldEdgeReveal(rt) {
  useIsoLayoutEffect(() => {
    const root = rt.rootRef.current;
    if (!root) return undefined;
    let io = null;
    let fallback = 0;
    try {
      const heads = Array.from(root.querySelectorAll('.rv'));
      const probe = probeReveal(window);
      if (!heads.length || !revealSupported({ reduced: rt.prefs.current.reduced, ...probe })) return undefined;
      root.classList.add('rvjs');
      io = new IntersectionObserver((entries) => {
        entries.forEach((e) => {
          if (shouldReveal(e)) { e.target.classList.add('in'); io.unobserve(e.target); }
        });
      }, { rootMargin: REVEAL_ROOT_MARGIN });
      heads.forEach((h) => io.observe(h));
      // belt and braces: anything near the viewport is shown even if the observer never fires
      fallback = window.setTimeout(() => {
        heads.forEach((h) => { if (h.getBoundingClientRect().top < window.innerHeight * 1.2) h.classList.add('in'); });
      }, REVEAL_FALLBACK_MS);
    } catch {
      root.classList.remove('rvjs');
    }
    return () => {
      if (io) io.disconnect();
      if (fallback) window.clearTimeout(fallback);
      root.classList.remove('rvjs');
    };
  }, [rt]);
}
