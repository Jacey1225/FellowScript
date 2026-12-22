import { describe, test, expect } from 'vitest';
import {
  rideDuration, rideProgress, pulseY, inGap, desktopHits, phoneHits, followTarget, glideBack,
} from './pulsePath.js';

describe('light down the ladder', () => {
  test('ride durations', () => {
    expect(rideDuration(false)).toBe(3200);
    expect(rideDuration(true)).toBe(3800);
  });
  test('ride eases in and out and clamps', () => {
    expect(rideProgress(0, 1000)).toEqual({ t: 0, e: 0 });
    expect(rideProgress(500, 1000).e).toBeCloseTo(0.5);
    expect(rideProgress(5000, 1000)).toEqual({ t: 1, e: 1 });
  });
  test('pulse runs from 90 to 4100 and hides across the stat columns', () => {
    expect(pulseY(0)).toBe(90);
    expect(pulseY(1)).toBe(4100);
    expect(inGap(1600)).toBe(true);
    expect(inGap(1500)).toBe(false);
    expect(inGap(2230)).toBe(false);
  });
  test('desktop hits fire once, 60 units early', () => {
    const hit = new Set();
    expect(desktopHits(1270, hit)).toEqual([0]);
    hit.add(0);
    expect(desktopHits(1275, hit)).toEqual([]);
    expect(desktopHits(4000, hit)).toEqual([1, 2, 3]);
  });
  test('phone hits use document tops, 40px early', () => {
    expect(phoneHits(960, [1000, 2000], new Set())).toEqual([0]);
    expect(phoneHits(900, [1000, 2000], new Set())).toEqual([]);
  });
  test('the view follows below the middle but never above the start', () => {
    expect(followTarget(300, 500, 1000)).toBe(300);
    expect(followTarget(300, 2000, 1000)).toBe(1450);
  });
  test('glide back reaches the start', () => {
    expect(glideBack(2000, 100, 0)).toEqual({ y: 2000, done: false });
    const end = glideBack(2000, 100, 1100);
    expect(end.y).toBeCloseTo(100);
    expect(end.done).toBe(true);
  });
});
