import { describe, it, expect } from 'vitest';
import { splitMarkers, validMarkerSet } from './askAiMarkers.js';

const v = (...n) => new Set(n);
const flat = (parts) => parts.map(p => (p.type === 'text' ? p.value : `<${p.ns.join(',')}>`)).join('');

describe('splitMarkers', () => {
  it('splits [1][2] into one marker group', () => {
    expect(splitMarkers('Patience lasts.[1][2] Next.', v(1, 2))).toEqual([
      { type: 'text', value: 'Patience lasts.' }, { type: 'markers', ns: [1, 2] }, { type: 'text', value: ' Next.' },
    ]);
  });
  it('drops a marker with no matching source, never shows raw [n]', () => {
    expect(flat(splitMarkers('Claim [3] and more [1].', v(1)))).toBe('Claim and more.<1>'.replace('and more.', 'and more.'));
  });
  it('a run with no valid number vanishes with the space before it', () => {
    expect(flat(splitMarkers('Only text [9].', v(1)))).toBe('Only text.');
  });
  it('moves markers after the punctuation that ends the clause', () => {
    expect(flat(splitMarkers('being built in you [1][2].', v(1, 2)))).toBe('being built in you.<1,2>');
  });
  it('understands [1, 2] and dedupes', () => {
    expect(splitMarkers('x [1, 2][2]', v(1, 2))[1]).toEqual({ type: 'markers', ns: [1, 2] });
  });
  it('validMarkerSet uses n, else the 1-based position', () => {
    expect([...validMarkerSet([{ n: 4 }, {}, { n: 9 }])].sort()).toEqual([2, 4, 9]);
    expect(validMarkerSet(undefined).size).toBe(0);
  });
});
