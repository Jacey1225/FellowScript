// Copy, prices and the no-group-size rule for the Ladder home.
import React from 'react';
import fs from 'fs';
import path from 'path';
import { fileURLToPath } from 'url';
import { describe, test, expect, vi, afterEach } from 'vitest';
import { render, screen, cleanup } from '@testing-library/react';
import { MemoryRouter } from 'react-router-dom';
import Home from '../Home.jsx';
import { SEAT_PRICING, seatPriceCents } from '../../lib/seatPricing.js';

vi.mock('../../context/AuthContext.jsx', () => ({ useAuth: () => ({ user: null }) }));
afterEach(() => cleanup());
const renderHome = () => render(<MemoryRouter initialEntries={['/']}><Home /></MemoryRouter>);

// The grep gate: no group size anywhere in the shipped home markup or source.
const GROUP_SIZE = /\bup to eight\b|\beight\b|\bof 8\b|\b\d+ of \d+ members?\b|\bmembers? of \d+\b/i;

describe('group size is left out', () => {
  test('rendered home text and attributes carry no member count', () => {
    const { container } = renderHome();
    expect(container.textContent).not.toMatch(GROUP_SIZE);
    expect(container.innerHTML).not.toMatch(GROUP_SIZE);
    expect(container.textContent).not.toContain(String(SEAT_PRICING.maxMembers));
  });
  test('home source files carry none (copy, markup, styles)', () => {
    const dir = path.dirname(fileURLToPath(import.meta.url));
    const files = [];
    const walk = (d) => fs.readdirSync(d, { withFileTypes: true }).forEach((e) => {
      const p = path.join(d, e.name);
      if (e.isDirectory()) walk(p);
      else if (/\.(jsx?|css)$/.test(e.name) && !/\.test\./.test(e.name)) files.push(p);
    });
    walk(dir);
    expect(files.length).toBeGreaterThan(20);
    files.forEach((f) => expect(fs.readFileSync(f, 'utf8'), f).not.toMatch(GROUP_SIZE));
    expect(fs.readFileSync(path.join(dir, '..', 'Home.jsx'), 'utf8')).not.toMatch(GROUP_SIZE);
  });
});

describe('copy and prices come from the live values', () => {
  test('Group plan price follows the seat formula, never the retired $4.99', () => {
    const { container } = renderHome();
    const expected = `$${(seatPriceCents(1) / 100).toFixed(2)}`;
    expect(expected).toBe('$5.00');
    expect(screen.getByText(expected)).toBeTruthy();
    expect(screen.getByText('From')).toBeTruthy();
    expect(container.textContent).not.toContain('4.99');
  });
  test('plan perks and stat sources are the live ones', () => {
    renderHome();
    ['Beautiful Bible reader', '5 notes per week', 'Unlimited scheduled devotions', 'Priority support', 'Most popular'].forEach((t) => expect(screen.getByText(t)).toBeTruthy());
    expect(screen.getByText('56% of U.S. Christians say their spiritual life is entirely private.')).toBeTruthy();
    const src = screen.getByRole('link', { name: 'Hartford Institute, Faith Communities Today, 2020' });
    expect(src.getAttribute('href')).toMatch(/^https:\/\/goodfaithmedia\.org\//);
  });
  test('h1 is the headline art with its alt text; sections are in reading order', () => {
    const { container } = renderHome();
    expect(container.querySelector('h1 img').getAttribute('alt')).toBe('Lead with confidence, gather in power.');
    const ids = Array.from(container.querySelectorAll('section[id], #foot')).map((e) => e.id);
    expect(ids).toEqual(['fam', 'prob', 'comm', 'price', 'close', 'foot']);
  });
  test('three stat columns are keyboard focusable', () => {
    const { container } = renderHome();
    const cols = container.querySelectorAll('.col');
    expect(cols).toHaveLength(3);
    cols.forEach((c) => expect(c.getAttribute('tabindex')).toBe('0'));
  });
  test('decorative art is hidden from assistive tech, meaningful art keeps alt', () => {
    const { container } = renderHome();
    expect(container.querySelector('#grid').getAttribute('aria-hidden')).toBe('true');
    expect(container.querySelector('#hands').getAttribute('aria-hidden')).toBe('true');
    expect(container.querySelector('.chat img').getAttribute('alt')).toMatch(/Illustrative group chat/);
  });
  test('phone bracket frames are CSS corner elements, not stretched SVG', () => {
    const { container } = renderHome();
    const plans = container.querySelectorAll('.plan');
    expect(plans).toHaveLength(2);
    plans.forEach((p) => {
      expect(p.querySelectorAll('.brk i')).toHaveLength(4);
      expect(p.querySelector('svg')).toBeNull();
    });
  });
});

describe('closing call to action', () => {
  test('quote, citation and live links; signed out joins via /signin, Read goes to /download', () => {
    const { container } = renderHome();
    const close = container.querySelector('#close');
    expect(close.textContent).toContain('As iron sharpens iron,');
    expect(close.textContent).toContain('so one person sharpens another.');
    expect(close.textContent).toContain('Proverbs 27:17');
    const links = Array.from(close.querySelectorAll('a'));
    expect(links.map((a) => [a.textContent.replace(/\s+/g, ' ').trim(), a.getAttribute('href')])).toEqual([
      ['Join free \u2192', '/signin'],
      ['Read the Bible', '/download'],
    ]);
  });
  test('sits between 04 Pricing and the footer, with no rail or dock entry and no group size', () => {
    const { container } = renderHome();
    const order = Array.from(container.querySelectorAll('#stage > section, #stage > footer')).map((e) => e.id);
    expect(order.slice(-3)).toEqual(['price', 'close', 'foot']);
    expect(container.querySelectorAll('#rail li')).toHaveLength(4);
    expect(container.querySelectorAll('#dock a')).toHaveLength(4);
    expect(container.querySelector('#close').innerHTML).not.toMatch(GROUP_SIZE);
  });
  test('the quote uses the gold-edge reveal hooks so it stays readable without script', () => {
    const { container } = renderHome();
    const q = container.querySelector('#close blockquote');
    expect(q.classList.contains('rv')).toBe(true);
    expect(q.querySelector('.rvi')).toBeTruthy();
  });
});
