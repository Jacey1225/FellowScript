// Touch, mouse and reduced-motion branching of the interaction hooks, driven
// through matchMedia and real DOM events under jsdom.
import React from 'react';
import { describe, test, expect, vi, afterEach, beforeEach } from 'vitest';
import { render, cleanup, act, fireEvent } from '@testing-library/react';
import { MemoryRouter } from 'react-router-dom';
import Home from '../Home.jsx';
import { QUERIES } from './lib/motionPrefs.js';
import { STAGE_H } from './lib/layout.js';

vi.mock('../../context/AuthContext.jsx', () => ({ useAuth: () => ({ user: null }) }));

const realMatchMedia = window.matchMedia;
let frames;
function setMedia(on) {
  window.matchMedia = (q) => ({
    matches: !!on[q], media: q, addEventListener() {}, removeEventListener() {}, addListener() {}, removeListener() {},
  });
}
async function mount() {
  const utils = render(<MemoryRouter initialEntries={['/']}><Home /></MemoryRouter>);
  await act(async () => { await new Promise((r) => setTimeout(r, 30)); });
  return utils;
}
beforeEach(() => {
  frames = [];
  vi.stubGlobal('requestAnimationFrame', (cb) => setTimeout(() => cb(performance.now()), 0));
  vi.stubGlobal('cancelAnimationFrame', (id) => clearTimeout(id));
  window.scrollTo = vi.fn();
});
afterEach(() => { cleanup(); window.matchMedia = realMatchMedia; vi.unstubAllGlobals(); });

describe('reduced motion', () => {
  test('root gets .rm, hands rest slightly closed, axis fully drawn, no riding dot, headings never hidden', async () => {
    setMedia({ [QUERIES.reduced]: true, [QUERIES.fine]: true });
    const { container } = await mount();
    const root = container.querySelector('.ladder');
    expect(root.classList.contains('rm')).toBe(true);
    expect(root.classList.contains('rvjs')).toBe(false);
    expect(container.querySelector('#fillrect').getAttribute('height')).toBe(String(STAGE_H));
    expect(container.querySelector('#axis-dot').style.opacity).toBe('0');
    expect(container.querySelector('#hl-l').style.transform).toBe('translateX(4.8999999999999995px)'.replace('4.8999999999999995', String(14 * 0.35)));
    expect(container.querySelector('#hl-r').style.transform).toBe(`translateX(${-14 * 0.35}px)`);
    expect(container.querySelector('#gutter .gfill').style.height).toBe('100%');
  });
  test('light down the ladder only blinks the axis: no scroll, no pulse', async () => {
    vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout'] });
    setMedia({ [QUERIES.reduced]: true });
    const { container } = render(<MemoryRouter><Home /></MemoryRouter>);
    fireEvent.click(container.querySelector('.starbtn'));
    const lit = container.querySelector('#axis-lit');
    expect(lit.getAttribute('stroke-width')).toBe('3');
    expect(container.querySelector('#pulse').getAttribute('opacity')).toBe('0');
    expect(window.scrollTo).not.toHaveBeenCalled();
    vi.advanceTimersByTime(400);
    expect(lit.getAttribute('stroke-width')).toBe('1');
    vi.useRealTimers();
  });
  test('be still still works with no scheduling difference (same final state)', async () => {
    vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout'] });
    setMedia({ [QUERIES.reduced]: true, [QUERIES.fine]: true });
    const { container } = render(<MemoryRouter><Home /></MemoryRouter>);
    const verse = container.querySelector('#verse');
    fireEvent.pointerEnter(verse, { pointerType: 'mouse', clientX: 5, clientY: 5 });
    vi.advanceTimersByTime(1200);
    expect(verse.classList.contains('still')).toBe(true);
    vi.useRealTimers();
  });
});

describe('mouse (fine pointer, desktop)', () => {
  test('hovering or focusing a stat column lights it and dims the rest; leaving clears', async () => {
    setMedia({ [QUERIES.fine]: true });
    const { container } = await mount();
    const cols = container.querySelectorAll('.col');
    const box = container.querySelector('.cols');
    fireEvent.pointerEnter(cols[1]);
    expect(cols[1].classList.contains('on')).toBe(true);
    expect(box.classList.contains('has-on')).toBe(true);
    fireEvent.pointerLeave(box);
    expect(box.classList.contains('has-on')).toBe(false);
    act(() => cols[2].focus());
    expect(cols[2].classList.contains('on')).toBe(true);
    act(() => cols[2].blur());
    expect(cols[2].classList.contains('on')).toBe(false);
  });
  test('be still: 1.2 s rest warms, a move resets', async () => {
    vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout'] });
    setMedia({ [QUERIES.fine]: true });
    const { container } = render(<MemoryRouter><Home /></MemoryRouter>);
    const verse = container.querySelector('#verse');
    fireEvent.pointerEnter(verse, { pointerType: 'mouse', clientX: 0, clientY: 0 });
    vi.advanceTimersByTime(1000);
    fireEvent.pointerMove(verse, { pointerType: 'mouse', clientX: 40, clientY: 0 });
    vi.advanceTimersByTime(1000);
    expect(verse.classList.contains('still')).toBe(false);
    vi.advanceTimersByTime(300);
    expect(verse.classList.contains('still')).toBe(true);
    fireEvent.pointerLeave(verse, { pointerType: 'mouse' });
    expect(verse.classList.contains('still')).toBe(false);
    vi.useRealTimers();
  });
});

