import React, { useState, useEffect, useRef } from 'react';
import { AskAiChatMenu, DeleteChatModal, RenameChatModal } from './AskAiChatActions.jsx';
import JoinWithLinkModal from './JoinWithLinkModal.jsx';
import { Field, RadioList } from './forms/index.js';
import { formTheme } from '../lib/formTokens.js';
import { useCapabilities } from '../hooks/useCapabilities.js';
import { exploreEntryUrl } from '../lib/exploreEntry.js';
import { useCollapsedSections } from '../hooks/useCollapsedSections.js';
import { chatActivityIso, chatDateLabel, chatDisplayTitle } from '../lib/agentChats.js';
import { Button, Avatar, Typography, Modal, Form, Checkbox, Spin, Dropdown, Radio, Input, message as antMessage, ConfigProvider } from 'antd';
import {
  MessageOutlined, PlusOutlined, EditOutlined, DeleteOutlined, UserAddOutlined,
  RobotOutlined, MoreOutlined, DownOutlined, FlagOutlined, StopOutlined, CompassOutlined,
} from '@ant-design/icons';

const { Text } = Typography;

function agentLabel(agent) {
  if (agent?.name) return agent.name;
  if (!agent?.role || agent.role.startsWith('You are a spiritual')) return 'Spiritual Guide';
  const firstLine = agent.role.split('\n').find(l => l.trim());
  return (firstLine || '').slice(0, 26) || 'Agent';
}

// ── Collapsible section label ────────────────────────────────────────────────

function SectionToggle({ label, collapsed, onToggle, controlsId }) {
  return (
    <button
      type="button"
      onClick={onToggle}
      aria-expanded={!collapsed}
      aria-controls={controlsId}
      style={{
        display: 'inline-flex', alignItems: 'center', gap: 5, minHeight: 28,
        background: 'none', border: 'none', padding: 0, cursor: 'pointer',
        fontFamily: "'Space Grotesk', sans-serif", fontWeight: 700, fontSize: '0.52rem',
        letterSpacing: '0.2em', textTransform: 'uppercase', color: 'rgba(255,198,26,0.4)',
      }}
    >
      <DownOutlined aria-hidden="true" style={{
        fontSize: '0.5rem', transition: 'transform 0.2s ease',
        transform: collapsed ? 'rotate(-90deg)' : 'none',
      }} />
      {label}
    </button>
  );
}

// ── Agent row ─────────────────────────────────────────────────────────────────

function AgentRow({ agent, active, onOpen }) {
  return (
    <div
      onClick={onOpen}
      style={{
        display: 'flex', alignItems: 'center', gap: '0.5rem',
        padding: '0.55rem 0.8rem', cursor: 'pointer',
        background: active ? 'rgba(255,198,26,0.12)' : 'transparent',
        borderLeft: `2px solid ${active ? 'var(--gold)' : 'transparent'}`,
        transition: 'background 0.15s, border-color 0.15s',
      }}
      onMouseEnter={e => { if (!active) e.currentTarget.style.background = 'rgba(255,198,26,0.06)'; }}
      onMouseLeave={e => { if (!active) e.currentTarget.style.background = 'transparent'; }}
    >
      <div style={{
        width: 30, height: 30, borderRadius: '50%', flexShrink: 0,
        background: 'rgba(255,198,26,0.12)', border: 'none',
        display: 'flex', alignItems: 'center', justifyContent: 'center',
      }}>
        <RobotOutlined style={{ color: 'var(--gold)', fontSize: '0.8rem' }} />
      </div>
      <Text style={{
        fontFamily: 'inherit', fontSize: '0.72rem',
        color: active ? 'var(--parchment)' : 'rgba(242,242,242,0.65)',
        overflow: 'hidden', textOverflow: 'ellipsis', whiteSpace: 'nowrap', flex: 1,
      }}>
        {agentLabel(agent)}
      </Text>
    </div>
  );
}

// ── Ask AI chat row (flag ask_ai_default_agent) ──────────────────────────────

