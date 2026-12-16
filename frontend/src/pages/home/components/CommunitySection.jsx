import React from 'react';
import { Link } from 'react-router-dom';
import { COMMUNITY } from '../content.js';
import { BrokenHeading } from './FamilySection.jsx';
import Pic from './Pic.jsx';
import Spark from './Spark.jsx';
import chatWebp from '../../../assets/home/img/chat-card.webp';
import chatPng from '../../../assets/home/img/chat-card.png';

export default function CommunitySection({ cta, exploreOn }) {
  return (
    <section id="comm" aria-labelledby="comm-h">
      <div className="eye">{COMMUNITY.eyebrow}</div>
      <BrokenHeading id="comm-h" lines={COMMUNITY.headingLines} />
      <ul className="perks">
        {COMMUNITY.perks.map((perk) => (
          <li key={perk} tabIndex={0}><Spark /><span>{perk}</span></li>
        ))}
      </ul>
      <Link className="btn g w" to={cta}>{COMMUNITY.cta} <span className="ar" aria-hidden="true">{'→'}</span></Link>
      {exploreOn && <Link className="btn o w browse" to="/explore">{COMMUNITY.browse}</Link>}
      <figure className="chat">
        <Pic webp={chatWebp} png={chatPng} width="520" height="720" alt={COMMUNITY.chatAlt} loading="lazy" />
      </figure>
    </section>
  );
}
