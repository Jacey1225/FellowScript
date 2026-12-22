import React from 'react';

const base = { viewBox: '0 0 24 24', fill: 'none', stroke: 'currentColor', strokeWidth: 2, strokeLinecap: 'round', strokeLinejoin: 'round', 'aria-hidden': true, focusable: 'false' };

// Four-point star: the Ask AI avatar mark (replaces the robot icon).
export const StarIcon = () => (
  <svg viewBox="0 0 24 24" fill="currentColor" aria-hidden="true" focusable="false"><path d="M12 2.5l2.2 7.3 7.3 2.2-7.3 2.2L12 21.5l-2.2-7.3L2.5 12l7.3-2.2z" /></svg>
);
export const BookIcon = () => (
  <svg {...base}><path d="M2 5.5C4.5 4.5 8 4.500 12 7c4-2.5 7.500-2.5 10-1.500V19c-2.5-1-6-1-10 1.500C8 18 4.500 18 2 19z" /><path d="M12 7v13.500" /></svg>
);
export const LinkIcon = () => (
  <svg {...base}><path d="M10 13a5 5 0 0 0 7.07 0l3-3a5 5 0 0 0-7.07-7.07l-1.5 1.5" /><path d="M14 11a5 5 0 0 0-7.07 0l-3 3a5 5 0 0 0 7.07 7.07l1.5-1.5" /></svg>
);
export const ChevronDown = ({ open }) => (
  <svg {...base} className="ai-chev" style={{ transform: open ? 'rotate(180deg)' : 'none' }}><path d="M6 9l6 6 6-6" /></svg>
);
export const ChevronRight = () => (
  <svg {...base} width="16" height="16"><path d="M9 6l6 6-6 6" /></svg>
);
export const ExternalIcon = () => (
  <svg {...base} className="ai-source-ext"><path d="M18 13v6a2 2 0 0 1-2 2H5a2 2 0 0 1-2-2V8a2 2 0 0 1 2-2h6" /><path d="M15 3h6v6" /><path d="M10 14L21 3" /></svg>
);
export const NoteIcon = () => (
  <svg {...base} width="14" height="14"><path d="M14 3H7a2 2 0 0 0-2 2v14a2 2 0 0 0 2 2h10a2 2 0 0 0 2-2V8z" /><path d="M14 3v5h5M9 13h6M9 17h6" /></svg>
);
