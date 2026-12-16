export const clamp = (v, a, b) => Math.min(b, Math.max(a, v));
export const lerp = (a, b, k) => a + (b - a) * k;
// Cosine ease-in-out, t in 0..1.
export const cosEase = (t) => 0.5 - 0.5 * Math.cos(Math.PI * t);
