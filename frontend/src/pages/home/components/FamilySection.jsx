import React from 'react';
import { FAMILY } from '../content.js';

// Heading lines separated by <br>; the .rv/.rvi pair is the gold-edge reveal hook.
export function BrokenHeading({ lines, id }) {
  return (
    <h2 className="rv" id={id}>
      <span className="rvi">
        {lines.map((l, i) => (
          <React.Fragment key={l}>{i > 0 && <br />}{l}</React.Fragment>
        ))}
      </span>
    </h2>
  );
}

export default function FamilySection() {
  return (
    <section id="fam" aria-labelledby="fam-h">
      <BrokenHeading id="fam-h" lines={FAMILY.headingLines} />
      <p>{FAMILY.body}</p>
    </section>
  );
}
