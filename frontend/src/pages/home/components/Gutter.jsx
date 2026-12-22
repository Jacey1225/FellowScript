import React from 'react';
import { SECTION_LINKS } from '../content.js';

// Phone-only left line: fills with page progress, one diamond node per section.
export default function Gutter() {
  return (
    <div id="gutter" aria-hidden="true">
      <i className="gfill" />
      <b id="gpulse" />
      {SECTION_LINKS.map((s) => <i key={s.id} className="gn" />)}
    </div>
  );
}
