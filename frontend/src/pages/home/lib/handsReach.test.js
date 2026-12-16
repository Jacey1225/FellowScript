import { describe, test, expect } from 'vitest';
import { targetReach, easeStep, handOffset, REST, REACH } from './handsReach.js';

const rect = { left: 0, top: 400, width: 1440, height: 600 };
const base = { reduced: false, mobile: false, fine: true, havePtr: true, rect, ptr: { x: 720, y: 700 }, viewH: 1000, z: 1 };

describe('hands reach target', () => {
  test('reduced motion is the fixed rest pose', () => {
    expect(targetReach({ ...base, reduced: true })).toBe(REST);
  });
  test('mouse on the fingertip gap is full reach, far away is none', () => {
    expect(targetReach(base)).toBe(1);
    expect(targetReach({ ...base, ptr: { x: 0, y: 0 } })).toBe(0);
  });
  test('desktop with no mouse yet stays open', () => {
    expect(targetReach({ ...base, havePtr: false })).toBe(0);
  });
  test('touch: band centred on screen reaches fully, off screen does not', () => {
    const touch = { ...base, fine: false, havePtr: false };
    expect(targetReach({ ...touch, rect: { ...rect, top: 200 } })).toBe(1);
    expect(targetReach({ ...touch, rect: { ...rect, top: 3000 } })).toBe(0);
  });
  test('phone uses the scroll branch even with a fine pointer', () => {
    expect(targetReach({ ...base, mobile: true, rect: { ...rect, top: 200 } })).toBe(1);
  });
});

describe('easing and offsets', () => {
  test('eases 14% per frame and snaps when close', () => {
    expect(easeStep(0, 1, false)).toBeCloseTo(0.14);
    expect(easeStep(0.999, 1, false)).toBe(1);
  });
  test('no easing under reduced motion', () => {
    expect(easeStep(0, REST, true)).toBe(REST);
  });
  test('offset scales with the band on phones', () => {
    expect(handOffset(1, false, 1440)).toBe(REACH);
    expect(handOffset(1, true, 720)).toBe(REACH / 2);
  });
});
