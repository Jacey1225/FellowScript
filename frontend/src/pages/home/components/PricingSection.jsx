import React from 'react';
import { Link } from 'react-router-dom';
import { PRICING } from '../content.js';
import { BrokenHeading } from './FamilySection.jsx';
import BracketFrame from './BracketFrame.jsx';

function PlanCard({ plan, signedIn }) {
  const to = signedIn ? '/account' : plan.href;
  return (
    <article className={`plan bf ${plan.id}`} tabIndex={0}>
      <BracketFrame />
      {plan.badge && <span className="badge">{plan.badge}</span>}
      <div className="eye">{plan.name}</div>
      <div className="pr">
        {plan.from && <small>From</small>}
        <b>{plan.price}</b>
        {plan.per && <em>{plan.per}</em>}
      </div>
      <p className="psub">{plan.sub}</p>
      <div className="hair" aria-hidden="true"><i /></div>
      <ul>
        {plan.perks.map((perk) => <li key={perk}><i aria-hidden="true" />{perk}</li>)}
      </ul>
      <Link className={`btn ${plan.primary ? 'g' : 'o'} w`} to={to}>{plan.cta}</Link>
    </article>
  );
}

export default function PricingSection({ signedIn }) {
  return (
    <section id="price" aria-labelledby="price-h">
      <div className="eye">{PRICING.eyebrow}</div>
      <BrokenHeading id="price-h" lines={PRICING.headingLines} />
      <p className="lede">{PRICING.lede}</p>
      <div className="plans">
        {PRICING.plans.map((p) => <PlanCard key={p.id} plan={p} signedIn={signedIn} />)}
      </div>
    </section>
  );
}
