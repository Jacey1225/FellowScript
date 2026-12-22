// Rename/delete of Ask AI chats from the header popover and the contacts list.
// Run: cd frontend && npx vitest run src/components/AskAiChatActions.test.jsx
import React from 'react';
import { describe, test, expect, vi, beforeEach, afterEach } from 'vitest';
import { render, screen, fireEvent, cleanup, waitFor } from '@testing-library/react';

vi.mock('../hooks/useCollapsedSections.js', () => ({ useCollapsedSections: () => [{}, vi.fn()] }));
vi.mock('../hooks/useCapabilities.js', () => ({ useCapabilities: () => ({}) }));

import AgentChatSwitcher from './AgentChatSwitcher.jsx';
import ContactsPanel from './ContactsPanel.jsx';
import { normalizeChatTitle } from '../lib/agentChats.js';

const CHATS = [
  { id: 'c1', title: 'Grace talk', created_at: '2026-10-01T00:00:00Z', last_message_at: '2026-10-02T12:00:00Z' },
  { id: 'c2', title: 'Psalm 23', created_at: '2026-09-01T00:00:00Z', last_message_at: '2026-09-02T12:00:00Z' },
];
const ok = () => vi.fn().mockResolvedValue({ ok: true });

beforeEach(() => {
  window.ResizeObserver = window.ResizeObserver || class { observe() {} unobserve() {} disconnect() {} };
});
afterEach(() => cleanup());

const switcher = (over = {}) => ({
  askAi: true, chats: CHATS, chatsLoading: false, chatsError: null, activeChatId: 'c1', creatingChat: false,
  onSelectChat: vi.fn(), onCreateChat: vi.fn(), onRefreshChats: vi.fn(), onRenameChat: ok(), onDeleteChat: ok(),
  ...over,
});
const contacts = (askAi) => (
  <ContactsPanel user={{ user_id: 'u1' }} friends={[]} groups={{}} currentContact={null} loaded onLoad={vi.fn()}
    onOpen={vi.fn()} agents={[]} activeAgent={null}
    askAi={{ chats: CHATS, activeChatId: 'c1', onOpenChat: vi.fn(), onNewChat: vi.fn(), onRefresh: vi.fn(), onRenameChat: ok(), onDeleteChat: ok(), ...askAi }} />
);
const chooseAction = async (title, action) => {
  fireEvent.click(await screen.findByRole('button', { name: `Options for ${title}` }));
  fireEvent.click(await screen.findByRole('menuitem', { name: new RegExp(action) }));
};
const field = () => screen.getByLabelText('Chat name');
const dialogButton = (name) => screen.getByRole('button', { name: new RegExp(`${name}$`) });

describe('normalizeChatTitle', () => {
  test('matches the server rules', () => {
    expect(normalizeChatTitle('  a\t\n b \u001c c\u0000 ').title).toBe('a b c');
    expect(normalizeChatTitle('​ ⁠').empty).toBe(true);
    expect(normalizeChatTitle('   ').empty).toBe(true);
    expect(normalizeChatTitle('﻿x').title).toBe('﻿x');
    expect(normalizeChatTitle('😀'.repeat(80))).toMatchObject({ length: 80, tooLong: false });
    expect(normalizeChatTitle('😀'.repeat(81)).tooLong).toBe(true);
  });
});

