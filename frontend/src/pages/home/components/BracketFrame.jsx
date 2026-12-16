import React from 'react';

// Hairline border plus four fixed-size corner arms. Pure CSS, no stretched SVG,
// so the corners stay square at every card width (the prototype's phone bug).
export default function BracketFrame() {
  return (
    <span className="brk" aria-hidden="true">
      <i className="c1" /><i className="c2" /><i className="c3" /><i className="c4" />
    </span>
  );
}
