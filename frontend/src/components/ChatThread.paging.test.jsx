// Task 20261001-chat-pagination step 8: ChatThread paging UI (scroll anchoring
// by message id, 'New messages' pill, retry, aria-live, reduced motion).
import React from 'react';
import { describe, test, expect, vi, beforeEach, afterEach } from 'vitest';
import { render, screen, fireEvent, cleanup } from '@testing-library/react';
import ChatThread from './ChatThread.jsx';

const CONTACT = { id: 'c1', name: 'Ada', type: 'friend' };
const USER = { user_id: 'u1', username: 'me' };
const msg = (id, extra = {}) => ({ id, key: id, text: `text-${id}`, mine: false, sender: 'ada', timestamp: '2026-10-01T10:00:00Z', ...extra });
const PAGED = { paged: true, hasMore: true, loading: false, error: false, loadedCount: 0, loadedTick: 0 };

let tops; // id -> top px (relative to the page)
let scrollIntoView;
let reduced;

beforeEach(() => {
  tops = {};
  reduced = false;
  scrollIntoView = vi.fn();
  Element.prototype.scrollIntoView = scrollIntoView;
  // jsdom reports 0x0 geometry, which the short-content auto-fill reads as
  // "too short to scroll". Default every element to scrollable so only the
  // scroll gesture under test triggers requests (geometry() overrides it).
  vi.spyOn(Element.prototype, 'scrollHeight', 'get').mockReturnValue(2000);
  vi.spyOn(Element.prototype, 'clientHeight', 'get').mockReturnValue(500);
  window.matchMedia = vi.fn(() => ({ get matches() { return reduced; }, addEventListener() {}, removeEventListener() {}, addListener() {}, removeListener() {} }));
  vi.spyOn(Element.prototype, 'getBoundingClientRect').mockImplementation(function () {
    const id = this.getAttribute && this.getAttribute('data-msg-id');
    const top = id ? (tops[id] ?? 0) : 0;
    return { top, bottom: top + 40, left: 0, right: 100, width: 100, height: 40, x: 0, y: top };
  });
});
afterEach(() => { cleanup(); vi.restoreAllMocks(); });

function element(props) {
  return (
    <ChatThread
      contact={CONTACT} messages={[]} groupMembers={[]} user={USER}
      onBack={vi.fn()} onSend={vi.fn()} sessions={[]} activeSessionId={null} talkingUserId={null}
      onJoinSession={vi.fn()} onLeaveSession={vi.fn()} onOpenSessionCreator={vi.fn()}
      onEditSession={vi.fn()} onDeleteSession={vi.fn()} onNavigateVerse={vi.fn()}
      videoEnabled={false} videoTiles={{}} onToggleVideo={vi.fn()} bindVideoTile={vi.fn()}
      {...props}
    />
  );
}
// Mirrors openChat: the thread mounts empty, then the first page lands.
function openLoaded(messages, props = {}) {
  const utils = render(element({ messages: [], ...props }));
  utils.rerender(element({ messages, ...props }));
  return utils;
}
const scrollerOf = (container) => container.querySelector('[data-msg-id]').parentElement;
function geometry(sc, { scrollTop = 0, scrollHeight = 2000, clientHeight = 500 } = {}) {
  let st = scrollTop;
  Object.defineProperty(sc, 'scrollTop', { configurable: true, get: () => st, set: (v) => { st = v; } });
  Object.defineProperty(sc, 'scrollHeight', { configurable: true, get: () => scrollHeight });
  Object.defineProperty(sc, 'clientHeight', { configurable: true, get: () => clientHeight });
  return () => st;
}

