// Pure maths for effect 1, the hands that reach toward each other.
import { clamp } from './math.js';

export const REACH = 14;  // px each hand moves (stage units); the fingertip gap is about 35
export const REST = 0.35; // the fixed, slightly closed pose used under reduced motion

// Target reach 0..1.
//  reduced           -> REST
//  mouse on desktop  -> distance from the pointer to the fingertip gap
//  touch / phone     -> how close the band is to the middle of the screen
//  desktop, no mouse seen yet -> open (0)
export function targetReach({ reduced, mobile, fine, havePtr, rect, ptr, viewH, z }) {
  if (reduced) return REST;
  if (mobile || !fine || !havePtr) {
    if (fine && !mobile) return 0;
    const c = rect.top + rect.height / 2;
    const d = Math.abs(c - viewH / 2) / (viewH * 0.55);
    return clamp(1 - d, 0, 1);
  }
  const cx = rect.left + rect.width / 2;
  const cy = rect.top + rect.height * 0.5;
  const d = Math.hypot(ptr.x - cx, (ptr.y - cy) * 1.4) / (z * 520);
  return clamp(1 - d, 0, 1);
}

// One easing step toward the target. No easing under reduced motion.
export function easeStep(p, target, reduced) {
  const next = p + (target - p) * (reduced ? 1 : 0.14);
  return Math.abs(target - next) < 0.002 ? target : next;
}

// Horizontal offset of the left hand in px; the right hand mirrors it.
// On phones the band is scaled, so the offset scales with it.
export function handOffset(p, mobile, bandWidth) {
  return REACH * p * (mobile ? bandWidth / 1440 : 1);
}