function AskAiChatRow({ chat, active, onOpen, onRename, onDelete, mainRef, menuRef }) {
  const untitled = !(chat.title || '').trim();
  // The open button and the options menu are siblings: no nested controls.
  return (
    <div
      style={{
        display: 'flex', alignItems: 'center',
        background: active ? 'rgba(255,198,26,0.12)' : 'transparent',
        borderLeft: `2px solid ${active ? 'var(--gold)' : 'transparent'}`,
        transition: 'background 0.15s, border-color 0.15s',
      }}
      onMouseEnter={e => { if (!active) e.currentTarget.style.background = 'rgba(255,198,26,0.06)'; }}
      onMouseLeave={e => { if (!active) e.currentTarget.style.background = 'transparent'; }}
    >
      <button
        type="button"
        ref={mainRef}
        className="askai-row-btn"
        aria-current={active ? 'true' : undefined}
        onClick={onOpen}
        style={{
          flex: 1, minWidth: 0, display: 'flex', alignItems: 'center', gap: '0.5rem', minHeight: 44,
          padding: '0.35rem 0.8rem', cursor: 'pointer', background: 'transparent', border: 'none',
          textAlign: 'left', font: 'inherit', color: 'inherit',
        }}
      >
        <span style={{
          width: 30, height: 30, borderRadius: '50%', flexShrink: 0,
          background: 'rgba(255,198,26,0.12)',
          display: 'flex', alignItems: 'center', justifyContent: 'center',
        }}>
          <RobotOutlined aria-hidden="true" style={{ color: 'var(--gold)', fontSize: '0.8rem' }} />
        </span>
        <span style={{ display: 'block', flex: 1, minWidth: 0 }}>
          <span style={{
            display: 'block', fontFamily: "'Inter', sans-serif", fontSize: '0.72rem', overflow: 'hidden',
            textOverflow: 'ellipsis', whiteSpace: 'nowrap',
            color: untitled ? 'rgba(242,242,242,0.55)' : (active ? 'var(--parchment)' : 'rgba(242,242,242,0.75)'),
          }}>
            {chatDisplayTitle(chat)}
          </span>
          <span style={{ display: 'block', fontFamily: "'Inter', sans-serif", fontSize: '0.6rem', color: 'rgba(242,242,242,0.5)' }}>
            {chatDateLabel(chatActivityIso(chat))}
          </span>
        </span>
      </button>
      {onRename && onDelete && (
        <AskAiChatMenu chat={chat} onRename={onRename} onDelete={onDelete} buttonRef={menuRef} />
      )}
    </div>
  );
}

