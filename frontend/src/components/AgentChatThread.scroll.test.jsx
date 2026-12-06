// Task 20261206-chat-scrollback-jumps: AgentChatThread must not yank the view
// to the bottom while the user is reading older messages.
import React from 'react';
import { describe, test, expect, vi, beforeEach, afterEach } from 'vitest';
import { render, fireEvent, cleanup } from '@testing-library/react';
import AgentChatThread from './AgentChatThread.jsx';

const AGENT = { id: 'a1', name: 'Guide' };
const USER = { user_id: 'u1' };
const m = (n, extra = {}) => ({ text: `t${n}`, mine: false, timestamp: `2026-10-01T10:0${n}:00Z`, sender: 'Agent', ...extra });

let scrollIntoView;
beforeEach(() => {
  scrollIntoView = vi.fn();
  Element.prototype.scrollIntoView = scrollIntoView;
  window.matchMedia = vi.fn(() => ({ matches: false, addEventListener() {}, removeEventListener() {}, addListener() {}, removeListener() {} }));
});
afterEach(() => cleanup());

function el(messages, props = {}) {
  return <AgentChatThread agent={AGENT} messages={messages} user={USER} onBack={vi.fn()} onSend={vi.fn()} agentThinking={false} {...props} />;
}
const scrollerOf = (container) => container.querySelector('[data-agent-scroller]');
function geometry(sc, { scrollTop, scrollHeight = 2000, clientHeight = 500 }) {
  let st = scrollTop;
  Object.defineProperty(sc, 'scrollTop', { configurable: true, get: () => st, set: (v) => { st = v; } });
  Object.defineProperty(sc, 'scrollHeight', { configurable: true, get: () => scrollHeight });
  Object.defineProperty(sc, 'clientHeight', { configurable: true, get: () => clientHeight });
}

describe('AgentChatThread auto-scroll', () => {
  test('opening a thread with history scrolls to the end', () => {
    const { rerender } = render(el([]));
    rerender(el([m(1), m(2)]));
    expect(scrollIntoView).toHaveBeenCalled();
  });

  test('a history refresh (new array, same content) while scrolled up does not move the view', () => {
    const msgs = [m(1), m(2), m(3)];
    const { container, rerender } = render(el([]));
    rerender(el(msgs));
    const sc = scrollerOf(container);
    geometry(sc, { scrollTop: 100 });
    fireEvent.scroll(sc);
    scrollIntoView.mockClear();
    rerender(el(msgs.map(x => ({ ...x }))));
    expect(scrollIntoView).not.toHaveBeenCalled();
  });

  test('an agent reply while scrolled up does not move the view', () => {
    const msgs = [m(1), m(2)];
    const { container, rerender } = render(el([]));
    rerender(el(msgs));
    const sc = scrollerOf(container);
    geometry(sc, { scrollTop: 100 });
    fireEvent.scroll(sc);
    scrollIntoView.mockClear();
    rerender(el([...msgs, m(3)]));
    expect(scrollIntoView).not.toHaveBeenCalled();
  });

  test('a reply while near the bottom follows it', () => {
    const msgs = [m(1), m(2)];
    const { container, rerender } = render(el([]));
    rerender(el(msgs));
    const sc = scrollerOf(container);
    geometry(sc, { scrollTop: 1480 });
    fireEvent.scroll(sc);
    scrollIntoView.mockClear();
    rerender(el([...msgs, m(3)]));
    expect(scrollIntoView).toHaveBeenCalled();
  });

  test("the user's own send scrolls to the end even from far up", () => {
    const msgs = [m(1), m(2)];
    const { container, rerender } = render(el([]));
    rerender(el(msgs));
    const sc = scrollerOf(container);
    geometry(sc, { scrollTop: 100 });
    fireEvent.scroll(sc);
    scrollIntoView.mockClear();
    rerender(el([...msgs, m(3, { mine: true })]));
    expect(scrollIntoView).toHaveBeenCalled();
  });

  test('switching to a different chat scrolls to the end', () => {
    const { container, rerender } = render(el([]));
    rerender(el([m(1), m(2)]));
    const sc = scrollerOf(container);
    geometry(sc, { scrollTop: 100 });
    fireEvent.scroll(sc);
    scrollIntoView.mockClear();
    rerender(el([m(5), m(6)]));
    expect(scrollIntoView).toHaveBeenCalled();
  });
});
