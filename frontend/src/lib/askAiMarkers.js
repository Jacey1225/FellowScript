// Citation markers in Ask AI replies: "[1]", "[1][2]", "[1, 2]".
// The backend sends clean text with [n] markers and the source list separately
// (build spec §5). A marker with no matching source is dropped, never shown raw;
// markers sit after the punctuation that ends the clause ("lasts. [1]").
const RUN = /(?:[ \t]*\[\d+(?:\s*,\s*\d+)*\])+/;
const RUN_G = new RegExp(RUN.source, 'g');
const BEFORE_PUNCT = new RegExp(`(${RUN.source})([.,;:!?]+)`, 'g');

export function markerNumbers(run) {
  return [...run.matchAll(/\d+/g)].map(m => Number(m[0]));
}

// Source numbers a reply may cite: each source's own n, else its 1-based position.
export function validMarkerSet(sources) {
  const set = new Set();
  (Array.isArray(sources) ? sources : []).forEach((s, i) => {
    set.add(Number.isFinite(s?.n) ? s.n : i + 1);
  });
  return set;
}

// -> [{type:'text', value} | {type:'markers', ns:[1,2]}]. Unmatched numbers are
// removed; a run with no valid number vanishes (with the space before it).
export function splitMarkers(text, valid) {
  const str = String(text ?? '').replace(BEFORE_PUNCT, (_m, run, punct) => `${punct}${run}`);
  const out = [];
  let last = 0;
  for (const m of str.matchAll(RUN_G)) {
    if (m.index > last) out.push({ type: 'text', value: str.slice(last, m.index) });
    const ns = [...new Set(markerNumbers(m[0]).filter(n => valid.has(n)))];
    if (ns.length) out.push({ type: 'markers', ns });
    last = m.index + m[0].length;
  }
  if (last < str.length) out.push({ type: 'text', value: str.slice(last) });
  return out;
}
