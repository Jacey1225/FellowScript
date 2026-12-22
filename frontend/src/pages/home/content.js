// All Home copy in one place (no JSX). Text, sources and plans are the live
// site's (moved out of the old Home.jsx unchanged); the price comes from the
// seat-pricing helper, never a retyped number. Group size is deliberately
// absent: no member counts anywhere on this page.
import { seatPriceCents } from '../../lib/seatPricing.js';

export const HERO = {
  eyebrow: '// FELLOWSCRIPT',
  promise: 'A friendly AI companion, a daily rhythm, and people who show up with you — every single day.',
  h1Alt: 'Lead with confidence, gather in power.',
  starLabel: 'Now with scheduled devotions',
  starAria: 'Send light down the ladder',
  verse: {
    eyebrow: '// TODAY’S VERSE',
    lines: ['“Be still, and know', 'that I am God.”'],
    ref: 'Psalm 46:10',
  },
  strip: { eyebrow: '// NOT JUST ONCE A WEEK', pill: 'Every day — not just Sunday' },
};

export const FAMILY = {
  headingLines: ['Everyone gathered', 'under Christ is called', 'to live as family.'],
  body: 'Brothers and sisters don’t show up for each other once a week — they show up every day in between. That daily rhythm, not the Sunday appointment, is the actual point. FellowScript exists to make room for it.',
};

// Survey statistics, each with a visible source (see
// .claude/pipeline/20261008-homepage-problem-carousel/stats-verification.md).
export const PROBLEM = {
  eyebrow: '// THE PROBLEM',
  heading: 'What gets in the way of growing together.',
  columns: [
    {
      id: 'private',
      label: 'KEPT PRIVATE',
      percent: 56,
      sentence: '56% of U.S. Christians say their spiritual life is entirely private.',
      source: { text: 'Barna Group & The Navigators, 2022', href: 'https://www.barna.com/trends/stat-download-spiritual-lives/' },
      solution: 'FellowScript encourages a community that invites doubt, questions, struggles, shame and the emotions that can be a barrier to experiencing God’s peace.',
    },
    {
      id: 'growth',
      label: 'TIME AND RESOURCES',
      percent: 34,
      sentence: 'Only 34% of U.S. congregations grew by 5% or more between 2015 and 2020.',
      source: { text: 'Hartford Institute, Faith Communities Today, 2020', href: 'https://goodfaithmedia.org/most-u-s-faith-communities-are-small-with-declining-attendance/' },
      solution: 'FellowScript gives churches a digital platform that organizes it all effortlessly by connecting people through an advanced, intelligent grouping system.',
    },
    {
      id: 'word',
      label: 'IN THE WORD',
      percent: 32,
      sentence: 'Only 32% of Protestant churchgoers read the Bible every day.',
      source: { text: 'LifeWay Research, 2019', href: 'https://thealabamabaptist.org/?p=102486' },
      solution: 'FellowScript uses the people around you to keep each other connected in the word, with continuous accountability check-ins and effortless devotions to pick up on together.',
    },
  ],
};

export const COMMUNITY = {
  eyebrow: '// BUILT FOR COMMUNITY',
  headingLines: ['Study together,', 'wherever you are.'],
  perks: [
    'Shared reading & highlights across all members',
    'Real-time group messaging and discussion',
    'Each member gets their own AI companion',
    'Host controls — manage who’s in the group',
  ],
  cta: 'Start a group',
  browse: 'Browse groups',
  chatAlt: 'Illustrative group chat: Morning Study, Romans 8, three short messages about verse 28.',
};

export const PRICING = {
  eyebrow: '// SIMPLE PRICING',
  headingLines: ['Start free.', 'Grow at your own pace.'],
  lede: 'The free plan needs no card. Paid plans are billed monthly and you can cancel any time.',
  plans: [
    {
      id: 'free',
      name: 'Free',
      from: false,
      price: '$0',
      sub: 'No card needed',
      perks: ['Beautiful Bible reader', '5 notes per week', '3 scheduled notifications', 'Verse highlights & bookmarks'],
      cta: 'Start reading',
      href: '/signin',
      primary: false,
    },
    {
      id: 'group',
      name: 'Group',
      from: true,
      price: `$${(seatPriceCents(1) / 100).toFixed(2)}`,
      per: '/mo',
      sub: 'Pick any number of members · Billed monthly',
      perks: ['Unlimited notes', 'Unlimited scheduled devotions', 'Unlimited notifications', 'Shared reading space & group chat', 'Live study sessions', 'Priority support'],
      cta: 'Subscribe',
      href: '/signin',
      primary: true,
      badge: 'Most popular',
    },
  ],
};

// Closing call to action, restored from the live home (copy and links unchanged).
export const CLOSING = {
  quoteLead: 'As iron sharpens iron,',
  quoteTail: 'so one person sharpens another.',
  cite: 'Proverbs 27:17',
  join: 'Join free',
  read: 'Read the Bible',
  readHref: '/download',
};

export const FOOTER = {
  tagline: 'Walk with God, together.',
  legal: '© 2026 FellowScript · Made for daily rhythm.',
};

export const SECTION_LINKS = [
  { id: 'fam', n: '01', rail: '01 Family', dock: 'Family' },
  { id: 'prob', n: '02', rail: '02 The problem', dock: 'Problem' },
  { id: 'comm', n: '03', rail: '03 Community', dock: 'Community' },
  { id: 'price', n: '04', rail: '04 Pricing', dock: 'Pricing' },
];
