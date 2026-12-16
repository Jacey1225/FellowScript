// Pure logic for the three stat columns (effect 4).
import { clamp } from './math.js';

// Touch tablet: the column whose centre is nearest the middle of the screen,
// ignoring columns off screen or farther than 35% of the screen from the middle.
// rects are {top, bottom} in viewport px. Returns an index or -1.
export function nearestToCentre(rects, viewH) {
  let best = -1;
  let bestD = Infinity;
  rects.forEach((r, i) => {
    if (r.bottom < 0 || r.top > viewH) return;
    const d = Math.abs((r.top + r.bottom) / 2 - viewH / 2);
    if (d < bestD) { bestD = d; best = i; }
  });
  return best >= 0 && bestD < viewH * 0.35 ? best : -1;
}

// Phone: which card the swipe has reached, from the strip's scroll position.
export function swipeIndex(scrollLeft, scrollWidth, clientWidth, count) {
  const max = scrollWidth - clientWidth || 1;
  return clamp(Math.round((scrollLeft / max) * (count - 1)), 0, count - 1);
}