// Ask AI section: the user's separate chats with the one built-in assistant.
// A failed refresh keeps whatever list is already shown (never an invented one).
function AskAiSection({ askAi, collapsed, onToggle }) {
  const chats = askAi.chats || [];
  const loadingFirst = askAi.loading && chats.length === 0 && !askAi.error;
  const sorted = [...chats].sort((a, b) => String(chatActivityIso(b)).localeCompare(String(chatActivityIso(a))));
  // Open rename/delete dialog: { type, chat, neighbors }. Lives here so it
  // survives the row disappearing from the list.
  const [dialog, setDialog] = useState(null);
  const mainRefs = useRef(new Map());
  const menuRefs = useRef(new Map());
  const newChatRef = useRef(null);
  const focusTimer = useRef(null);
  useEffect(() => () => clearTimeout(focusTimer.current), []);

  const openDialog = (type, chat) => {
    const i = sorted.findIndex(c => c.id === chat.id);
    setDialog({ type, chat, neighbors: [sorted[i + 1]?.id, sorted[i - 1]?.id].filter(Boolean) });
  };
  const closeDialog = (outcome) => {
    const { type, chat, neighbors } = dialog;
    setDialog(null);
    // After the dialog has gone, return focus to a control that still exists.
    focusTimer.current = setTimeout(() => {
      const removed = outcome === 'gone' || (type === 'delete' && outcome === 'done');
      const target = removed
        ? neighbors.map(id => mainRefs.current.get(id)).find(Boolean)
        : menuRefs.current.get(chat.id);
      (target || newChatRef.current)?.focus();
    }, 0);
  };
  const keepRef = (map, id) => (el) => { if (el) map.current.set(id, el); else map.current.delete(id); };
  const canEdit = !!(askAi.onRenameChat && askAi.onDeleteChat);
  return (
    <>
      <div style={{ display: 'flex', alignItems: 'center', justifyContent: 'space-between', padding: '0.55rem 0.8rem 0.25rem', borderTop: '1px solid rgba(255,255,255,0.048)', marginTop: '0.3rem' }}>
        <SectionToggle label="Ask AI" collapsed={collapsed} onToggle={onToggle} controlsId="contacts-askai-body" />
        <Button ref={newChatRef} type="text" size="small" icon={<PlusOutlined />} onClick={askAi.onNewChat}
          disabled={askAi.creating} aria-label="New AI chat" title="New AI chat"
          style={{ color: 'rgba(255,198,26,0.5)', padding: '0 3px', minHeight: 28 }} />
      </div>
      {!collapsed && (
        <div id="contacts-askai-body">
          {askAi.createError && (
            <div role="status" aria-live="polite" style={{ display: 'flex', alignItems: 'center', gap: 6, padding: '0.2rem 0.8rem', fontSize: '0.62rem', color: 'rgba(242,242,242,0.7)' }}>
              <span style={{ flex: 1 }}>{askAi.createError}</span>
              <Button type="link" size="small" onClick={askAi.onClearCreateError} style={{ fontSize: '0.62rem', padding: 0 }}>Dismiss</Button>
            </div>
          )}
          {askAi.error && chats.length > 0 && (
            <div role="status" aria-live="polite" style={{ display: 'flex', alignItems: 'center', gap: 6, padding: '0.2rem 0.8rem', fontSize: '0.62rem', color: 'rgba(242,242,242,0.7)' }}>
              <span style={{ flex: 1 }}>Couldn't refresh. Showing saved chats.</span>
              <Button type="link" size="small" onClick={() => askAi.onRefresh()} style={{ fontSize: '0.62rem', padding: 0 }}>Retry</Button>
            </div>
          )}
          {loadingFirst && (
            <div role="status" aria-label="Loading chats" style={{ padding: '0.2rem 0.8rem', display: 'flex', flexDirection: 'column', gap: 4 }}>
              {[0, 1, 2].map(i => <div key={i} style={{ height: 36, borderRadius: 8, background: 'rgba(255,255,255,0.05)' }} />)}
            </div>
          )}
          {askAi.error && chats.length === 0 && (
            <div role="alert" style={{ textAlign: 'center', padding: '0.6rem 0.5rem' }}>
              <Text style={{ display: 'block', color: 'rgba(242,242,242,0.5)', fontSize: '0.62rem', marginBottom: 4 }}>Couldn't load your chats.</Text>
              <Button size="small" onClick={() => askAi.onRefresh()}>Retry</Button>
            </div>
          )}
          {!loadingFirst && !askAi.error && chats.length === 0 && (
            <div style={{ textAlign: 'center', padding: '0.6rem 0.5rem' }}>
              <Text style={{ display: 'block', color: 'rgba(242,242,242,0.5)', fontSize: '0.62rem', marginBottom: 4 }}>No AI chats yet.</Text>
              <Button size="small" type="primary" onClick={askAi.onNewChat} disabled={askAi.creating}>Start a chat</Button>
            </div>
          )}
          {sorted.map(c => (
            <AskAiChatRow key={c.id} chat={c} active={askAi.activeChatId === c.id} onOpen={() => askAi.onOpenChat(c.id)}
              onRename={canEdit ? (chat) => openDialog('rename', chat) : undefined}
              onDelete={canEdit ? (chat) => openDialog('delete', chat) : undefined}
              mainRef={keepRef(mainRefs, c.id)} menuRef={keepRef(menuRefs, c.id)} />
          ))}
        </div>
      )}
      {dialog?.type === 'rename' && (
        <RenameChatModal key={dialog.chat.id} chat={dialog.chat} onSubmit={askAi.onRenameChat} onClose={closeDialog} />
      )}
      {dialog?.type === 'delete' && (
        <DeleteChatModal key={dialog.chat.id} chat={dialog.chat} onSubmit={askAi.onDeleteChat} onClose={closeDialog} />
      )}
    </>
  );
}

// ── Contact row ───────────────────────────────────────────────────────────────

