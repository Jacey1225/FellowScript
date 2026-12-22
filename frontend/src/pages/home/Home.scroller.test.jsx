// The built app scrolls #root, not window (global.css: html, body, #root are
// height:100% with overflow-x hidden). jsdom scrolls window by default, so
// these tests model #root as the scroll container and check every Home scroll
// feature follows it.
import React from 'react';
import { describe, test, expect, vi, afterEach, beforeEach } from 'vitest';
import { render, cleanup, act, fireEvent } from '@testing-library/react';
import { MemoryRouter } from 'react-router-dom';
import Home from '../Home.jsx';
import { QUERIES } from './lib/motionPrefs.js';

vi.mock('../../context/AuthContext.jsx', () => ({ useAuth: () => ({ user: null }) }));

const realMatchMedia = window.matchMedia;
let rootEl;
function setMedia(on) {
  window.matchMedia = (q) => ({
    matches: !!on[q], media: q, addEventListener() {}, removeEventListener() {}, addListener() {}, removeListener() {},
  });
}
function makeRoot() {
  const el = document.createElement('div');
  el.id = 'root';
  el.style.overflowY = 'auto';
  let top = 0;
  Object.defineProperty(el, 'scrollTop', { get: () => top, set: (v) => { top = v; }, configurable: true });
  Object.defineProperty(el, 'scrollHeight', { value: 4000, configurable: true });
  Object.defineProperty(el, 'clientHeight', { value: 1000, configurable: true });
  el.scrollTo = vi.fn(({ top: t }) => { top = t; });
  document.body.appendChild(el);
  return el;
}
async function mount() {
  const utils = render(<MemoryRouter><Home /></MemoryRouter>, { container: rootEl.appendChild(document.createElement('div')) });
  await act(async () => { await new Promise((r) => setTimeout(r, 30)); });
  return utils;
}
beforeEach(() => {
  rootEl = makeRoot();
  vi.stubGlobal('requestAnimationFrame', (cb) => setTimeout(() => cb(performance.now()), 0));
  vi.stubGlobal('cancelAnimationFrame', (id) => clearTimeout(id));
  window.scrollTo = vi.fn();
});
afterEach(() => { cleanup(); rootEl.remove(); window.matchMedia = realMatchMedia; vi.unstubAllGlobals(); });

describe('#root is the scroller', () => {
  test('rail links scroll #root, not window, and never change the hash', async () => {
    setMedia({ [QUERIES.fine]: true });
    const { container } = await mount();
    const link = container.querySelector('#rail a[href="#price"]');
    fireEvent.click(link);
    expect(rootEl.scrollTo).toHaveBeenCalledTimes(1);
    expect(rootEl.scrollTo.mock.calls[0][0].top).toBeGreaterThanOrEqual(0);
    expect(window.scrollTo).not.toHaveBeenCalled();
  });
  test('the axis progress follows #root scrolling with no pointer movement', async () => {
    setMedia({ [QUERIES.fine]: true });
    const { container } = await mount();
    const fill = container.querySelector('#gutter .gfill');
    const dock = container.querySelector('#dockfill');
    expect(fill.style.height).toBe('0%');
    rootEl.scrollTop = 1500; // 1500 / (4000 - 1000) = 50%
    await act(async () => {
      rootEl.dispatchEvent(new Event('scroll'));
      await new Promise((r) => setTimeout(r, 30));
    });
    expect(fill.style.height).toBe('50%');
    expect(dock.style.width).toBe('50%');
  });
  test('the star ride drives #root, can be cancelled by the wheel, and never touches window', async () => {
    setMedia({ [QUERIES.fine]: true });
    const { container } = await mount();
    fireEvent.click(container.querySelector('.starbtn'));
    await act(async () => { await new Promise((r) => setTimeout(r, 30)); });
    expect(rootEl.scrollTo).toHaveBeenCalled();
    expect(rootEl.scrollTo.mock.calls[0][0].behavior).toBe('instant');
    fireEvent.wheel(window);
    const n = rootEl.scrollTo.mock.calls.length;
    await act(async () => { await new Promise((r) => setTimeout(r, 60)); });
    expect(rootEl.scrollTo.mock.calls.length).toBe(n);
    expect(window.scrollTo).not.toHaveBeenCalled();
  });
});
