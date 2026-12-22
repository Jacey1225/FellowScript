import React from 'react';
import { SECTION_LINKS } from '../content.js';

// Desktop left rail. The active item gets class "on" and aria-current from the axis hook.
export default function SideRail() {
  return (
    <nav id="rail" aria-label="Page sections">
      <ul>
        {SECTION_LINKS.map((s) => (
          <li key={s.id} data-s={s.id}><a href={`#${s.id}`}>{s.rail}</a></li>
        ))}
      </ul>
    </nav>
  );
}
