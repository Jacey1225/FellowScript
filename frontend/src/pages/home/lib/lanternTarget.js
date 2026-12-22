// Pure logic for effect A, the lantern over the angels.
import { clamp, lerp } from './math.js';

// Where the light sits, in angel-image units, or null when it is off.
//  reduced      -> off (the angels are simply fully lit by CSS)
//  mouse        -> follows the pointer while it is over (or within 30px of) the angels
//  touch/phone  -> travels down the angels as the hero scrolls past
export function lanternTarget({ reduced, fine, mobile, havePtr, ptr, rect, z, viewH }) {
  if (reduced) return null;
  if (fine && !mobile) {
    if (!havePtr) return null;
    const inside = ptr.x >= rect.left - 30 && ptr.x <= rect.right + 30
      && ptr.y >= rect.top - 30 && ptr.y <= rect.bottom + 30;
    if (!inside) return null;
    return { x: (ptr.x - rect.left) / z, y: (ptr.y - rect.top) / z };
  }
  const t = clamp((viewH * 0.5 - rect.top) / (rect.height + viewH * 0.2), 0, 1);
  if (!(t > 0 && t < 1)) return null;
  return { x: (rect.width / z) * 0.5, y: (t * rect.height) / z };
}

// Light eases toward its target (0.2 per frame); starts at the target.
export function followStep(cur, target, started) {
  if (!started) return { x: target.x, y: target.y };
  return { x: lerp(cur.x, target.x, 0.2), y: lerp(cur.y, target.y, 0.2) };
}
