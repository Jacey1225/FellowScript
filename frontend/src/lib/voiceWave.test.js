// Task 20261204-voice-design-f. The radial waveform contract: validation never
// repairs, the fallback ring is deterministic, peaks are binned to 48 ints with
// the loudest = 255 and a floor of 8, and angles run clockwise from 12 o'clock.
//
// Run with: cd frontend && npm test -- --run src/lib/voiceWave.test.js
import { describe, test, expect } from 'vitest';
import {
  WAVE_BARS, WAVE_FLOOR, validWaveform, fallbackWaveform, resolveWaveform, binPeaks,
  barAngle, angleToSeconds, playedBars,
} from './voiceWave.js';

const good = (n = 100) => Array.from({ length: 48 }, (_, i) => (i * 5 + n) % 256);

describe('validWaveform', () => {
  test('accepts exactly 48 integers 0..255 and returns the same array', () => {
    const w = good();
    expect(validWaveform(w)).toBe(w);
    expect(validWaveform(Array(48).fill(0))).not.toBeNull();
    expect(validWaveform(Array(48).fill(255))).not.toBeNull();
  });
  test.each([
    ['too short', Array(47).fill(10)], ['too long', Array(49).fill(10)],
    ['above 255', [...good().slice(1), 256]], ['negative', [...good().slice(1), -1]],
    ['fraction', [...good().slice(1), 1.5]], ['string', [...good().slice(1), '9']],
    ['NaN', [...good().slice(1), NaN]], ['null item', [...good().slice(1), null]],
    ['not an array', 'abc'], ['object', {}], ['null', null], ['undefined', undefined],
  ])('rejects %s without repairing it', (_, value) => {
    expect(validWaveform(value)).toBeNull();
  });
});

describe('fallbackWaveform / resolveWaveform', () => {
  test('48 ints in 60..200, identical for the same seed, different for another', () => {
    const a = fallbackWaveform('msg-1');
    expect(a).toHaveLength(WAVE_BARS);
    expect(a.every((v) => Number.isInteger(v) && v >= 60 && v <= 200)).toBe(true);
    expect(fallbackWaveform('msg-1')).toEqual(a);
    expect(fallbackWaveform('msg-2')).not.toEqual(a);
  });
  test('tolerates a missing seed', () => {
    expect(fallbackWaveform(undefined)).toHaveLength(48);
    expect(fallbackWaveform(null)).toEqual(fallbackWaveform(undefined));
  });
  test('a valid waveform wins; a bad or missing one falls back to the seeded ring', () => {
    const w = good();
    expect(resolveWaveform({ waveform: w }, 's')).toBe(w);
    expect(resolveWaveform({ waveform: [1, 2, 3] }, 's')).toEqual(fallbackWaveform('s'));
    expect(resolveWaveform({}, 's')).toEqual(fallbackWaveform('s'));
    expect(resolveWaveform(null, 's')).toEqual(fallbackWaveform('s'));
    expect(resolveWaveform(undefined, 's')).toEqual(fallbackWaveform('s'));
  });
});

describe('binPeaks', () => {
  test('loudest window is 255, silent windows are floored at 8, always 48 ints', () => {
    // one loud sample in window 0 and a half-as-loud one in window 24 of a 48 s take
    const out = binPeaks([{ t: 100, v: 1 }, { t: 24500, v: 0.5 }], 48000);
    expect(out).toHaveLength(48);
    expect(out[0]).toBe(255);
    expect(out[24]).toBe(Math.ceil(0.5 * 255));
    expect(out[10]).toBe(WAVE_FLOOR);
    expect(out.every((v) => Number.isInteger(v) && v >= WAVE_FLOOR && v <= 255)).toBe(true);
  });
  test('takes the max within a window and clamps late/early samples into range', () => {
    const out = binPeaks([{ t: 0, v: 0.2 }, { t: 500, v: 0.4 }, { t: 999999, v: 0.1 }, { t: -50, v: 0.3 }], 1000);
    expect(out[24]).toBe(255); // 0.4 is the loudest overall
    expect(out[0]).toBe(Math.ceil((0.3 / 0.4) * 255)); // early sample clamps into window 0, max wins
    expect(out[47]).toBe(Math.ceil((0.1 / 0.4) * 255));
  });
  test.each([
    ['no samples', [], 1000], ['not an array', null, 1000], ['no duration', [{ t: 1, v: 1 }], 0],
    ['all silent', [{ t: 1, v: 0 }, { t: 2, v: 0 }], 1000],
    ['only non-finite', [{ t: NaN, v: 1 }, { t: 1, v: Infinity }], 1000],
  ])('returns null (send omits the field) for %s', (_, samples, d) => {
    expect(binPeaks(samples, d)).toBeNull();
  });
  test('the binned result is a valid server waveform', () => {
    expect(validWaveform(binPeaks([{ t: 5, v: 0.7 }], 2000))).not.toBeNull();
  });
});

describe('geometry', () => {
  test('bar 0 is at 12 o\'clock and angles run clockwise', () => {
    expect(barAngle(0)).toBe(0);
    expect(barAngle(12)).toBeCloseTo(Math.PI / 2);
    expect(barAngle(24)).toBeCloseTo(Math.PI);
  });
  test('angleToSeconds maps 12/3/6/9 o\'clock to 0, 25, 50, 75 percent', () => {
    expect(angleToSeconds(0, -50, 40)).toBeCloseTo(0);
    expect(angleToSeconds(50, 0, 40)).toBeCloseTo(10);
    expect(angleToSeconds(0, 50, 40)).toBeCloseTo(20);
    expect(angleToSeconds(-50, 0, 40)).toBeCloseTo(30);
    expect(angleToSeconds(-1, -50, 40)).toBeGreaterThan(39); // just left of 12 is the end
  });
  test('playedBars includes the bar at the playhead and caps at 48', () => {
    expect(playedBars(0, 40)).toBe(0);
    expect(playedBars(1, 0)).toBe(0);
    expect(playedBars(0.01, 48)).toBe(1);
    expect(playedBars(10, 48)).toBe(11);
    expect(playedBars(48, 48)).toBe(48);
    expect(playedBars(99, 48)).toBe(48);
  });
});
