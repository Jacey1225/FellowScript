// Link targets the live home page had, re-created against the Ladder markup
// (supersedes Home.read-nav.test.jsx): Read -> /download for every device,
// CTAs gated on sign-in, Explore/Account only when allowed.
import React from 'react';
import { describe, test, expect, vi, afterEach, beforeEach } from 'vitest';
import { render, screen, cleanup } from '@testing-library/react';
import { MemoryRouter } from 'react-router-dom';
import Home from '../Home.jsx';

const mockUseAuth = vi.fn(() => ({ user: null }));
vi.mock('../../context/AuthContext.jsx', () => ({ useAuth: () => mockUseAuth() }));
const mockExplore = vi.fn(() => false);
vi.mock('../../hooks/useExploreEnabled.js', () => ({ useExploreEnabled: () => mockExplore() }));

const IPHONE = 'Mozilla/5.0 (iPhone; CPU iPhone OS 17_5 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.5 Mobile/15E148 Safari/604.1';
const DESKTOP = 'Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/125.0.0.0 Safari/537.36';
let originalUA;
beforeEach(() => { originalUA = window.navigator.userAgent; mockUseAuth.mockReturnValue({ user: null }); mockExplore.mockReturnValue(false); });
afterEach(() => { cleanup(); Object.defineProperty(window.navigator, 'userAgent', { value: originalUA, configurable: true }); });

const setUA = (ua) => Object.defineProperty(window.navigator, 'userAgent', { value: ua, configurable: true });
const renderHome = () => render(<MemoryRouter initialEntries={['/']}><Home /></MemoryRouter>);

describe('Read links route to /download regardless of device', () => {
  test.each([['mobile', IPHONE], ['desktop', DESKTOP]])('%s UA: top bar and footer Read are plain internal links', (_n, ua) => {
    setUA(ua);
    renderHome();
    const links = screen.getAllByRole('link', { name: 'Read' });
    expect(links).toHaveLength(2);
    links.forEach((l) => { expect(l.getAttribute('href')).toBe('/download'); expect(l.hasAttribute('target')).toBe(false); });
  });
  test('"Read scripture" goes to /download, footer Download is the crawlable /download/ URL', () => {
    renderHome();
    expect(screen.getByRole('link', { name: /Read scripture/i }).getAttribute('href')).toBe('/download');
    expect(screen.getByRole('link', { name: 'Download' }).getAttribute('href')).toBe('/download/');
  });
});

describe('auth-gated CTAs', () => {
  test('signed out: Begin your journey and Start a group go to /signin', () => {
    renderHome();
    const begin = screen.getAllByRole('link', { name: /Begin your journey/i });
    expect(begin.length).toBeGreaterThanOrEqual(2);
    begin.forEach((l) => expect(l.getAttribute('href')).toBe('/signin'));
    expect(screen.getByRole('link', { name: /Start a group/i }).getAttribute('href')).toBe('/signin');
  });
  test('signed in: CTAs go to /reader and plan buttons to /account', () => {
    mockUseAuth.mockReturnValue({ user: { user_id: 'u1' } });
    renderHome();
    screen.getAllByRole('link', { name: /Begin your journey/i }).forEach((l) => expect(l.getAttribute('href')).toBe('/reader'));
    expect(screen.getByRole('link', { name: 'Start reading' }).getAttribute('href')).toBe('/account');
    expect(screen.getByRole('link', { name: 'Subscribe' }).getAttribute('href')).toBe('/account');
  });
  test('signed out plan buttons go to /signin', () => {
    renderHome();
    expect(screen.getByRole('link', { name: 'Start reading' }).getAttribute('href')).toBe('/signin');
    expect(screen.getByRole('link', { name: 'Subscribe' }).getAttribute('href')).toBe('/signin');
  });
  test('no Open app / Get started link', () => {
    renderHome();
    expect(screen.queryByRole('link', { name: /Open app|Get started/i })).toBeNull();
  });
});

describe('Account and Explore links appear only when allowed', () => {
  test('signed out and explore off: neither', () => {
    renderHome();
    expect(screen.queryByRole('link', { name: 'Account' })).toBeNull();
    expect(screen.queryByRole('link', { name: 'Explore' })).toBeNull();
    expect(screen.queryByRole('link', { name: /Browse groups/i })).toBeNull();
  });
  test('signed in: Account in top bar and footer', () => {
    mockUseAuth.mockReturnValue({ user: { user_id: 'u1' } });
    renderHome();
    expect(screen.getAllByRole('link', { name: 'Account' })).toHaveLength(2);
  });
  test('explore on: Explore in top bar and footer, plus Browse groups to /explore', () => {
    mockExplore.mockReturnValue(true);
    renderHome();
    expect(screen.getAllByRole('link', { name: 'Explore' })).toHaveLength(2);
    expect(screen.getByRole('link', { name: /Browse groups/i }).getAttribute('href')).toBe('/explore');
  });
});

describe('section navigation', () => {
  test('rail and dock are labelled navs with a link per section', () => {
    renderHome();
    const rail = screen.getByRole('navigation', { name: 'Page sections' });
    const dock = screen.getByRole('navigation', { name: 'Sections' });
    expect(rail.querySelectorAll('a')).toHaveLength(4);
    expect(dock.querySelectorAll('a')).toHaveLength(4);
    expect(rail.querySelector('a').getAttribute('href')).toBe('#fam');
  });
});
