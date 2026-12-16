// Design-space constants for the desktop stage (1440 x 4268). Shared by the
// axis, pulse and section code so no offset is typed twice. Pure data.
export const STAGE_W = 1440;
export const STAGE_H = 4268;
export const DESKTOP_MIN = 700; // below this width the phone layout is used

// [section id, top offset in stage units]
export const SEC = [
  ['fam', 1322],
  ['prob', 1558],
  ['comm', 2290],
  ['price', 3130],
];

// Segments of the vertical axis line (stage units); the gaps hold the hands band and the stat columns.
export const SEGS = [[128, 320], [888, 990], [1190, 1500], [2230, 4100]];
export const BRIDGE_TOP = 990;  // end of the upper broken-axis piece
export const BRIDGE_BOT = 1190; // start of the lower broken-axis piece
export const BRIDGE_REACH = 80; // how far the hands pull the broken ends together (x p)

export const PULSE_START = 90;
export const PULSE_END = 4100;
export const PULSE_GAP = [1500, 2230]; // the pulse hides while it crosses the stat columns

export const FILL_LINE = 0.55;   // the gold fills down to this fraction of the viewport height
export const NAV_OFFSET = 96;    // desktop scroll offset under the fixed top bar (stage units)
export const NAV_OFFSET_PHONE = 72;
