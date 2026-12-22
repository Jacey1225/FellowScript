import { describe, test, expect, vi, beforeEach, afterEach } from 'vitest';
import { createBeStill, ARM_MS, HOLD_MS } from './beStill.js';

let changes;
let m;
beforeEach(() => {
  vi.useFakeTimers();
  changes = [];
  m = createBeStill({ onChange: (v) => changes.push(v) });
});
afterEach(() => { m.dispose(); vi.useRealTimers(); });

describe('be still (mouse)', () => {
  test('rest for 1.2 s warms the card, and not before', () => {
    m.pointerEnter(10, 10);
    vi.advanceTimersByTime(ARM_MS - 1);
    expect(m.still).toBe(false);
    vi.advanceTimersByTime(1);
    expect(m.still).toBe(true);
    expect(changes).toEqual([true]);
  });
  test('moving more than 4px resets and restarts the rest', () => {
    m.pointerEnter(10, 10);
    vi.advanceTimersByTime(1000);
    m.pointerMove(20, 10);
    vi.advanceTimersByTime(1000);
    expect(m.still).toBe(false);
    vi.advanceTimersByTime(200);
    expect(m.still).toBe(true);
  });
  test('a jitter of 4px or less does not reset', () => {
    m.pointerEnter(10, 10);
    vi.advanceTimersByTime(1000);
    m.pointerMove(13, 12);
    vi.advanceTimersByTime(200);
    expect(m.still).toBe(true);
  });
  test('moving while still turns it off', () => {
    m.pointerEnter(0, 0);
    vi.advanceTimersByTime(ARM_MS);
    m.pointerMove(50, 50);
    expect(m.still).toBe(false);
  });
  test('leaving clears it and cancels a pending rest', () => {
    m.pointerEnter(0, 0);
    m.pointerLeave();
    vi.advanceTimersByTime(ARM_MS * 2);
    expect(m.still).toBe(false);
  });
  test('keyboard focus arms, blur disarms', () => {
    m.focus();
    vi.advanceTimersByTime(ARM_MS);
    expect(m.still).toBe(true);
    m.blur();
    expect(m.still).toBe(false);
  });
});

describe('be still (touch)', () => {
  test('press and hold for 1 s', () => {
    m.touchDown(0);
    vi.advanceTimersByTime(HOLD_MS);
    expect(m.still).toBe(true);
  });
  test('releasing early cancels', () => {
    m.touchDown(0);
    vi.advanceTimersByTime(500);
    m.touchUp();
    vi.advanceTimersByTime(1000);
    expect(m.still).toBe(false);
  });
  test('scrolling more than 60px cancels a hold in progress', () => {
    m.touchDown(0);
    m.scroll(80);
    vi.advanceTimersByTime(HOLD_MS * 2);
    expect(m.still).toBe(false);
  });
  test('stays lit through small scrolls, clears past 400px or on a tap elsewhere', () => {
    m.touchDown(0);
    vi.advanceTimersByTime(HOLD_MS);
    m.touchUp();
    m.scroll(200);
    expect(m.still).toBe(true);
    m.scroll(500);
    expect(m.still).toBe(false);
    m.touchDown(0);
    vi.advanceTimersByTime(HOLD_MS);
    m.outsideTap();
    expect(m.still).toBe(false);
  });
});
