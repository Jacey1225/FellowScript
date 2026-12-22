import React from 'react';
import { Link } from 'react-router-dom';

// Fixed top bar. Every link the live home page had is kept: logo -> "/",
// Read -> /download (regardless of device), Explore only when the runtime
// probe says it is on, Account only when signed in, and the hero CTA target.
export default function TopBar({ cta, exploreOn, signedIn }) {
  return (
    <header id="nav">
      <div className="nav-in">
        <Link className="logo" to="/">FellowScript</Link>
        <nav className="links" aria-label="Main">
          <a href="#top">Home</a>
          <Link to="/download">Read</Link>
          {exploreOn && <Link to="/explore">Explore</Link>}
          {signedIn && <Link to="/account">Account</Link>}
        </nav>
        <Link className="btn g cta" to={cta}>Begin your journey <span className="ar" aria-hidden="true">{'→'}</span></Link>
      </div>
    </header>
  );
}
