import React from 'react';
import { Link } from 'react-router-dom';
import { HERO } from '../content.js';
import Pic from './Pic.jsx';
import BracketFrame from './BracketFrame.jsx';
import headlineWebp from '../../../assets/home/img/headline.webp';
import headlinePng from '../../../assets/home/img/headline.png';
import angelsWebp from '../../../assets/home/img/b-angels.webp';
import angelsPng from '../../../assets/home/img/b-angels.png';
import handsLeftWebp from '../../../assets/home/img/hands-left.webp';
import handsLeftPng from '../../../assets/home/img/hands-left.png';
import handsRightWebp from '../../../assets/home/img/hands-right.webp';
import handsRightPng from '../../../assets/home/img/hands-right.png';

// The ladder arch with the star; the angels art sits over it twice (dim base + lit layer for the lantern).
function LadderArt() {
  return (
    <svg width="380" height="840" viewBox="0 0 380 840" aria-hidden="true" focusable="false">
      <path d="M25 796V236A165 165 0 0 1 355 236V796Z" stroke="#FFB000" strokeWidth="1.5" fill="none" />
      <path d="M15 804V236A175 175 0 0 1 365 236V804Z" stroke="#7A4400" fill="none" />
      <g className="star">
        <polygon points="190.0,0.0 193.4,35.7 207.1,26.9 198.3,40.6 234.0,44.0 198.3,47.4 207.1,61.1 193.4,52.3 190.0,88.0 186.6,52.3 172.9,61.1 181.7,47.4 146.0,44.0 181.7,40.6 172.9,26.9 186.6,35.7" fill="#FFB000" />
        <line x1="100" y1="44" x2="138" y2="44" stroke="#7A4400" />
        <line x1="242" y1="44" x2="280" y2="44" stroke="#7A4400" />
      </g>
    </svg>
  );
}

export default function Hero({ cta }) {
  const { verse } = HERO;
  return (
    <>
      <h1 id="hl">
        <Pic webp={headlineWebp} png={headlinePng} alt={HERO.h1Alt} width="489" height="780" />
      </h1>
      <div id="ladder">
        <LadderArt />
        <Pic className="angels" webp={angelsWebp} png={angelsPng} width="357" height="680" />
        <Pic className="angels lit" webp={angelsWebp} png={angelsPng} width="357" height="680" aria-hidden="true" />
        <button className="starbtn" type="button" aria-label={HERO.starAria} />
      </div>
      <button id="labelbtn" type="button" aria-label={HERO.starAria}>{HERO.starLabel}</button>
      <div id="intro">
        <div className="eye">{HERO.eyebrow}</div>
        <p>{HERO.promise}</p>
        <Link className="btn g w" to={cta}>Begin your journey <span className="ar" aria-hidden="true">{'→'}</span></Link>
        <Link className="btn o w" to="/download">Read scripture</Link>
      </div>
      <div id="verse" className="bf" tabIndex={0}>
        <BracketFrame />
        <div className="vt">
          <div className="eye">{verse.eyebrow}</div>
          <blockquote>{verse.lines[0]}<br />{verse.lines[1]}</blockquote>
          <div className="eye">{verse.ref}</div>
        </div>
      </div>
      <div id="hands" aria-hidden="true">
        <Pic id="hl-l" webp={handsLeftWebp} png={handsLeftPng} width="780" height="600" />
        <Pic id="hl-r" webp={handsRightWebp} png={handsRightPng} width="660" height="600" />
      </div>
      <div id="eyeb" className="eye">{HERO.strip.eyebrow}</div>
      <a id="pill" className="pill" href="#fam">{HERO.strip.pill}</a>
    </>
  );
}
