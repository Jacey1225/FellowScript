import React from 'react';
import { Link } from 'react-router-dom';
import { CLOSING } from '../content.js';

// Closing call to action between 04 Pricing and the footer. The quote uses the
// shared gold-edge reveal (.rv/.rvi), so it is plain visible text without
// script or @property, shown at once under reduced motion, and needs no hover.
export default function ClosingSection({ cta }) {
  return (
    <section id="close" aria-labelledby="close-q">
      <blockquote className="rv" id="close-q">
        <span className="rvi">
          &ldquo;{CLOSING.quoteLead} <span className="dim">{CLOSING.quoteTail}&rdquo;</span>
        </span>
      </blockquote>
      <div className="eye cite">{CLOSING.cite}</div>
      <Link className="btn g" to={cta}>{CLOSING.join} <span className="ar" aria-hidden="true">{'\u2192'}</span></Link>
      <Link className="btn o" to={CLOSING.readHref}>{CLOSING.read}</Link>
    </section>
  );
}
