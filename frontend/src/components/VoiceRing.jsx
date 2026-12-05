// Task 20261204-voice-design-f. The radial waveform: 48 rounded bars from
// 12 o'clock clockwise. Bars up to the playback position are gold. Purely
// decorative (aria-hidden); the controls around it carry the labels.
import React from 'react';
import { WAVE_BARS, barAngle, playedBars } from '../lib/voiceWave.js';

export default function VoiceRing({
  waveform, position = 0, duration = 0, size, inner, minLen, maxLen, barWidth, hairline = false,
}) {
  const c = size / 2;
  const played = playedBars(position, duration);
  const bars = [];
  for (let i = 0; i < WAVE_BARS; i += 1) {
    const len = minLen + (waveform[i] / 255) * (maxLen - minLen);
    const a = barAngle(i);
    const sin = Math.sin(a);
    const cos = -Math.cos(a);
    bars.push(
      <line
        key={i}
        x1={c + sin * inner}
        y1={c + cos * inner}
        x2={c + sin * (inner + len)}
        y2={c + cos * (inner + len)}
        strokeWidth={barWidth}
        strokeLinecap="round"
        className={i < played ? 'voice-bar-played' : 'voice-bar-unplayed'}
      />,
    );
  }
  return (
    <svg className="voice-ring-svg" width={size} height={size} viewBox={`0 0 ${size} ${size}`} aria-hidden="true" focusable="false">
      {hairline && <circle cx={c} cy={c} r={hairline} fill="none" strokeWidth="1" className="voice-ring-hairline" />}
      {bars}
    </svg>
  );
}