describe('contacts list', { timeout: 20_000 }, () => {
  test('rename sends the normalised title; invalid titles cannot be saved', async () => {
    const onRenameChat = ok();
    const onOpenChat = vi.fn();
    render(contacts({ onRenameChat, onOpenChat }));
    await chooseAction('Grace talk', 'Rename');
    expect(field().value).toBe('Grace talk');
    fireEvent.change(field(), { target: { value: '  ' } });
    expect(screen.getByRole('alert')).toHaveTextContent('Enter a name for this chat.');
    expect(dialogButton('Save')).toBeDisabled();
    fireEvent.change(field(), { target: { value: 'x'.repeat(81) } });
    expect(screen.getByRole('alert')).toHaveTextContent('Names can be up to 80 characters.');
    expect(screen.getByText('81/80')).toBeInTheDocument();
    fireEvent.change(field(), { target: { value: '  New   name ' } });
    fireEvent.keyDown(field(), { key: 'Enter' });
    await waitFor(() => expect(onRenameChat).toHaveBeenCalledWith('c1', 'New name'));
    await waitFor(() => expect(screen.queryByText('Rename chat')).toBeNull());
    expect(onOpenChat).not.toHaveBeenCalled();
    await waitFor(() => expect(screen.getByRole('button', { name: 'Options for Grace talk' })).toHaveFocus());
  });

  test('unchanged title closes without a request', async () => {
    const onRenameChat = ok();
    render(contacts({ onRenameChat }));
    await chooseAction('Grace talk', 'Rename');
    fireEvent.click(dialogButton('Save'));
    await waitFor(() => expect(screen.queryByText('Rename chat')).toBeNull());
    expect(onRenameChat).not.toHaveBeenCalled();
  });

  test('delete needs confirmation; failure keeps the dialog and allows a retry', async () => {
    const onDeleteChat = vi.fn()
      .mockResolvedValueOnce({ ok: false, reason: 'error', message: "Couldn't delete this chat. Check your connection and try again." })
      .mockResolvedValue({ ok: true });
    render(contacts({ onDeleteChat }));
    await chooseAction('Grace talk', 'Delete');
    expect(onDeleteChat).not.toHaveBeenCalled();
    expect(screen.getByText(/all its messages will be permanently deleted/)).toBeInTheDocument();
    await waitFor(() => expect(dialogButton('Cancel')).toHaveFocus());
    fireEvent.click(dialogButton('Delete'));
    expect(await screen.findByRole('alert')).toHaveTextContent("Couldn't delete this chat.");
    fireEvent.click(dialogButton('Delete'));
    await waitFor(() => expect(screen.queryByText('Delete this chat?')).toBeNull());
    expect(onDeleteChat).toHaveBeenCalledTimes(2);
  });

  test('cancel deletes nothing; a 404 closes with a notice', async () => {
    const onDeleteChat = vi.fn().mockResolvedValue({ ok: false, reason: 'not_found' });
    render(contacts({ onDeleteChat }));
    await chooseAction('Psalm 23', 'Delete');
    fireEvent.click(dialogButton('Cancel'));
    expect(onDeleteChat).not.toHaveBeenCalled();
    await chooseAction('Psalm 23', 'Delete');
    fireEvent.click(dialogButton('Delete'));
    expect(await screen.findByText('That chat was already deleted.')).toBeInTheDocument();
    expect(screen.queryByText('Delete this chat?')).toBeNull();
  });
});

describe('header popover', { timeout: 20_000 }, () => {
  const openList = () => fireEvent.click(screen.getByRole('button', { name: 'Your AI chats' }));

  test('Ask AI uses a list with separate buttons, not options', async () => {
    render(<AgentChatSwitcher chatUi={switcher()} agentName="Ask AI" />);
    openList();
    expect(await screen.findAllByRole('listitem')).toHaveLength(2);
    expect(screen.queryAllByRole('option')).toHaveLength(0);
    expect(screen.getByText('Grace talk').closest('button')).toHaveAttribute('aria-current', 'true');
  });

  test('using the row menu keeps the popover open and does not select the chat', async () => {
    const chatUi = switcher();
    render(<AgentChatSwitcher chatUi={chatUi} agentName="Ask AI" />);
    openList();
    fireEvent.click(await screen.findByRole('button', { name: 'Options for Grace talk' }));
    const item = await screen.findByRole('menuitem', { name: /Rename/ });
    fireEvent.mouseDown(item);
    expect(screen.getByRole('button', { name: 'Your AI chats' })).toHaveAttribute('aria-expanded', 'true');
    expect(chatUi.onSelectChat).not.toHaveBeenCalled();
  });

  test('Escape closes only the menu first, then the popover', async () => {
    render(<AgentChatSwitcher chatUi={switcher()} agentName="Ask AI" />);
    openList();
    const trigger = screen.getByRole('button', { name: 'Your AI chats' });
    const options = await screen.findByRole('button', { name: 'Options for Grace talk' });
    fireEvent.click(options);
    fireEvent.keyDown(await screen.findByRole('menuitem', { name: /Rename/ }), { key: 'Escape' });
    expect(trigger).toHaveAttribute('aria-expanded', 'true');
    await waitFor(() => expect(options).toHaveFocus());
    fireEvent.keyDown(options, { key: 'Escape' });
    expect(trigger).toHaveAttribute('aria-expanded', 'false');
  });

  test('rename from the popover closes it, saves and returns focus to Chats', async () => {
    const chatUi = switcher();
    render(<AgentChatSwitcher chatUi={chatUi} agentName="Ask AI" />);
    openList();
    await chooseAction('Psalm 23', 'Rename');
    await screen.findByLabelText('Chat name'); // dialog opens after the row menu has finished closing
    const trigger = screen.getByRole('button', { name: 'Your AI chats', hidden: true });
    expect(trigger).toHaveAttribute('aria-expanded', 'false');
    fireEvent.change(field(), { target: { value: 'Shepherd' } });
    fireEvent.click(dialogButton('Save'));
    await waitFor(() => expect(chatUi.onRenameChat).toHaveBeenCalledWith('c2', 'Shepherd'));
    await waitFor(() => expect(trigger).toHaveFocus());
  });
});
