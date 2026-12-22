// Reads the three media queries every effect branches on. Pure apart from the
// window it is handed; every read bails safely when matchMedia is missing.
import { DESKTOP_MIN } from './layout.js';

export const QUERIES = {
  reduced: '(prefers-reduced-motion: reduce)',
  fine: '(hover: hover) and (pointer: fine)',
  mobile: `(max-width: ${DESKTOP_MIN - 1}px)`,
};

// What effects see before the client has measured anything (prerender, first render).
export const NEUTRAL_PREFS = Object.freeze({ reduced: false, fine: false, mobile: false });

function canMatch(win) {
  return !!win && typeof win.matchMedia === 'function';
}

function matches(win, query) {
  try {
    return !!win.matchMedia(query).matches;
  } catch {
    return false;
  }
}

// No matchMedia at all means we cannot tell what the visitor asked for, so the
// safe answer is the static, no-motion presentation.
export function readPrefs(win) {
  if (!canMatch(win)) return { reduced: true, fine: false, mobile: false };
  return {
    reduced: matches(win, QUERIES.reduced),
    fine: matches(win, QUERIES.fine),
    mobile: matches(win, QUERIES.mobile),
  };
}

// Subscribes to changes of all three queries. Returns an unsubscribe function.
export function watchPrefs(win, onChange) {
  if (!canMatch(win)) return () => {};
  const lists = Object.values(QUERIES).map((q) => {
    try { return win.matchMedia(q); } catch { return null; }
  }).filter(Boolean);
  lists.forEach((mq) => {
    if (mq.addEventListener) mq.addEventListener('change', onChange);
    else if (mq.addListener) mq.addListener(onChange);
  });
  return () => lists.forEach((mq) => {
    if (mq.removeEventListener) mq.removeEventListener('change', onChange);
    else if (mq.removeListener) mq.removeListener(onChange);
  });
}

// Design scale: the 1440-wide stage is zoomed to the window on desktop and tablet.
export function stageScale(innerWidth, mobile) {
  return mobile ? 1 : innerWidth / 1440;
}
