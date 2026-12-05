// Task 20261204-voice-design-f. Pure helpers for the radial voice waveform:
// the 48-bar contract (attachment_meta.waveform, integers 0..255), the seeded
// decorative fallback, peak binning, and ring geometry. No DOM, no React.
export const WAVE_BARS = 48;
export const WAVE_FLOOR = 8;

// A usable server/client waveform, or null. Never repairs a bad value: the
// caller falls back to the seeded ring instead.
export function validWaveform(value) {
  if (!Array.isArray(value) || value.length !== WAVE_BARS) return null;
  for (let i = 0; i < value.length; i += 1) {
    const v = value[i];
    if (typeof v !== 'number' || !Number.isInteger(v) || v < 0 || v > 255) return null;
  }
  return value;
}

function hashSeed(seed) {
  const s = String(seed ?? '');
  let h = 2166136261;
  for (let i = 0; i < s.length; i += 1) {
    h ^= s.charCodeAt(i);
    h = Math.imul(h, 16777619);
  }
  return h >>> 0;
}

// Small deterministic PRNG (mulberry32).
function prng(seed) {
  let a = hashSeed(seed);
  return () => {
    a = (a + 0x6D2B79F5) >>> 0;
    let t = a;
    t = Math.imul(t ^ (t >>> 15), t | 1);
    t ^= t + Math.imul(t ^ (t >>> 7), t | 61);
    return ((t ^ (t >>> 14)) >>> 0) / 4294967296;
  };
}

// 48 smoothed values in 60..200, the same for the same seed.
export function fallbackWaveform(seed) {
  const rand = prng(seed);
  const raw = Array.from({ length: WAVE_BARS }, () => 60 + rand() * 140);
  return raw.map((v, i) => {
    const a = raw[(i + WAVE_BARS - 1) % WAVE_BARS];
    const b = raw[(i + 1) % WAVE_BARS];
    return Math.round(Math.min(200, Math.max(60, (a + 2 * v + b) / 4)));
  });
}

export function resolveWaveform(meta, seed) {
  return validWaveform(meta && meta.waveform) || fallbackWaveform(seed);
}

// samples: [{ t (ms since start), v (0..1 peak) }] -> 48 ints, loudest = 255,
// floor 8. Returns null when there is nothing usable (the send then omits it).
export function binPeaks(samples, durationMs) {
  if (!Array.isArray(samples) || !samples.length || !(durationMs > 0)) return null;
  const peaks = new Array(WAVE_BARS).fill(0);
  samples.forEach(({ t, v }) => {
    if (!Number.isFinite(t) || !Number.isFinite(v)) return;
    const idx = Math.min(WAVE_BARS - 1, Math.max(0, Math.floor((t / durationMs) * WAVE_BARS)));
    if (v > peaks[idx]) peaks[idx] = v;
  });
  const max = Math.max(...peaks);
  if (!(max > 0)) return null;
  return peaks.map((p) => Math.max(WAVE_FLOOR, Math.min(255, Math.ceil((p / max) * 255))));
}

// Bar geometry: angle clockwise from 12 o'clock for bar i.
export function barAngle(i) {
  return (i / WAVE_BARS) * 2 * Math.PI;
}

// Seconds for a pointer at (x, y) relative to the ring centre, clockwise from
// 12 o'clock across the full duration.
export function angleToSeconds(dx, dy, duration) {
  let a = Math.atan2(dx, -dy); // 0 at 12 o'clock, clockwise positive
  if (a < 0) a += 2 * Math.PI;
  return (a / (2 * Math.PI)) * duration;
}

// How many bars are "played" at a position (bar at the current angle included).
export function playedBars(position, duration) {
  if (!(duration > 0) || !(position > 0)) return 0;
  return Math.min(WAVE_BARS, Math.floor((position / duration) * WAVE_BARS) + 1);
}
