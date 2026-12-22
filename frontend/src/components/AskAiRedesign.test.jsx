// @vitest-environment jsdom
// Ask AI Ember redesign: marker pills, scripture block, verse chip, Sources slot.
import React from 'react';
import { describe, it, expect, vi, afterEach, beforeEach } from 'vitest';
import { render, screen, fireEvent, cleanup, within } from '@testing-library/react';
import AgentChatThread from './AgentChatThread.jsx';

const SOURCES = [
  { n: 1, title: 'What does "perfect" mean in James 1:4?', domain: 'biblestudytools.com', url: 'https://www.biblestudytools.com/x', tradition: 'protestant' },
  { n: 2, title: 'Catechism: Hope and endurance', domain: 'vatican.va', url: 'https://www.vatican.va/y', tradition: 'catholic' },
];
const TEXT = 'James 1:4 describes endurance as still being built in you [1][2].\n\n> James 1:4 — "Let steadfastness have its full effect, that you may be perfect and complete, lacking in nothing."\n\nA stray claim [7].';
const chatUi = () => ({
  askAi: true, chats: [], chatsLoading: false, chatsError: null, activeChatId: 'c1', creatingChat: false,
  createChatError: null, historyError: null, historyLoading: false, chatEmpty: false, sendBlocked: false, chatNotice: null,
  restoredDraft: null, onSelectChat: vi.fn(), onCreateChat: vi.fn(), onRefreshChats: vi.fn(), onRetryHistory: vi.fn(),
  onClearChatErrors: vi.fn(), onRenameChat: vi.fn(), onDeleteChat: vi.fn(), onDraftRestored: vi.fn(),
});
const view = (msg, extra = {}) => render(
  <AgentChatThread chatUi={chatUi()} agent={{ id: 'ask-ai', name: 'Ask AI' }} user={{ user_id: 'u' }} onBack={vi.fn()} onSend={vi.fn()}
    agentThinking={false} allNotes={[]} curBook="John" curChapter={15} onNavigateVerse={extra.nav || vi.fn()}
    messages={[{ text: 'Q?', mine: true }, { text: TEXT, mine: false, sources: SOURCES, timestamp: '2026-12-22T10:00:00Z', ...msg }]} />,
);

beforeEach(() => { window.HTMLElement.prototype.scrollIntoView = () => {}; window.ResizeObserver = window.ResizeObserver || class { observe() {} unobserve() {} disconnect() {} }; });
afterEach(cleanup);

describe('Ask AI redesign', () => {
  it('renders marker pills with labels and drops markers without a source', () => {
    const { container } = view();
    expect(screen.getByRole('button', { name: 'Source 1' })).toBeTruthy();
    expect(screen.getByRole('button', { name: 'Source 2' })).toBeTruthy();
    expect(screen.queryByRole('button', { name: 'Source 7' })).toBeNull();
    expect(container.textContent).not.toContain('[7]');
    expect(container.textContent).not.toContain('[1]');
  });

  it('marker tap opens the list, highlights row n and turns solid; tapping again clears', () => {
    const { container } = view();
    fireEvent.click(screen.getByRole('button', { name: 'Source 2' }));
    const m2 = screen.getByRole('button', { name: 'Source 2' }); // re-query: the reply re-renders
    expect(screen.getByRole('button', { name: /Sources \(2\)/ }).getAttribute('aria-expanded')).toBe('true');
    const rows = container.querySelectorAll('.ai-source-row');
    expect(rows[1].className).toContain('ai-source-row--on');
    expect(rows[0].className).not.toContain('ai-source-row--on');
    expect(m2.className).toContain('ai-marker--on');
    fireEvent.click(m2);
    expect(container.querySelector('.ai-source-row--on')).toBeNull();
  });

  it('tapping elsewhere clears the highlight', () => {
    const { container } = view();
    fireEvent.click(screen.getByRole('button', { name: 'Source 1' }));
    fireEvent.mouseDown(document.body);
    expect(container.querySelector('.ai-source-row--on')).toBeNull();
  });

  it('markers are dimmed and inert while streaming; no Sources button yet', () => {
    view({ streaming: true });
    const m = screen.getByRole('button', { name: 'Source 1' });
    expect(m.disabled).toBe(true);
    expect(m.className).toContain('ai-marker--dim');
    expect(screen.queryByRole('button', { name: /Sources \(/ })).toBeNull();
  });

  it('a reply with no sources shows no raw markers and no button', () => {
    const { container } = view({ sources: undefined });
    expect(container.textContent).not.toMatch(/\[\d\]/);
    expect(screen.queryByRole('button', { name: /Sources \(/ })).toBeNull();
  });

  it('a blockquote that opens with a reference becomes scripture block layout B; Open navigates', () => {
    const nav = vi.fn();
    const { container } = view({}, { nav });
    const block = container.querySelector('[data-testid="ai-scripture"]');
    expect(block).toBeTruthy();
    expect(within(block).getByText('James 1:4').className).toContain('ai-scripture-ref');
    expect(block.textContent).toContain('Let steadfastness have its full effect');
    expect(block.textContent).not.toContain('\u2014 "Let'); // separator stripped
    fireEvent.click(within(block).getByRole('button', { name: 'Open James 1:4 in the Bible' }));
    expect(nav).toHaveBeenCalledWith('James', 1, 4);
  });

  it('inline verse chip is a labelled button that opens the passage', () => {
    const nav = vi.fn();
    view({}, { nav });
    const chip = screen.getAllByRole('button', { name: 'Open James 1:4 in the Bible' }).find(b => b.className.includes('ai-verse-chip'));
    fireEvent.click(chip);
    expect(nav).toHaveBeenCalledWith('James', 1, 4);
  });

  it('Sources button label, 12px gap class and collapsed default', () => {
    const { container } = view();
    const btn = screen.getByRole('button', { name: /Sources \(2\)/ });
    expect(btn.getAttribute('aria-expanded')).toBe('false');
    expect(container.querySelector('.ai-sources')).toBeTruthy();
  });

  it('composer: placeholder, Verse and Notes chips, Verse shows the attached passage', () => {
    view();
    expect(screen.getByPlaceholderText('Ask about Scripture…')).toBeTruthy();
    fireEvent.click(screen.getByRole('button', { name: /^Verse/ }));
    expect(screen.getByRole('button', { name: /Verse · John 15/ }).getAttribute('aria-pressed')).toBe('true');
    expect(screen.getByRole('button', { name: /Notes/ })).toBeTruthy();
  });
});
