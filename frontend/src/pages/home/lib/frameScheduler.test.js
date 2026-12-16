import { describe, test, expect } from 'vitest';
import { createScheduler } from './frameScheduler.js';

function fakeRaf() {
  const q = [];
  return { raf: (cb) => { q.push(cb); return q.length; }, caf: () => { q.length = 0; }, run: () => { const cb = q.shift(); if (cb) cb(0); return q.length; }, q };
}

describe('frame scheduler', () => {
  test('runs updates and keeps going only while one asks for more', () => {
    const f = fakeRaf();
    const s = createScheduler(f.raf, f.caf);
    let n = 0;
    s.add(() => { n += 1; return n < 3; });
    s.request();
    f.run(); f.run(); f.run();
    expect(n).toBe(3);
    expect(f.q.length).toBe(0);
  });
  test('one frame is scheduled however many requests arrive', () => {
    const f = fakeRaf();
    const s = createScheduler(f.raf, f.caf);
    s.request(); s.request(); s.request();
    expect(f.q.length).toBe(1);
  });
  test('request(true) forces one more frame; removed updates stop running', () => {
    const f = fakeRaf();
    const s = createScheduler(f.raf, f.caf);
    let n = 0;
    const off = s.add(() => { n += 1; return false; });
    s.request(true);
    f.run();
    expect(f.q.length).toBe(1);
    off();
    f.run();
    expect(n).toBe(1);
  });
});