describe('scroll anchoring by id', () => {
  test('prepending an older page keeps the first visible message at the same offset', () => {
    const onLoadOlder = vi.fn();
    tops = { m3: 10, m4: 60 };
    const { container, rerender } = openLoaded([msg('m3'), msg('m4')], { olderPage: PAGED, onLoadOlder });
    const sc = scrollerOf(container);
    const getTop = geometry(sc, { scrollTop: 50 });
    onLoadOlder.mockClear();
    fireEvent.scroll(sc);
    expect(onLoadOlder).toHaveBeenCalledTimes(1);
    // older page lands: m3 is pushed down by 300px
    tops = { m1: 10, m2: 160, m3: 310, m4: 360 };
    rerender(element({ messages: [msg('m1'), msg('m2'), msg('m3'), msg('m4')], olderPage: { ...PAGED, loading: false, loadedCount: 2, loadedTick: 1 }, onLoadOlder }));
    expect(getTop()).toBe(50 + 300);
  });

  test('no scroll-to-bottom when older messages are prepended', () => {
    const onLoadOlder = vi.fn();
    tops = { m3: 10 };
    const { container, rerender } = openLoaded([msg('m3')], { olderPage: PAGED, onLoadOlder });
    const sc = scrollerOf(container);
    geometry(sc, { scrollTop: 50 });
    scrollIntoView.mockClear();
    fireEvent.scroll(sc);
    tops = { m2: 10, m3: 110 };
    rerender(element({ messages: [msg('m2'), msg('m3')], olderPage: { ...PAGED, loadedTick: 1, loadedCount: 1 }, onLoadOlder }));
    expect(scrollIntoView).not.toHaveBeenCalled();
  });

  test('scrolling away from the top does not request older', () => {
    const onLoadOlder = vi.fn();
    const { container } = openLoaded([msg('m3')], { olderPage: PAGED, onLoadOlder });
    const sc = scrollerOf(container);
    geometry(sc, { scrollTop: 600 });
    onLoadOlder.mockClear();
    fireEvent.scroll(sc);
    expect(onLoadOlder).not.toHaveBeenCalled();
  });

  test('not requested while loading, at the start, or when not paged', () => {
    for (const op of [{ ...PAGED, loading: true }, { ...PAGED, hasMore: false }, undefined]) {
      const onLoadOlder = vi.fn();
      const { container, unmount } = render(element({ messages: [msg('m3')], olderPage: op, onLoadOlder }));
      const sc = scrollerOf(container);
      geometry(sc, { scrollTop: 0 });
      fireEvent.scroll(sc);
      expect(onLoadOlder).not.toHaveBeenCalled();
      unmount();
    }
  });

  test('messages render with data-msg-id from their stable key', () => {
    const { container } = render(element({ messages: [msg('m3'), msg('m4')], olderPage: PAGED }));
    expect(Array.from(container.querySelectorAll('[data-msg-id]')).map(e => e.getAttribute('data-msg-id'))).toEqual(['m3', 'm4']);
  });
});

describe('auto-scroll and New messages pill', () => {
  test('first load scrolls to the newest message instantly', () => {
    render(element({ messages: [msg('a'), msg('b')], olderPage: PAGED }));
    expect(scrollIntoView).toHaveBeenCalledWith({ behavior: 'auto' });
  });

  test('live message while scrolled up shows the pill instead of scrolling; click jumps and hides', () => {
    const { container, rerender } = openLoaded([msg('a'), msg('b')], { olderPage: PAGED });
    const sc = scrollerOf(container);
    geometry(sc, { scrollTop: 300, scrollHeight: 2000, clientHeight: 500 });
    fireEvent.scroll(sc); // far from bottom; scrollTop 300 >= 120 so no older request
    scrollIntoView.mockClear();
    rerender(element({ messages: [msg('a'), msg('b'), msg('c')], olderPage: PAGED }));
    expect(scrollIntoView).not.toHaveBeenCalled();
    const pill = screen.getByText('New messages');
    fireEvent.click(pill);
    expect(scrollIntoView).toHaveBeenCalledTimes(1);
    expect(screen.queryByText('New messages')).toBeNull();
  });

  test('live message while near the bottom auto-scrolls, no pill', () => {
    const { container, rerender } = openLoaded([msg('a')], { olderPage: PAGED });
    const sc = scrollerOf(container);
    geometry(sc, { scrollTop: 1450, scrollHeight: 2000, clientHeight: 500 });
    fireEvent.scroll(sc);
    scrollIntoView.mockClear();
    rerender(element({ messages: [msg('a'), msg('b')], olderPage: PAGED }));
    expect(scrollIntoView).toHaveBeenCalled();
    expect(screen.queryByText('New messages')).toBeNull();
  });

  test('own send scrolls even when scrolled up', () => {
    const { container, rerender } = openLoaded([msg('a')], { olderPage: PAGED });
    const sc = scrollerOf(container);
    geometry(sc, { scrollTop: 300 });
    fireEvent.scroll(sc);
    scrollIntoView.mockClear();
    rerender(element({ messages: [msg('a'), { key: 'c:r', clientRef: 'r', pending: true, text: 'mine', mine: true, timestamp: '2026-10-01T10:00:05Z' }], olderPage: PAGED }));
    expect(scrollIntoView).toHaveBeenCalled();
    expect(screen.queryByText('New messages')).toBeNull();
  });

  test('reduced motion: jump uses auto, otherwise smooth', () => {
    const run = () => {
      const { container, rerender, unmount } = openLoaded([msg('a'), msg('b')], { olderPage: PAGED });
      const sc = scrollerOf(container);
      geometry(sc, { scrollTop: 300 });
      fireEvent.scroll(sc);
      rerender(element({ messages: [msg('a'), msg('b'), msg('c')], olderPage: PAGED }));
      scrollIntoView.mockClear();
      fireEvent.click(screen.getByText('New messages'));
      const arg = scrollIntoView.mock.calls[0][0];
      unmount();
      return arg;
    };
    reduced = true;
    expect(run()).toEqual({ behavior: 'auto' });
    reduced = false;
    expect(run()).toEqual({ behavior: 'smooth' });
  });
});

