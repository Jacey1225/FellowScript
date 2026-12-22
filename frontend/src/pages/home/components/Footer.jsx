import React from 'react';
import { Link } from 'react-router-dom';
import { FOOTER } from '../content.js';
import markSvg from '../../../assets/home/img/fellowscript-mark.svg';

// Footer links are the live ones. Download is a plain <a> to the real,
// prerendered, crawlable /download/ URL (a HashRouter Link would only give "#/download").
export default function Footer({ exploreOn, signedIn }) {
  return (
    <footer id="foot">
      <div className="fl">{FOOTER.tagline}</div>
      <nav className="fk" aria-label="Footer">
        <Link to="/">Home</Link>
        <Link to="/download">Read</Link>
        <a href="/download/">Download</a>
        {exploreOn && <Link to="/explore">Explore</Link>}
        {signedIn && <Link to="/account">Account</Link>}
      </nav>
      <div className="fr">{FOOTER.legal}</div>
      <img className="fm" src={markSvg} alt="" width="48" height="48" />
    </footer>
  );
}
