import React from 'react';
import { PROBLEM } from '../content.js';

// Three stat columns. Hover/focus (mouse), nearest-centre (touch tablet) or
// swipe (phone) lights one; the hook toggles "on" and the dots.
export default function ProblemSection() {
  const cols = PROBLEM.columns;
  return (
    <section id="prob" aria-labelledby="prob-h">
      <div className="eye">{PROBLEM.eyebrow}</div>
      <h2 className="ph rv" id="prob-h"><span className="rvi">{PROBLEM.heading}</span></h2>
      <div className="cols">
        {cols.map((c) => (
          <article className="col" tabIndex={0} key={c.id}>
            <div className="eye">{c.label}</div>
            <div className="num">{c.percent}%</div>
            <p className="claim">{c.sentence}</p>
            <p className="src"><a href={c.source.href} target="_blank" rel="noopener noreferrer">{c.source.text}</a></p>
            <div className="hair" aria-hidden="true"><i /></div>
            <p className="ans">{c.solution}</p>
          </article>
        ))}
      </div>
      <div className="cdots" aria-hidden="true">
        {cols.map((c, i) => <i key={c.id} className={i === 0 ? 'on' : undefined} />)}
      </div>
    </section>
  );
}
