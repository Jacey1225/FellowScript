import React from 'react';
import { SECTION_LINKS } from '../content.js';

// Phone bottom tab dock (hidden by CSS on wider screens).
export default function BottomDock() {
  return (
    <nav id="dock" aria-label="Sections">
      <i id="dockfill" aria-hidden="true" />
      {SECTION_LINKS.map((s) => (
        <a key={s.id} href={`#${s.id}`} data-s={s.id}><b>{s.n}</b>{s.dock}</a>
      ))}
    </nav>
  );
}