function ContactRow({ contact, active, onOpen, onRemove, onEdit, onReport, onBlock, onViewProfile }) {
  const isFriend = contact.type === 'friend';
  const menuItems = isFriend ? [
    { key: 'report', icon: <FlagOutlined />, label: 'Report User' },
    { key: 'block', icon: <StopOutlined />, label: 'Block User', danger: true },
    { key: 'remove', icon: <DeleteOutlined />, label: 'Remove Friend', danger: true },
  ] : [
    { key: 'edit', icon: <EditOutlined />, label: 'Edit Group' },
    { key: 'remove', icon: <DeleteOutlined />, label: 'Leave Group', danger: true },
  ];
  const handleMenuClick = ({ key, domEvent }) => {
    domEvent.stopPropagation();
    if (key === 'report') onReport(contact);
    else if (key === 'block') onBlock(contact);
    else if (key === 'remove') onRemove();
    else if (key === 'edit') onEdit();
  };
  return (
    <div
      onClick={() => onOpen(contact)}
      style={{
        display: 'flex', alignItems: 'center', gap: '0.5rem',
        padding: '0.55rem 0.8rem', cursor: 'pointer',
        background: active ? 'rgba(255,198,26,0.12)' : 'transparent',
        borderLeft: `2px solid ${active ? 'var(--gold)' : 'transparent'}`,
        transition: 'background 0.15s, border-color 0.15s',
      }}
      onMouseEnter={e => { if (!active) e.currentTarget.style.background = 'rgba(255,198,26,0.06)'; }}
      onMouseLeave={e => { if (!active) e.currentTarget.style.background = 'transparent'; }}
    >
      <Avatar
        size={30}
        src={contact.photoUrl}
        {...(isFriend && onViewProfile ? {
          role: 'button', tabIndex: 0, 'aria-label': `View ${contact.name}'s profile`,
          onClick: (e) => { e.stopPropagation(); onViewProfile(contact.id); },
          onKeyDown: (e) => { if (e.key === 'Enter' || e.key === ' ') { e.preventDefault(); e.stopPropagation(); onViewProfile(contact.id); } },
        } : {})}
        style={{ background: 'rgba(255,198,26,0.15)', border: 'none', color: 'var(--gold)', fontSize: '0.72rem', flexShrink: 0, fontFamily: "'Space Grotesk', sans-serif" }}
      >
        {contact.name[0].toUpperCase()}
      </Avatar>
      <Text
        style={{ fontFamily: 'inherit', fontSize: '0.72rem', color: active ? 'var(--parchment)' : 'rgba(242,242,242,0.65)', overflow: 'hidden', textOverflow: 'ellipsis', whiteSpace: 'nowrap', flex: 1 }}
      >
        {contact.name}
      </Text>
      <Dropdown menu={{ items: menuItems, onClick: handleMenuClick }} trigger={['click']} placement="bottomRight">
        <Button
          type="text" size="small" icon={<MoreOutlined />}
          onClick={e => e.stopPropagation()}
          style={{ color: 'rgba(255,198,26,0.4)', padding: '0 4px', flexShrink: 0 }}
        />
      </Dropdown>
    </div>
  );
}

// ── Report user modal ─────────────────────────────────────────────────────────

const REPORT_REASONS = [
  { value: 'harassment', label: 'Harassment or abusive behavior' },
  { value: 'hate_speech', label: 'Hate speech or discrimination' },
  { value: 'sexual_content', label: 'Sexually explicit or inappropriate content' },
  { value: 'spam', label: 'Spam or scam' },
  { value: 'other', label: 'Other' },
];

export function ReportUserModal({ target, onSubmit, onClose, title }) {
  const [reason, setReason] = useState('harassment');
  const [detail, setDetail] = useState('');
  const [submitting, setSubmitting] = useState(false);

  useEffect(() => { if (target) { setReason('harassment'); setDetail(''); } }, [target]);

  const handleOk = async () => {
    setSubmitting(true);
    const ok = await onSubmit(target.id, reason, detail);
    setSubmitting(false);
    antMessage[ok ? 'success' : 'error'](ok ? 'Report submitted. We review every report within 24 hours.' : 'Could not submit report.');
    onClose();
  };

  return (
    <ConfigProvider theme={formTheme}>
    <Modal
      open={!!target}
      title={title || `Report ${target?.name || ''}`}
      onOk={handleOk}
      onCancel={onClose}
      confirmLoading={submitting}
      okText="Send report"
    >
      <div className="fs-form ff-formstack">
        <RadioList label="Reason" options={REPORT_REASONS} value={reason} onChange={setReason} />
        <Field label="Additional details" optional multiline value={detail} onChange={setDetail}
          maxLength={500} helper="Reports are private." />
      </div>
    </Modal>
    </ConfigProvider>
  );
}

