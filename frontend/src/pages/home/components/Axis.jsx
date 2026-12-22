import React from 'react';
import { SEGS, BRIDGE_TOP, BRIDGE_BOT, STAGE_H } from '../lib/layout.js';

// The vertical gold axis (desktop). Base line, lit line (clipped to how far
// the page has been read), the broken-axis bridges, the riding dot and the
// pulse. All animated parts are driven by hooks through the ids below.
const DIAMONDS = 'M780 2292l6 6-6 6-6-6zM780 3132l6 6-6 6-6-6zM780 4094l6 6-6 6-6-6z';

function Lines() {
  return SEGS.map(([a, b]) => <line key={a} x1="780" y1={a} x2="780" y2={b} />);
}

export default function Axis() {
  return (
    <svg id="axis" width="1440" height={STAGE_H} viewBox={`0 0 1440 ${STAGE_H}`} aria-hidden="true" focusable="false">
      <g id="axis-base" stroke="#7A4400" strokeWidth="1" opacity=".7">
        <Lines />
        <path d={DIAMONDS} fill="#080705" />
      </g>
      <clipPath id="fillclip"><rect id="fillrect" x="700" y="0" width="160" height="0" /></clipPath>
      <g id="axis-lit" stroke="#FFB000" strokeWidth="1" clipPath="url(#fillclip)">
        <Lines />
        <path d={DIAMONDS} fill="#FFB000" />
      </g>
      <g stroke="#FFB000" strokeWidth="1">
        <line id="br-top" x1="780" y1={BRIDGE_TOP} x2="780" y2={BRIDGE_TOP} />
        <line id="br-bot" x1="780" y1={BRIDGE_BOT} x2="780" y2={BRIDGE_BOT} />
      </g>
      <circle id="axis-dot" cx="780" cy="0" r="3" fill="#FFB000" opacity="0" />
      <defs>
        <linearGradient id="pg" gradientUnits="userSpaceOnUse" x1="0" y1="0" x2="0" y2="100">
          <stop offset="0" stopColor="#FFB000" stopOpacity="0" />
          <stop offset="1" stopColor="#FFE3A6" />
        </linearGradient>
      </defs>
      <g id="pulse" opacity="0">
        <line id="pl" x1="780" y1="0" x2="780" y2="100" stroke="url(#pg)" strokeWidth="4" />
        <circle id="pg1" cx="780" cy="0" r="24" fill="#FFB000" opacity=".28" />
        <circle id="pg2" cx="780" cy="0" r="6" fill="#FFE3A6" />
      </g>
    </svg>
  );
}
