import React from 'react';
import { useAuth } from '../context/AuthContext.jsx';
import { useExploreEnabled } from '../hooks/useExploreEnabled.js';
import './home/styles/index.js';
import HomeSeoHead from './home/components/HomeSeoHead.jsx';
import TopBar from './home/components/TopBar.jsx';
import SideRail from './home/components/SideRail.jsx';
import BottomDock from './home/components/BottomDock.jsx';
import Grid from './home/components/Grid.jsx';
import Axis from './home/components/Axis.jsx';
import Hero from './home/components/Hero.jsx';
import FamilySection from './home/components/FamilySection.jsx';
import ProblemSection from './home/components/ProblemSection.jsx';
import CommunitySection from './home/components/CommunitySection.jsx';
import PricingSection from './home/components/PricingSection.jsx';
import Footer from './home/components/Footer.jsx';
import Gutter from './home/components/Gutter.jsx';

// Home, "The Ladder" (task 20261216-web-home-ladder-rebuild). A thin composer:
// the sections, effects and copy live under ./home. Nothing here touches
// window or document while rendering, so the build-time prerender is safe.
export default function Home() {
  const { user } = useAuth();
  const signedIn = !!user;
  const cta = signedIn ? '/reader' : '/signin';
  // Runtime probe only (false during prerender, so the static bytes never include it).
  const exploreOn = useExploreEnabled();

  return (
    <div className="ladder">
      <HomeSeoHead />
      <div id="desk">
        <TopBar cta={cta} exploreOn={exploreOn} signedIn={signedIn} />
        <main id="stage">
          <span id="top" />
          <Grid />
          <Axis />
          <SideRail />
          <Hero cta={cta} />
          <FamilySection />
          <ProblemSection />
          <CommunitySection cta={cta} exploreOn={exploreOn} />
          <PricingSection signedIn={signedIn} />
          <Footer exploreOn={exploreOn} signedIn={signedIn} />
          <Gutter />
          <div id="grainov" aria-hidden="true" />
        </main>
      </div>
      <BottomDock />
    </div>
  );
}