// ── Contacts panel ────────────────────────────────────────────────────────────
// `showAgents` (default true) lets the desktop MessagingPanel hide the agent
// list, since Agent Chat is its own independently dockable panel there.

export default function ContactsPanel({
  user, friends, groups, currentContact,
  onOpen, onViewProfile, onAddFriend, onRemoveFriend, onReportUser, onBlockUser, onCreateGroup, onUpdateGroup, onLeaveGroup,
  loaded, onLoad,
  agents, activeAgent, onOpenAgent, onNewAgent,
  showAgents = true,
  askAi = null,
}) {
  const [friendInput,    setFriendInput]    = useState('');
  const [showAddFriend,  setShowAddFriend]  = useState(false);
  const [friendMsg,      setFriendMsg]      = useState(null); // { type: 'success'|'error', text }
  const [groupModal,     setGroupModal]     = useState(false);
  const [joinLinkModal,  setJoinLinkModal]  = useState(false);
  const [editingGroup,   setEditingGroup]   = useState(null);
  const [reportTarget,   setReportTarget]   = useState(null);
  const [collapsed, toggleCollapsed] = useCollapsedSections(user?.user_id);
  const [form]                              = Form.useForm();
  const caps = useCapabilities();
  // Task 20261003-web-reader-ios-parity (E1): iOS shows an Explore groups row
  // when explorer_browse is on. Desktop has no /explore route, so this opens
  // the https page in the system browser (same hand-off as Publish).
  const exploreUrl = exploreEntryUrl(caps);

  const handleBlock = (contact) => {
    Modal.confirm({
      title: `Block ${contact.name}?`,
      content: "They won't be able to contact you or add you as a friend, and their existing content will be removed from your view. We'll be notified so we can review the situation.",
      okText: 'Block', okButtonProps: { danger: true },
      onOk: async () => {
        const ok = await onBlockUser(contact.id);
        antMessage[ok ? 'success' : 'error'](ok ? `${contact.name} has been blocked.` : 'Could not block this user.');
        await onLoad();
      },
    });
  };

  useEffect(() => { if (!loaded) onLoad(); }, []);

  const handleAddFriend = async () => {
    if (!friendInput.trim()) return;
    const result = await onAddFriend(friendInput.trim());
    if (result.ok) {
      setFriendInput('');
      setFriendMsg({ type: 'success', text: 'If that username exists, a request was sent.' });
      await onLoad();
      setTimeout(() => { setShowAddFriend(false); setFriendMsg(null); }, 1800);
    } else {
      setFriendMsg({ type: 'error', text: result.detail || 'Request failed.' });
    }
  };

  const handleGroupOk = async () => {
    const vals = form.getFieldsValue();
    if (editingGroup) {
      await onUpdateGroup(editingGroup.id, vals.title, vals.members || []);
    } else {
      await onCreateGroup(vals.title, vals.members || []);
    }
    setGroupModal(false);
    setEditingGroup(null);
    form.resetFields();
    await onLoad();
  };

  const openNewGroup = () => { setEditingGroup(null); form.resetFields(); setGroupModal(true); };

  if (!user) {
    return (
      <div style={{ display: 'flex', flexDirection: 'column', alignItems: 'center', justifyContent: 'center', height: '100%', padding: '1.2rem', textAlign: 'center', gap: '0.8rem' }}>
        <MessageOutlined style={{ fontSize: 22, color: 'rgba(255,198,26,0.35)' }} />
        <Text style={{ fontSize: '0.68rem', color: 'rgba(242,242,242,0.3)', lineHeight: 1.5 }}>Sign in to message study partners.</Text>
      </div>
    );
  }

  const groupList = Object.entries(groups || {});

  return (
    <>
      <div style={{ padding: '0.9rem 0.8rem 0.6rem', borderBottom: '1px solid rgba(255,255,255,0.072)', flexShrink: 0 }}>
        <Text style={{ fontFamily: "'Space Grotesk', sans-serif", fontWeight: 700, fontSize: '0.58rem', letterSpacing: '0.24em', textTransform: 'uppercase', color: 'rgba(255,198,26,0.55)' }}>
          Messages
        </Text>
      </div>

      <div style={{ flex: 1, overflowY: 'auto' }}>
        {/* Friends */}
        <div style={{ display: 'flex', alignItems: 'center', justifyContent: 'space-between', padding: '0.55rem 0.8rem 0.25rem' }}>
          <SectionToggle label="Friends" collapsed={!!collapsed.friends} onToggle={() => toggleCollapsed('friends')} controlsId="contacts-friends-body" />
          <Button type="text" size="small" icon={<UserAddOutlined />} onClick={() => setShowAddFriend(v => !v)}
            aria-label="Add a friend" aria-expanded={showAddFriend}
            style={{ color: 'rgba(255,198,26,0.5)', padding: '0 3px', height: 20 }} />
        </div>
        {!collapsed.friends && (
        <div id="contacts-friends-body">
        {showAddFriend && (
          <div style={{ padding: '0.25rem 0.7rem 0.4rem' }}>
            <Input
              size="small" placeholder="Username"
              value={friendInput}
              onChange={e => { setFriendInput(e.target.value); if (friendMsg) setFriendMsg(null); }}
              onPressEnter={handleAddFriend}
              suffix={<Button type="link" size="small" onClick={handleAddFriend} style={{ padding: 0, fontSize: '0.6rem' }}>Add</Button>}
              style={{ fontSize: '0.72rem' }}
            />
            {friendMsg && (
              <div style={{
                marginTop: '0.3rem',
                fontSize: '0.63rem',
                fontFamily: 'inherit',
                color: friendMsg.type === 'success' ? '#6dbf7e' : '#e07070',
                display: 'flex',
                alignItems: 'center',
                gap: '0.3rem',
              }}>
                <span>{friendMsg.type === 'success' ? '✓' : '✕'}</span>
                {friendMsg.text}
              </div>
            )}
          </div>
        )}
        {!loaded
          ? <div style={{ textAlign: 'center', padding: '0.8rem' }}><Spin size="small" /></div>
          : friends.length === 0
            ? <Text style={{ display: 'block', textAlign: 'center', padding: '0.6rem 0.5rem', color: 'rgba(242,242,242,0.2)', fontSize: '0.62rem' }}>No friends yet</Text>
            : friends.map(f => (
                <ContactRow key={f.id} contact={f} active={currentContact?.id === f.id} onOpen={onOpen}
                  onRemove={() => { onRemoveFriend(f.id); onLoad(); }}
                  onReport={setReportTarget} onBlock={handleBlock} onViewProfile={onViewProfile} />
              ))
        }

        </div>
        )}

        {/* Groups */}
        <div style={{ display: 'flex', alignItems: 'center', justifyContent: 'space-between', padding: '0.55rem 0.8rem 0.25rem', borderTop: '1px solid rgba(255,255,255,0.048)', marginTop: '0.3rem' }}>
          <SectionToggle label="Groups" collapsed={!!collapsed.groups} onToggle={() => toggleCollapsed('groups')} controlsId="contacts-groups-body" />
          <span style={{ display: 'flex', alignItems: 'center', gap: 4 }}>
            <Button type="text" size="small" onClick={() => setJoinLinkModal(true)}
              style={{ color: 'rgba(255,198,26,0.7)', padding: '0 6px', minHeight: 44, fontSize: '0.62rem' }}>
              Join with a link
            </Button>
            <Button type="text" size="small" icon={<PlusOutlined />} onClick={openNewGroup} aria-label="Create a group"
              style={{ color: 'rgba(255,198,26,0.5)', padding: '0 3px', height: 20 }} />
          </span>
        </div>
        {!collapsed.groups && (
        <div id="contacts-groups-body">
        {exploreUrl && (
          <button
            type="button"
            className="explore-groups-row"
            onClick={() => { window.open(exploreUrl, '_blank', 'noopener,noreferrer'); }}
          >
            <CompassOutlined aria-hidden="true" />
            <span className="explore-groups-row-text">Explore groups</span>
            <span className="group-info-sr"> (opens in your browser)</span>
          </button>
        )}
        {groupList.length === 0
          ? <Text style={{ display: 'block', textAlign: 'center', padding: '0.6rem 0.5rem', color: 'rgba(242,242,242,0.2)', fontSize: '0.62rem' }}>No groups yet</Text>
          : groupList.map(([gid, g]) => {
              const contact = { id: gid, name: g.title || gid.slice(0, 8), type: 'group', toUsers: g.users || [], group_id: gid, photoUrl: g.photoUrl || null };
              return (
                <ContactRow key={gid} contact={contact} active={currentContact?.id === gid} onOpen={onOpen}
                  onRemove={() => { onLeaveGroup(gid); onLoad(); }}
                  onEdit={() => { setEditingGroup(contact); form.setFieldsValue({ title: g.title, members: (g.users || []).filter(id => id !== user?.user_id) }); setGroupModal(true); }}
                />
              );
            })
        }

        </div>
        )}

        {/* Ask AI (flag ask_ai_default_agent): replaces the Agents list. */}
        {askAi && (
          <AskAiSection askAi={askAi} collapsed={!!collapsed.askAi} onToggle={() => toggleCollapsed('askAi')} />
        )}

        {/* Agents (legacy, flag off) */}
        {showAgents && !askAi && (
          <>
            <div style={{ display: 'flex', alignItems: 'center', justifyContent: 'space-between', padding: '0.55rem 0.8rem 0.25rem', borderTop: '1px solid rgba(255,255,255,0.048)', marginTop: '0.3rem' }}>
              <Text style={{ fontFamily: "'Space Grotesk', sans-serif", fontWeight: 700, fontSize: '0.52rem', letterSpacing: '0.2em', textTransform: 'uppercase', color: 'rgba(255,198,26,0.4)' }}>Agents</Text>
              <Button type="text" size="small" icon={<PlusOutlined />} onClick={onNewAgent}
                style={{ color: 'rgba(255,198,26,0.5)', padding: '0 3px', height: 20 }} />
            </div>
            {(agents || []).length === 0
              ? <Text style={{ display: 'block', textAlign: 'center', padding: '0.6rem 0.5rem', color: 'rgba(242,242,242,0.2)', fontSize: '0.62rem' }}>No agent chats yet</Text>
              : (agents || []).filter(a => a.enabled !== false).map(agent => (
                  <AgentRow key={agent.id} agent={agent} active={activeAgent?.id === agent.id} onOpen={() => onOpenAgent(agent)} />
                ))
            }
          </>
        )}
      </div>

      <JoinWithLinkModal open={joinLinkModal} onClose={() => setJoinLinkModal(false)} />

      {/* Group modal */}
      <ConfigProvider theme={formTheme}>
      <Modal
        open={groupModal}
        title={editingGroup ? 'Edit Group' : 'New Group'}
        onOk={handleGroupOk}
        onCancel={() => { setGroupModal(false); setEditingGroup(null); form.resetFields(); }}
        okText={editingGroup ? 'Update' : 'Create'}
      >
        <Form form={form} layout="vertical">
          <Form.Item name="title" label="Group name" rules={[{ required: true }]}>
            <Input placeholder="Study Group" />
          </Form.Item>
          <Form.Item name="members" label="Members">
            <Checkbox.Group style={{ display: 'flex', flexDirection: 'column', gap: 6 }}>
              {friends.map(f => (
                <Checkbox key={f.id} value={f.id} style={{ color: 'rgba(242,242,242,0.6)' }}>{f.name}</Checkbox>
              ))}
            </Checkbox.Group>
          </Form.Item>
        </Form>
      </Modal>
      </ConfigProvider>

      <ReportUserModal
        target={reportTarget}
        onSubmit={(id, reason, detail) => onReportUser(id, reason, detail)}
        onClose={() => setReportTarget(null)}
      />
    </>
  );
}