describe('indicators, retry and announcements', () => {
  test('loading spinner shown while loading', () => {
    render(element({ messages: [msg('a')], olderPage: { ...PAGED, loading: true } }));
    expect(screen.getByLabelText('Loading earlier messages')).toBeTruthy();
  });

  test('error shows a Retry that calls the loader', () => {
    const onLoadOlder = vi.fn();
    const { container } = render(element({ messages: [msg('a')], olderPage: { ...PAGED, error: true }, onLoadOlder }));
    const btn = screen.getByText(/Couldn't load earlier messages/);
    // the auto "short content" effect must not fire while in the error state
    expect(onLoadOlder).not.toHaveBeenCalled();
    fireEvent.click(btn);
    expect(onLoadOlder).toHaveBeenCalledTimes(1);
    expect(container).toBeTruthy();
  });

  test('start-of-conversation marker only when paged and no more', () => {
    const { unmount } = render(element({ messages: [msg('a')], olderPage: { ...PAGED, hasMore: false } }));
    expect(screen.getByText('Start of conversation')).toBeTruthy();
    unmount();
    render(element({ messages: [msg('a')], olderPage: { ...PAGED, hasMore: true } }));
    expect(screen.queryByText('Start of conversation')).toBeNull();
  });

  test('legacy thread (no olderPage): no marker, spinner, pill or aria-live text', () => {
    render(element({ messages: [msg('a')] }));
    expect(screen.queryByText('Start of conversation')).toBeNull();
    expect(screen.queryByLabelText('Loading earlier messages')).toBeNull();
    expect(screen.getByRole('status').textContent).toBe('');
  });

  test('aria-live polite region announces loaded earlier messages with plural handling', () => {
    const { rerender } = render(element({ messages: [msg('a')], olderPage: PAGED }));
    const region = screen.getByRole('status');
    expect(region.getAttribute('aria-live')).toBe('polite');
    expect(region.textContent).toBe('');
    rerender(element({ messages: [msg('z'), msg('a')], olderPage: { ...PAGED, loadedCount: 1, loadedTick: 1 } }));
    expect(region.textContent).toBe('1 earlier message loaded');
    rerender(element({ messages: [msg('y'), msg('z'), msg('a')], olderPage: { ...PAGED, loadedCount: 30, loadedTick: 2 } }));
    expect(region.textContent).toBe('30 earlier messages loaded');
  });
});

// Task 20261207-chat-pagination-cascade: one scroll to the top = one older
// page; the trigger re-arms only after the reader leaves the top zone, and the
// message the reader is looking at keeps its place after the merge.
describe('one request per scroll-to-top', () => {
  const LOADING = { ...PAGED, loading: true };
  const landed = (tick, count) => ({ ...PAGED, loadedTick: tick, loadedCount: count });

  test('scroll events still inside the top zone after the merge never fire a second request', () => {
    const onLoadOlder = vi.fn();
    tops = { m3: 10, m4: 60 };
    const { container, rerender } = openLoaded([msg('m3'), msg('m4')], { olderPage: PAGED, onLoadOlder });
    const sc = scrollerOf(container);
    const getTop = geometry(sc, { scrollTop: 0 });
    fireEvent.scroll(sc);
    fireEvent.scroll(sc); // momentum: more events before the loading render
    expect(onLoadOlder).toHaveBeenCalledTimes(1);
    rerender(element({ messages: [msg('m3'), msg('m4')], olderPage: LOADING, onLoadOlder }));
    fireEvent.scroll(sc);
    // a short older page lands (50px), so the restored offset is still < 120
    tops = { m2: 10, m3: 60, m4: 110 };
    rerender(element({ messages: [msg('m2'), msg('m3'), msg('m4')], olderPage: landed(1, 1), onLoadOlder }));
    expect(getTop()).toBe(50);
    fireEvent.scroll(sc);
    fireEvent.scroll(sc);
    expect(onLoadOlder).toHaveBeenCalledTimes(1);
  });

  test('the trigger re-arms once the reader leaves the top zone and returns', () => {
    const onLoadOlder = vi.fn();
    tops = { m3: 10 };
    const { container, rerender } = openLoaded([msg('m3')], { olderPage: PAGED, onLoadOlder });
    const sc = scrollerOf(container);
    const setTop = (v) => { sc.scrollTop = v; fireEvent.scroll(sc); };
    geometry(sc, { scrollTop: 0 });
    setTop(40);
    expect(onLoadOlder).toHaveBeenCalledTimes(1);
    tops = { m2: 10, m3: 2010 };
    rerender(element({ messages: [msg('m2'), msg('m3')], olderPage: landed(1, 30), onLoadOlder }));
    setTop(1500); // reading down the new page: leaves the zone
    expect(onLoadOlder).toHaveBeenCalledTimes(1);
    setTop(30);   // back at the top: exactly one more
    setTop(10);
    expect(onLoadOlder).toHaveBeenCalledTimes(2);
  });

  test('an unrelated message update while loading does not consume the anchor', () => {
    const onLoadOlder = vi.fn();
    tops = { m3: 10, m4: 60 };
    const { container, rerender } = openLoaded([msg('m3'), msg('m4')], { olderPage: PAGED, onLoadOlder });
    const sc = scrollerOf(container);
    const getTop = geometry(sc, { scrollTop: 50 });
    fireEvent.scroll(sc);
    rerender(element({ messages: [msg('m3'), msg('m4')], olderPage: LOADING, onLoadOlder }));
    // a reaction lands on a loaded message while the page is in flight
    rerender(element({ messages: [msg('m3'), msg('m4', { reactions: [{ emoji: 'x', count: 1 }] })], olderPage: LOADING, onLoadOlder }));
    expect(getTop()).toBe(50);
    tops = { m1: 10, m2: 160, m3: 310, m4: 360 };
    rerender(element({ messages: [msg('m1'), msg('m2'), msg('m3'), msg('m4', { reactions: [{ emoji: 'x', count: 1 }] })], olderPage: landed(1, 2), onLoadOlder }));
    expect(getTop()).toBe(50 + 300);
  });

  test('a reader who keeps scrolling while the page loads keeps their latest position (no snap-back)', () => {
    const onLoadOlder = vi.fn();
    tops = { m3: -30, m4: 20 };
    const { container, rerender } = openLoaded([msg('m3'), msg('m4')], { olderPage: PAGED, onLoadOlder });
    const sc = scrollerOf(container);
    const getTop = geometry(sc, { scrollTop: 100 });
    fireEvent.scroll(sc); // request captured with m3 at -30
    rerender(element({ messages: [msg('m3'), msg('m4')], olderPage: LOADING, onLoadOlder }));
    tops = { m3: 40, m4: 90 }; // momentum carries them to the very top
    sc.scrollTop = 0;
    fireEvent.scroll(sc);
    tops = { m1: 40, m2: 190, m3: 340, m4: 390 };
    rerender(element({ messages: [msg('m1'), msg('m2'), msg('m3'), msg('m4')], olderPage: landed(1, 2), onLoadOlder }));
    // m3 stays at 40px from the top: scroll moves by exactly the 300px added
    expect(getTop()).toBe(300);
    expect(onLoadOlder).toHaveBeenCalledTimes(1);
  });

  test('short thread auto-fills, then stops once it can scroll (no cascade from the top)', () => {
    const onLoadOlder = vi.fn();
    let short = true;
    vi.spyOn(Element.prototype, 'scrollHeight', 'get').mockImplementation(() => (short ? 300 : 900));
    tops = { m3: 10 };
    const { container, rerender } = render(element({ messages: [msg('m3')], olderPage: PAGED, onLoadOlder }));
    expect(onLoadOlder).toHaveBeenCalledTimes(1); // auto-fill
    const sc = scrollerOf(container);
    rerender(element({ messages: [msg('m3')], olderPage: LOADING, onLoadOlder }));
    short = false;
    tops = { m2: 10, m3: 70 };
    rerender(element({ messages: [msg('m2'), msg('m3')], olderPage: landed(1, 1), onLoadOlder }));
    Object.defineProperty(sc, 'scrollTop', { configurable: true, get: () => 60, set: () => {} });
    fireEvent.scroll(sc);
    fireEvent.scroll(sc);
    expect(onLoadOlder).toHaveBeenCalledTimes(1);
  });

  test('Retry after a failed page always sends one request, keeping the loaded messages', () => {
    const onLoadOlder = vi.fn();
    tops = { m3: 10 };
    const { container, rerender } = openLoaded([msg('m3')], { olderPage: PAGED, onLoadOlder });
    const sc = scrollerOf(container);
    geometry(sc, { scrollTop: 0 });
    fireEvent.scroll(sc);
    rerender(element({ messages: [msg('m3')], olderPage: LOADING, onLoadOlder }));
    rerender(element({ messages: [msg('m3')], olderPage: { ...PAGED, error: true }, onLoadOlder }));
    expect(container.querySelector('[data-msg-id="m3"]')).toBeTruthy();
    fireEvent.scroll(sc); // still disarmed: scroll alone does not retry in a loop
    expect(onLoadOlder).toHaveBeenCalledTimes(1);
    fireEvent.click(screen.getByText(/Couldn't load earlier messages/));
    expect(onLoadOlder).toHaveBeenCalledTimes(2);
  });
});
