import { describe, test, expect } from 'vitest';
import { fillY, dotY, bridgeEnds, sectionFromFill, sectionFromTops, scrollProgress, nodesLit } from './axisProgress.js';
import { STAGE_H } from './layout.js';

describe('axis progress', () => {
  test('fill follows the 55% viewport line in stage units', () => {
    expect(fillY({ viewH: 1000, stageTop: 0, z: 1, reduced: false })).toBe(550);
    expect(fillY({ viewH: 1000, stageTop: -1000, z: 0.5, reduced: false })).toBe(3100);
    expect(fillY({ viewH: 1000, stageTop: 300, z: 1, reduced: false })).toBe(250);
  });
  test('reduced motion draws the whole axis', () => {
    expect(fillY({ viewH: 1000, stageTop: 5000, z: 1, reduced: true })).toBe(STAGE_H);
  });
  test('dot rides only inside lit segments and never under reduced motion', () => {
    expect(dotY(200, false)).toBe(200);
    expect(dotY(600, false)).toBeNull();
    expect(dotY(1300, false)).toBe(1300);
    expect(dotY(200, true)).toBeNull();
  });
  test('hands pull the broken ends together only once the fill passed them', () => {
    expect(bridgeEnds(500, 1, false)).toEqual({ topY2: 990, botY2: 1190 });
    expect(bridgeEnds(1000, 1, false)).toEqual({ topY2: 1070, botY2: 1190 });
    expect(bridgeEnds(1300, 0.5, false)).toEqual({ topY2: 1030, botY2: 1150 });
    expect(bridgeEnds(0, 0.35, true).topY2).toBeCloseTo(1018);
  });
  test('current section from fill and from tops', () => {
    expect(sectionFromFill(0)).toBe('fam');
    expect(sectionFromFill(1500)).toBe('prob');
    expect(sectionFromFill(3100)).toBe('price');
    expect(sectionFromTops([900, 1500, 2000, 3000], 800)).toBe('fam');
    expect(sectionFromTops([-200, 300, 900, 1400], 800)).toBe('prob');
  });
  test('scroll progress is clamped and survives a zero-length page', () => {
    expect(scrollProgress(0, 2000, 1000)).toBe(0);
    expect(scrollProgress(500, 2000, 1000)).toBe(0.5);
    expect(scrollProgress(5000, 2000, 1000)).toBe(1);
    expect(scrollProgress(0, 1000, 1000)).toBe(0);
  });
  test('gutter nodes light as the line reaches them; all lit when reduced', () => {
    expect(nodesLit([10, 500, 900], 1000, 0.5, false)).toEqual([true, true, false]);
    expect(nodesLit([10, 500, 900], 1000, 0, true)).toEqual([true, true, true]);
  });
});
