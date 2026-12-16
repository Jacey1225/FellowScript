// Effect D, gold-edge heading reveals. Headings are visible by default; the
// wipe only exists when every one of these holds, so anything older simply
// shows the plain text.
export function revealSupported({ reduced, hasObserver, hasClipPath, hasProperty }) {
  return !reduced && !!hasObserver && !!hasClipPath && !!hasProperty;
}

// Feature probe on a real window (call from an effect only).
export function probeReveal(win) {
  const css = win && win.CSS;
  return {
    hasObserver: !!win && 'IntersectionObserver' in win,
    hasClipPath: !!(css && css.supports && css.supports('clip-path', 'inset(0 50% 0 0)')),
    // @property and CSS.registerProperty ship together in every browser that has either
    hasProperty: !!(css && typeof css.registerProperty === 'function'),
  };
}

// Reveal when the heading is on screen, or already scrolled past.
export const shouldReveal = (entry) => !!(entry.isIntersecting || entry.boundingClientRect.top < 0);

// Starts the wipe 18% of a screen before the heading arrives.
export const REVEAL_ROOT_MARGIN = '0px 0px 18% 0px';
export const REVEAL_FALLBACK_MS = 2500;
