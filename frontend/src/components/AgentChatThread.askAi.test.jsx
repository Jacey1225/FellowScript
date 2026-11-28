// Thread behaviour around Ask AI rename/delete: empty state, rejected sends,
// blocked sends and the deleted-elsewhere notice.
// Run: cd frontend && npx vitest run src/components/AgentChatThread.askAi.test.jsx
import React from 'react';
import { describe, test, expect, vi, beforeEach, afterEach } from 'vitest';
import { render, screen, fireEvent, cleanup } from '@testing-library/react';
import AgentChatThread from './AgentChatThread.jsx';

const ui = (over = {}) => ({
  askAi: true, chats: [], chatsLoading: false, chatsError: null, activeChatId: null, creatingChat: false,
  createChatError: null, historyError: null, historyLoading: false, chatEmpty: false, sendBlocked: false,
  chatNotice: null, restoredDraft: null,
  onSelectChat: vi.fn(), onCreateChat: vi.fn(), onRefreshChats: vi.fn(), onRetryHistory: vi.fn(),
  onClearChatErrors: vi.fn(), onRenameChat: vi.fn(), onDeleteChat: vi.fn(), onDraftRestored: vi.fn(),
  ...over,
});
const thread = (chatUi, onSend = vi.fn()) => (
  <AgentChatThread chatUi={chatUi} agent={{ id: 'ask-ai', name: 'Ask AI' }} messages={[]} user={{ user_id: 'u1' }}
    onBack={vi.fn()} onSend={onSend} agentThinking={false} allNotes={[]} />
);
const composer = () => screen.queryByPlaceholderText('Ask your spiritual guide…');
const type = (value) => fireEvent.change(composer(), { target: { value } });
const send = () => screen.getByRole('button', { name: 'Send' });

beforeEach(() => {
  window.ResizeObserver = window.ResizeObserver || class { observe() {} unobserve() {} disconnect() {} };
  window.HTMLElement.prototype.scrollIntoView = () => {};
});
afterEach(() => cleanup());

describe('Ask AI thread with rename/delete states', () => {
  test('no chats: composer hidden, Start a chat uses the create path', () => {
    const chatUi = ui({ chatEmpty: true });
    render(thread(chatUi));
    expect(screen.getByText('No AI chats yet.')).toBeInTheDocument();
    expect(composer()).toBeNull();
    fireEvent.click(screen.getByRole('button', { name: /Start a chat/ }));
    expect(chatUi.onCreateChat).toHaveBeenCalledTimes(1);
  });

  test('a failed create stays on the empty state and shows the error', () => {
    render(thread(ui({ chatEmpty: true, createChatError: "Couldn't start a new chat." })));
    expect(screen.getByText("Couldn't start a new chat.")).toBeInTheDocument();
    expect(screen.getByText('No AI chats yet.')).toBeInTheDocument();
    expect(composer()).toBeNull();
  });

  test('a send that went nowhere keeps the typed text', () => {
    const onSend = vi.fn(() => false);
    render(thread(ui(), onSend));
    type('keep me');
    fireEvent.click(send());
    expect(onSend).toHaveBeenCalledWith('keep me');
    expect(composer().value).toBe('keep me');
  });

  test('an accepted send clears the composer', () => {
    render(thread(ui(), vi.fn(() => true)));
    type('hello');
    fireEvent.click(send());
    expect(composer().value).toBe('');
  });

  test('blocked: nothing is sent, and a failed refresh offers a retry', () => {
    const onSend = vi.fn();
    const chatUi = ui({ sendBlocked: true, chatsError: "Couldn't load chats", chatNotice: 'That chat is no longer available.' });
    render(thread(chatUi, onSend));
    type('stuck');
    expect(send()).toBeDisabled();
    fireEvent.keyDown(composer(), { key: 'Enter', keyCode: 13 });
    expect(onSend).not.toHaveBeenCalled();
    expect(composer().value).toBe('stuck');
    expect(screen.getByText('That chat is no longer available.')).toBeInTheDocument();
    expect(screen.queryByRole('button', { name: 'Try again' })).toBeInTheDocument();
    expect(screen.getByText("Couldn't refresh. Showing saved chats.")).toBeInTheDocument();
    fireEvent.click(screen.getByRole('button', { name: 'Try again' }));
    expect(chatUi.onRefreshChats).toHaveBeenCalledTimes(1);
    expect(chatUi.onRetryHistory).not.toHaveBeenCalled();
  });

  test('a rejected send returns to an empty composer without resending', () => {
    const onSend = vi.fn();
    const chatUi = ui();
    const view = render(thread(chatUi, onSend));
    view.rerender(thread({ ...chatUi, restoredDraft: { id: 1, text: 'lost words' } }, onSend));
    expect(composer().value).toBe('lost words');
    expect(chatUi.onDraftRestored).toHaveBeenCalled();
    expect(onSend).not.toHaveBeenCalled();
  });

  test('a rejected send never overwrites newer typing', () => {
    const chatUi = ui();
    const view = render(thread(chatUi));
    type('newer');
    view.rerender(thread({ ...chatUi, restoredDraft: { id: 1, text: 'older' } }));
    expect(composer().value).toBe('newer');
  });

  test('the deleted-elsewhere notice is dismissible and has no history retry', () => {
    const chatUi = ui({ chatNotice: 'That chat is no longer available.' });
    render(thread(chatUi));
    expect(screen.queryByRole('button', { name: 'Try again' })).toBeNull();
    fireEvent.click(screen.getByRole('button', { name: 'Dismiss' }));
    expect(chatUi.onClearChatErrors).toHaveBeenCalled();
  });
});
