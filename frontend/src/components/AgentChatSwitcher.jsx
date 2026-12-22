import React, { useEffect, useRef, useState } from 'react';
import { Button, Popover, Spin, Tooltip, Typography } from 'antd';
import { CheckCircleFilled, MessageOutlined, PlusOutlined, LoadingOutlined } from '@ant-design/icons';
import { chatActivityIso, chatDateLabel, chatDisplayTitle } from '../lib/agentChats.js';
import { AskAiChatMenu, DeleteChatModal, RenameChatModal } from './AskAiChatActions.jsx';
import '../styles/askai-ember.css';

const { Text } = Typography;

const SECONDARY = 'rgba(242,242,242,0.6)';
const GOLD = 'rgba(255,198,26,0.65)';

// `Tag` is span inside a button (Ask AI rows), div in the legacy option rows.
function ChatRowText({ chat, as: Tag = 'div', ember = false }) {
  const untitled = !(chat.title || '').trim();
  if (ember) {
    return (
      <Tag style={{ display: 'block', flex: 1, minWidth: 0 }}>
        <Tag className={`ai-row-title${untitled ? ' ai-row-title--untitled' : ''}`}>{chatDisplayTitle(chat)}</Tag>
        <Tag className="ai-row-date">{chatDateLabel(chatActivityIso(chat))}</Tag>
      </Tag>
    );
  }
  return (
    <Tag style={{ display: 'block', flex: 1, minWidth: 0 }}>
      <Tag style={{
        display: 'block', fontFamily: "'Inter', sans-serif", fontSize: '0.8rem', overflow: 'hidden',
        textOverflow: 'ellipsis', whiteSpace: 'nowrap',
        color: untitled ? SECONDARY : 'var(--parchment)',
      }}>
        {chatDisplayTitle(chat)}
      </Tag>
      <Tag style={{ display: 'block', fontFamily: "'Inter', sans-serif", fontSize: '0.68rem', color: SECONDARY }}>
        {chatDateLabel(chatActivityIso(chat))}
      </Tag>
    </Tag>
  );
}

const rowStyle = (active, hover) => ({
  minHeight: 44, display: 'flex', alignItems: 'center', borderRadius: 8, boxSizing: 'border-box',
  background: hover ? 'rgba(255,255,255,0.08)' : 'rgba(255,255,255,0.045)',
  border: active ? '1.5px solid var(--gold)' : '1.5px solid transparent',
});

// Legacy agent chats: a listbox option.
function ChatRow({ chat, active, focused, onSelect, rowRef }) {
  const [hover, setHover] = useState(false);
  return (
    <div
      ref={rowRef}
      role="option"
      aria-selected={active}
      tabIndex={focused ? 0 : -1}
      onClick={() => onSelect(chat.id)}
      onKeyDown={e => { if (e.key === 'Enter' || e.key === ' ') { e.preventDefault(); onSelect(chat.id); } }}
      onMouseEnter={() => setHover(true)}
      onMouseLeave={() => setHover(false)}
      style={{ ...rowStyle(active, hover), gap: '0.5rem', cursor: 'pointer', padding: '0.35rem 0.6rem' }}
    >
      <ChatRowText chat={chat} />
      {active && <CheckCircleFilled aria-hidden style={{ color: 'var(--gold)' }} />}
    </div>
  );
}

// Ask AI chats: the open button and the options menu are siblings.
function AskAiRow({ chat, active, onSelect, onFocus, rowRef, menuOpen, onMenuOpenChange, onAction, menuRef }) {
  return (
    <div role="listitem" className={`ai-chatrow${active ? ' ai-chatrow--on' : ''}`}>
      <button type="button" ref={rowRef} className="ai-row-btn askai-row-btn" aria-current={active ? 'true' : undefined}
        onClick={() => onSelect(chat.id)} onFocus={onFocus}>
        <ChatRowText chat={chat} as="span" ember />
        {active && <CheckCircleFilled aria-hidden className="ai-row-check" />}
      </button>
      <AskAiChatMenu chat={chat} open={menuOpen} onOpenChange={onMenuOpenChange} buttonRef={menuRef}
        onRename={c => onAction('rename', c)} onDelete={c => onAction('delete', c)} />
    </div>
  );
}

function isToday(iso) {
  const d = new Date(iso);
  const now = new Date();
  return !Number.isNaN(d.getTime()) && d.toDateString() === now.toDateString();
}

