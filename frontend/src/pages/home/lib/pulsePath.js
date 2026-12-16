// Pure logic for effect C, the light that rides down the ladder.
import { SEC, PULSE_START, PULSE_END, PULSE_GAP } from './layout.js';
import { clamp, cosEase } from './math.js';

export const RIDE_MS = { desktop: 3200, phone: 3800 };
export const SETTLE_MS = 1100; // rest on the footer mark before gliding back
export const BACK_MS = 1100;

export const rideDuration = (mobile) => (mobile ? RIDE_MS.phone : RIDE_MS.desktop);

// Ride progress and eased progress from elapsed time.
export function rideProgress(elapsedMs, durationMs) {
  const t = clamp(elapsedMs / durationMs, 0, 1);
  return { t, e: cosEase(t) };
}

// Stage-space y of the pulse head for eased progress e.
export const pulseY = (e) => PULSE_START + (PULSE_END - PULSE_START) * e;

// The pulse hides while it crosses the stat columns.
export const inGap = (y) => y > PULSE_GAP[0] && y < PULSE_GAP[1];

// Desktop: indexes of sections the head has newly reached (60 units early).
export function desktopHits(y, hit) {
  const out = [];
  SEC.forEach(([, top], i) => { if (!hit.has(i) && y >= top - 60) out.push(i); });
  return out;
}

// Phone: indexes whose document-space top the head has reached (40px early).
export function phoneHits(docY, docTops, hit) {
  const out = [];
  docTops.forEach((top, i) => { if (!hit.has(i) && docY >= top - 40) out.push(i); });
  return out;
}

// The view follows the light, keeping it a little below the middle, never scrolling up past the start.
export const followTarget = (start, docY, viewH) => Math.max(start, docY - viewH * 0.55);

// Glide back to where the visitor started.
export function glideBack(from, start, elapsedMs) {
  const u = clamp(elapsedMs / BACK_MS, 0, 1);
  return { y: from + (start - from) * cosEase(u), done: u >= 1 };
}
