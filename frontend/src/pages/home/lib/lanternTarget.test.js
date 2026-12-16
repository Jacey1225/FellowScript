import { describe, test, expect } from 'vitest';
import { lanternTarget, followStep } from './lanternTarget.js';

const mk = (top) => ({ left: 100, top, width: 357, height: 680, right: 457, bottom: top + 680 });
const rect = mk(100);
const base = { reduced: false, fine: true, mobile: false, havePtr: true, ptr: { x: 200, y: 300 }, rect, z: 1, viewH: 900 };

describe('lantern', () => {
  test('reduced motion has no light', () => expect(lanternTarget({ ...base, reduced: true })).toBeNull());
  test('mouse inside follows the pointer in image units', () => {
    expect(lanternTarget(base)).toEqual({ x: 100, y: 200 });
  });
  test('mouse scales by the design zoom', () => {
    expect(lanternTarget({ ...base, z: 0.5 })).toEqual({ x: 200, y: 400 });
  });
  test('mouse outside (beyond the 30px margin) or absent is off', () => {
    expect(lanternTarget({ ...base, ptr: { x: 900, y: 300 } })).toBeNull();
    expect(lanternTarget({ ...base, havePtr: false })).toBeNull();
    expect(lanternTarget({ ...base, ptr: { x: 80, y: 300 } })).toEqual({ x: -20, y: 200 });
  });
  test('touch: the light travels down with scroll, off once passed', () => {
    const t = { ...base, fine: false };
    const mid = lanternTarget({ ...t, rect: mk(0) });
    expect(mid.x).toBeCloseTo(178.5);
    expect(mid.y).toBeGreaterThan(0);
    expect(lanternTarget({ ...t, rect: mk(2000) })).toBeNull();
    expect(lanternTarget({ ...t, rect: mk(-2000) })).toBeNull();
  });
  test('light starts at the target then eases 20% per frame', () => {
    expect(followStep(null, { x: 10, y: 10 }, false)).toEqual({ x: 10, y: 10 });
    expect(followStep({ x: 0, y: 0 }, { x: 10, y: 20 }, true)).toEqual({ x: 2, y: 4 });
  });
});
