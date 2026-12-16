import { describe, test, expect, vi } from 'vitest';
import { readPrefs, watchPrefs, stageScale, QUERIES } from './motionPrefs.js';

const win = (map) => ({ matchMedia: (q) => ({ matches: !!map[q], addEventListener: vi.fn(), removeEventListener: vi.fn() }) });

describe('motion prefs', () => {
  test('reads the three queries', () => {
    expect(readPrefs(win({ [QUERIES.reduced]: true }))).toEqual({ reduced: true, fine: false, mobile: false });
    expect(readPrefs(win({ [QUERIES.fine]: true }))).toEqual({ reduced: false, fine: true, mobile: false });
    expect(readPrefs(win({ [QUERIES.mobile]: true })).mobile).toBe(true);
  });
  test('no matchMedia at all falls back to the static, no-motion presentation', () => {
    expect(readPrefs({})).toEqual({ reduced: true, fine: false, mobile: false });
    expect(readPrefs(undefined).reduced).toBe(true);
  });
  test('a throwing matchMedia does not throw', () => {
    expect(() => readPrefs({ matchMedia: () => { throw new Error('x'); } })).not.toThrow();
  });
  test('watch subscribes to all three and unsubscribes', () => {
    const lists = [];
    const w = { matchMedia: () => { const l = { matches: false, addEventListener: vi.fn(), removeEventListener: vi.fn() }; lists.push(l); return l; } };
    const off = watchPrefs(w, () => {});
    expect(lists).toHaveLength(3);
    lists.forEach((l) => expect(l.addEventListener).toHaveBeenCalled());
    off();
    lists.forEach((l) => expect(l.removeEventListener).toHaveBeenCalled());
    expect(watchPrefs({}, () => {})).toBeTypeOf('function');
  });
  test('stage scale', () => {
    expect(stageScale(720, false)).toBe(0.5);
    expect(stageScale(390, true)).toBe(1);
  });
});