function ChatList({ chatUi, agentName, onClose, menuId, onMenuChange, menuRefs, onAction }) {
  const askAi = !!chatUi.askAi;
  const canEdit = askAi && !!(chatUi.onRenameChat && chatUi.onDeleteChat);
  const { chats, chatsLoading, chatsError, activeChatId, creatingChat, onSelectChat, onCreateChat, onRefreshChats } = chatUi;
  const [focusIdx, setFocusIdx] = useState(() => Math.max(0, chats.findIndex(c => c.id === activeChatId)));
  const rowRefs = useRef([]);

  useEffect(() => { rowRefs.current[focusIdx]?.focus(); }, [focusIdx]);

  const onKeyDown = (e) => {
    // Arrows move between rows only, never from the options button or its menu.
    if (canEdit && !rowRefs.current.includes(e.target)) return;
    if (e.key === 'ArrowDown') { e.preventDefault(); setFocusIdx(i => Math.min(chats.length - 1, i + 1)); }
    else if (e.key === 'ArrowUp') { e.preventDefault(); setFocusIdx(i => Math.max(0, i - 1)); }
  };

  const select = (id) => { onClose(); onSelectChat(id); };
  const create = async () => { const c = await onCreateChat(); if (c) onClose(); };

  const loadingFirst = chatsLoading && chats.length === 0 && !chatsError;
  return (
    <div className={askAi ? 'ai-chatlist' : undefined}
      style={askAi ? undefined : { width: 280, maxHeight: 'min(320px, 60vh)', display: 'flex', flexDirection: 'column', gap: '0.35rem' }}>
      {!askAi && (
      <div style={{ display: 'flex', alignItems: 'baseline', gap: '0.4rem', padding: '0 0.2rem' }}>
        <Text strong style={{ fontSize: '0.8rem', color: 'var(--parchment)' }}>Chats</Text>
        <Text style={{ fontSize: '0.7rem', color: SECONDARY, overflow: 'hidden', textOverflow: 'ellipsis', whiteSpace: 'nowrap' }}>{agentName}</Text>
      </div>
      )}

      {chatsError && chats.length > 0 && (
        <div role="status" aria-live="polite" style={{ fontSize: '0.7rem', color: SECONDARY, padding: '0 0.2rem' }}>
          {askAi ? "Couldn't refresh. Showing saved chats." : "Couldn't refresh chats"}
        </div>
      )}

      <div role={canEdit ? 'list' : 'listbox'} aria-label={askAi ? 'Your AI chats' : `Chats with ${agentName}`} onKeyDown={onKeyDown}
        style={{ overflowY: 'auto', display: 'flex', flexDirection: 'column', gap: 4, minHeight: 0 }}>
        {loadingFirst && (
          <div aria-label="Loading chats" role="status" style={{ display: 'flex', flexDirection: 'column', gap: 4 }}>
            {[0, 1, 2].map(i => (askAi
              ? <div key={i} className="ai-skel" />
              : <div key={i} style={{ height: 44, borderRadius: 8, background: 'rgba(255,255,255,0.05)' }} />))}
          </div>
        )}
        {chatsError && chats.length === 0 && (
          <div role="alert" style={{ padding: '0.6rem', textAlign: 'center' }}>
            <Text style={{ display: 'block', fontSize: '0.74rem', color: SECONDARY, marginBottom: 6 }}>{askAi ? "Couldn't load your chats." : "Couldn't load chats"}</Text>
            <Button size="small" onClick={() => onRefreshChats()}>Try again</Button>
          </div>
        )}
        {!loadingFirst && !chatsError && chats.length === 0 && (
          <div style={{ padding: '0.6rem', textAlign: 'center' }}>
            <Text style={{ display: 'block', fontSize: '0.74rem', color: SECONDARY, marginBottom: 6 }}>{askAi ? 'No AI chats yet.' : 'No chats yet'}</Text>
            <Button size="small" onClick={create}>Start a chat</Button>
          </div>
        )}
        {chats.map((c, i) => (canEdit ? (
          <React.Fragment key={c.id}>
          {(i === 0 || isToday(chatActivityIso(c)) !== isToday(chatActivityIso(chats[i - 1]))) && (
            <div className="ai-chatlist-section">{isToday(chatActivityIso(c)) ? 'Today' : 'Earlier'}</div>
          )}
          <AskAiRow chat={c} active={c.id === activeChatId} onSelect={select} onFocus={() => setFocusIdx(i)}
            rowRef={el => { rowRefs.current[i] = el; }}
            menuOpen={menuId === c.id} onMenuOpenChange={next => onMenuChange(next ? c.id : null)}
            menuRef={el => { if (el) menuRefs.current.set(c.id, el); else menuRefs.current.delete(c.id); }}
            onAction={onAction} />
          </React.Fragment>
        ) : (
          <ChatRow key={c.id} chat={c} active={c.id === activeChatId} focused={i === focusIdx}
            rowRef={el => { rowRefs.current[i] = el; }} onSelect={select} />
        )))}
      </div>

      {!askAi && (
      <Button size="small" type="text" icon={creatingChat ? <LoadingOutlined /> : <PlusOutlined />}
        disabled={creatingChat} onClick={create}
        style={{ color: GOLD, alignSelf: 'flex-start', opacity: creatingChat ? 0.45 : 1 }}>
        New chat
      </Button>
      )}
    </div>
  );
}