describe('touch', () => {
  test('hover does not light stat columns; a tap pins one; be still needs a 1 s hold', async () => {
    vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout'] });
    setMedia({});
    const { container } = render(<MemoryRouter><Home /></MemoryRouter>);
    const cols = container.querySelectorAll('.col');
    fireEvent.pointerEnter(cols[0]);
    expect(cols[0].classList.contains('on')).toBe(false);
    fireEvent.click(cols[0]);
    expect(cols[0].classList.contains('on')).toBe(true);
    fireEvent.click(cols[0]);
    expect(cols[0].classList.contains('on')).toBe(false);

    const verse = container.querySelector('#verse');
    fireEvent.pointerEnter(verse, { pointerType: 'touch' });
    vi.advanceTimersByTime(2000);
    expect(verse.classList.contains('still')).toBe(false);
    fireEvent.pointerDown(verse, { pointerType: 'touch' });
    vi.advanceTimersByTime(1000);
    expect(verse.classList.contains('still')).toBe(true);
    fireEvent.pointerDown(document.body, { pointerType: 'touch' });
    expect(verse.classList.contains('still')).toBe(false);
    vi.useRealTimers();
  });
});

describe('phone', () => {
  test('swiping the columns lights the matching card and dot', async () => {
    setMedia({ [QUERIES.mobile]: true });
    const { container } = await mount();
    const box = container.querySelector('.cols');
    Object.defineProperty(box, 'scrollWidth', { value: 900, configurable: true });
    Object.defineProperty(box, 'clientWidth', { value: 300, configurable: true });
    box.scrollLeft = 600;
    fireEvent.scroll(box);
    await act(async () => { await new Promise((r) => setTimeout(r, 30)); });
    expect(container.querySelectorAll('.col')[2].classList.contains('on')).toBe(true);
    expect(container.querySelectorAll('.cdots i')[2].classList.contains('on')).toBe(true);
    expect(container.querySelector('#hl-l').style.transform).toMatch(/^translateX\(/);
  });
});

describe('section links', () => {
  test('a rail link scrolls in page and never changes the (hash router) URL', async () => {
    setMedia({ [QUERIES.reduced]: true });
    const { container } = await mount();
    const before = window.location.hash;
    fireEvent.click(container.querySelector('#rail a[href="#comm"]'));
    expect(window.scrollTo).toHaveBeenCalledWith(expect.objectContaining({ behavior: 'instant' }));
    expect(window.location.hash).toBe(before);
  });
  test('modified clicks are left to the browser', async () => {
    setMedia({});
    const { container } = await mount();
    fireEvent.click(container.querySelector('#rail a[href="#comm"]'), { metaKey: true });
    expect(window.scrollTo).not.toHaveBeenCalled();
  });
});

describe('progressive enhancement', () => {
  test('without CSS.registerProperty headings stay plain (no rvjs)', async () => {
    setMedia({});
    window.IntersectionObserver = class { observe() {} unobserve() {} disconnect() {} };
    const { container } = await mount();
    expect(container.querySelector('.ladder').classList.contains('rvjs')).toBe(false);
    delete window.IntersectionObserver;
  });
  test('with every feature present rvjs is added, and removed on unmount', async () => {
    setMedia({});
    window.IntersectionObserver = class { observe() {} unobserve() {} disconnect() {} };
    const css = window.CSS || {};
    const saved = { s: css.supports, r: css.registerProperty };
    window.CSS = { ...css, supports: () => true, registerProperty: () => {} };
    const { container, unmount } = await mount();
    const root = container.querySelector('.ladder');
    expect(root.classList.contains('rvjs')).toBe(true);
    unmount();
    expect(root.classList.contains('rvjs')).toBe(false);
    window.CSS = css; css.supports = saved.s; css.registerProperty = saved.r;
    delete window.IntersectionObserver;
  });
});
