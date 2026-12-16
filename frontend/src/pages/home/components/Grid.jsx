import React from 'react';
import { STAGE_H } from '../lib/layout.js';

// Decorative hairline grid, hatch marks and crosses behind the hero (aria-hidden).
const COLS = [80];
for (let k = 0; k <= 10; k += 1) COLS.push(164 + 108 * k, 188 + 108 * k);
COLS.push(1352);

const HATCH_RIGHT = Array.from({ length: 10 }, (_, i) => 1200 + 11 * i);
const HATCH_LEFT = Array.from({ length: 10 }, (_, i) => 80 + 11 * i);
const CROSSES = [[28, 838], [1388, 92], [1388, 2348]];

export default function Grid() {
  return (
    <svg id="grid" width="1440" height={STAGE_H} viewBox={`0 0 1440 ${STAGE_H}`} aria-hidden="true" focusable="false">
      {COLS.map((x) => <line key={x} x1={x} y1="72" x2={x} y2={STAGE_H} stroke="#2A2A2A" strokeWidth="1" opacity=".5" />)}
      {CROSSES.map(([x, y]) => (
        <g key={`${x}-${y}`} stroke="#9C9A96" strokeWidth="1" fill="none" strokeLinecap="round">
          <path d={`M${x} ${y}h24v24h-24z`} />
          <path d={`M${x + 5} ${y + 12}h14M${x + 12} ${y + 5}v14`} />
        </g>
      ))}
      {HATCH_RIGHT.map((x) => <line key={`r${x}`} x1={x} y1="150" x2={x + 12} y2="170" stroke="#9C9A96" strokeWidth="2" />)}
      {HATCH_LEFT.map((x) => <line key={`l${x}`} x1={x} y1="848" x2={x + 12} y2="868" stroke="#9C9A96" strokeWidth="2" />)}
      <line x1="80" y1="900" x2="1360" y2="900" stroke="#2A2A2A" strokeWidth="1" />
      <line x1="80" y1="1500" x2="1360" y2="1500" stroke="#2A2A2A" strokeWidth="1" />
      <path d="M826 118L900 104H1000" stroke="#FFB000" strokeWidth="1" fill="none" strokeLinecap="round" />
      <circle cx="1000" cy="104" r="3" fill="#FFB000" />
    </svg>
  );
}