// Thread-header controls for the multi-chat dock (flag `agent_chats`): a Chats
// popover plus an icon-only New chat button. Rendered only when the flag is on.
export default function AgentChatSwitcher({ chatUi, agentName }) {
  const [open, setOpen] = useState(false);
  const btnRef = useRef(null);
  const { creatingChat, onCreateChat, onRefreshChats } = chatUi;

  // Ask AI rename/delete. The open row menu is tracked here so Escape can close
  // it alone, and the dialog lives here because the popover closes first.
  const [menuId, setMenuId] = useState(null);
  const [dialog, setDialog] = useState(null);
  const menuRefs = useRef(new Map());
  const focusTimer = useRef(null);
  useEffect(() => () => clearTimeout(focusTimer.current), []);

  const close = () => { setMenuId(null); setOpen(false); btnRef.current?.focus(); };
  const onOpenChange = (next) => {
    setOpen(next);
    if (next) onRefreshChats();
    else setMenuId(null);
  };
  // The row menu closes first and finishes its leave animation before the popover
  // unmounts and the dialog opens (otherwise the menu is left stranded behind the scrim).
  const actionTimer = useRef(null);
  useEffect(() => () => clearTimeout(actionTimer.current), []);
  const onAction = (type, chat) => {
    setMenuId(null);
    clearTimeout(actionTimer.current);
    actionTimer.current = setTimeout(() => { close(); setDialog({ type, chat }); }, 220);
  };
  const closeDialog = () => {
    setDialog(null);
    focusTimer.current = setTimeout(() => btnRef.current?.focus(), 0);
  };
  const onKeyDown = (e) => {
    if (e.key !== 'Escape') return;
    if (menuId) {
      e.stopPropagation();
      menuRefs.current.get(menuId)?.focus();
      setMenuId(null);
    } else if (open) {
      e.stopPropagation();
      close();
    }
  };

  return (
    <div style={{ display: 'inline-flex', alignItems: 'center', gap: chatUi.askAi ? 8 : 2, flexShrink: 0 }}
      onKeyDown={dialog ? undefined : onKeyDown}>
      <Popover
        open={open}
        onOpenChange={onOpenChange}
        trigger="click"
        placement="bottomRight"
        arrow={false}
        rootClassName={chatUi.askAi ? 'ai-pop' : undefined}
        content={<ChatList chatUi={chatUi} agentName={agentName} onClose={close}
          menuId={menuId} onMenuChange={setMenuId} menuRefs={menuRefs} onAction={onAction} />}
      >
        {chatUi.askAi ? (
          <button type="button" ref={btnRef} className="ai-btn ai-btn--secondary" aria-label="Your AI chats"
            aria-haspopup="dialog" aria-expanded={open}>
            <MessageOutlined /><span className="agent-chats-label">Chats</span>
          </button>
        ) : (
        <Button ref={btnRef} type="text" icon={<MessageOutlined />}
          aria-label={`Chats with ${agentName}`} aria-haspopup="listbox" aria-expanded={open}
          style={{ color: GOLD, minWidth: 32, minHeight: 32, fontSize: '0.74rem' }}>
          <span className="agent-chats-label">Chats</span>
        </Button>
        )}
      </Popover>
      {chatUi.askAi ? (
        <button type="button" className="ai-btn ai-btn--primary" aria-label="New AI chat"
          disabled={creatingChat} onClick={onCreateChat}>
          {creatingChat ? <Spin size="small" /> : <PlusOutlined />}New
        </button>
      ) : (
      <Tooltip title="New chat">
        <Button type="text" aria-label={chatUi.askAi ? 'New AI chat' : `New chat with ${agentName}`}
          icon={creatingChat ? <Spin size="small" /> : <PlusOutlined />}
          disabled={creatingChat} onClick={onCreateChat}
          style={{ color: GOLD, minWidth: 32, minHeight: 32, opacity: creatingChat ? 0.45 : 1 }} />
      </Tooltip>
      )}
      {dialog?.type === 'rename' && (
        <RenameChatModal key={dialog.chat.id} chat={dialog.chat} onSubmit={chatUi.onRenameChat} onClose={closeDialog} />
      )}
      {dialog?.type === 'delete' && (
        <DeleteChatModal key={dialog.chat.id} chat={dialog.chat} onSubmit={chatUi.onDeleteChat} onClose={closeDialog} />
      )}
    </div>
  );
}
