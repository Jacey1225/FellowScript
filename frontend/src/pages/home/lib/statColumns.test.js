import { describe, test, expect } from 'vitest';
import { nearestToCentre, swipeIndex } from './statColumns.js';

describe('stat columns', () => {
  const r = (top, bottom) => ({ top, bottom });
  test('nearest to the screen centre wins', () => {
    expect(nearestToCentre([r(0, 400), r(300, 700), r(900, 1300)], 1000)).toBe(1);
  });
  test('off-screen columns are ignored', () => {
    expect(nearestToCentre([r(-900, -100), r(1200, 1600)], 1000)).toBe(-1);
  });
  test('nothing lights when the nearest is farther than 35% of the screen from centre', () => {
    expect(nearestToCentre([r(900, 1100)], 1000)).toBe(-1);
  });
  test('swipe index from scroll position', () => {
    expect(swipeIndex(0, 900, 300, 3)).toBe(0);
    expect(swipeIndex(300, 900, 300, 3)).toBe(1);
    expect(swipeIndex(600, 900, 300, 3)).toBe(2);
    expect(swipeIndex(0, 300, 300, 3)).toBe(0);
  });
});
