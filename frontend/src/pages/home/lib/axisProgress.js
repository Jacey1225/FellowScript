// Pure maths for the gold axis thread: how far it is filled, where the dot
// rides, how the hands pull the broken axis together, which section is current.
import { SEC, SEGS, BRIDGE_TOP, BRIDGE_BOT, BRIDGE_REACH, FILL_LINE, STAGE_H } from './layout.js';
import { clamp } from './math.js';

// Stage-space y the gold has reached. stageTop is the stage's viewport top, z the design scale.
export function fillY({ viewH, stageTop, z, reduced }) {
  if (reduced) return STAGE_H; // fully drawn
  return (viewH * FILL_LINE - stageTop) / z;
}

// y of the dot while the fill is inside a lit segment, otherwise null.
export function dotY(fill, reduced) {
  if (reduced) return null;
  let y = null;
  SEGS.forEach(([a, b]) => { if (fill >= a && fill <= b) y = fill; });
  return y;
}

// End points of the two broken-axis pieces. p is the hands' reach 0..1.
export function bridgeEnds(fill, p, reduced) {
  const reach = BRIDGE_REACH * p;
  return {
    topY2: BRIDGE_TOP + (fill > BRIDGE_TOP || reduced ? reach : 0),
    botY2: BRIDGE_BOT - (fill > BRIDGE_BOT || reduced ? reach : 0),
  };
}

// Desktop: the last section whose top (minus 70) the fill has passed; 'fam' before any.
export function sectionFromFill(fill) {
  let sec = 'fam';
  SEC.forEach(([k, top]) => { if (fill >= top - 70) sec = k; });
  return sec;
}

// Phone: the last section whose top is above the middle of the screen.
export function sectionFromTops(tops, viewH) {
  let sec = SEC[0][0];
  SEC.forEach(([k], i) => { if (tops[i] < viewH * 0.5) sec = k; });
  return sec;
}

// Whole-page scroll progress 0..1.
export function scrollProgress(scrollY, scrollHeight, viewH) {
  return clamp(scrollY / (scrollHeight - viewH || 1), 0, 1);
}

// Phone gutter: which section nodes are lit at this progress.
export function nodesLit(nodeTops, gutterH, prog, reduced) {
  const reach = gutterH * (reduced ? 1 : prog);
  return nodeTops.map((t) => t <= reach);
}
