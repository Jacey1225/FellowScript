import { describe, test, expect } from 'vitest';
import { revealSupported, probeReveal, shouldReveal } from './goldEdge.js';

const all = { reduced: false, hasObserver: true, hasClipPath: true, hasProperty: true };

describe('gold-edge reveal support', () => {
  test('only when every guard holds', () => {
    expect(revealSupported(all)).toBe(true);
    expect(revealSupported({ ...all, reduced: true })).toBe(false);
    expect(revealSupported({ ...all, hasObserver: false })).toBe(false);
    expect(revealSupported({ ...all, hasClipPath: false })).toBe(false);
    expect(revealSupported({ ...all, hasProperty: false })).toBe(false);
  });
  test('probe reports a missing CSS.registerProperty as unsupported (headings stay plain)', () => {
    const p = probeReveal({ IntersectionObserver: function () {}, CSS: { supports: () => true } });
    expect(p).toEqual({ hasObserver: true, hasClipPath: true, hasProperty: false });
    expect(probeReveal({})).toEqual({ hasObserver: false, hasClipPath: false, hasProperty: false });
    expect(probeReveal(undefined).hasObserver).toBe(false);
  });
  test('reveals when on screen or already scrolled past', () => {
    expect(shouldReveal({ isIntersecting: true, boundingClientRect: { top: 500 } })).toBe(true);
    expect(shouldReveal({ isIntersecting: false, boundingClientRect: { top: -50 } })).toBe(true);
    expect(shouldReveal({ isIntersecting: false, boundingClientRect: { top: 2000 } })).toBe(false);
  });
});
