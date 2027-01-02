// Save/connection status, banners, recovery card and access-lost screen shared
// by the autosave and live note views (design notes sections 3, 5, 9).
import React, { useEffect, useState } from 'react';
import { Button, Modal, message } from 'antd';
import {
  CheckCircleOutlined, DisconnectOutlined, ExclamationCircleOutlined, EyeOutlined,
  LoadingOutlined, LockOutlined, SyncOutlined, TeamOutlined,
} from '@ant-design/icons';
import { createNote } from '../../../lib/noteAutosave.js';
import { emitNoteEvent, getRecord, listRecords, newClientKey, removeRecord, subscribeStore } from '../../../lib/noteStore.js';
import { runsToHtml } from '../../../lib/liveNote/runs.js';

const STATUS = {
  connecting:   ['Connecting…', <LoadingOutlined />],
  saved:        ['Saved', <CheckCircleOutlined />],
  saving:       ['Saving…', <LoadingOutlined />],
  reconnecting: ['Reconnecting…', <SyncOutlined />, 'var(--gold)'],
  offline:      ['Offline', <DisconnectOutlined />, 'var(--gold)'],
  notsaved:     ['Not saved', <ExclamationCircleOutlined />, '#ff9c8f'],
  viewonly:     ['View only', <EyeOutlined />],
};

export function SaveStatus({ status, others = 0 }) {
  const [label, icon, color] = STATUS[status] || [];
  const showOthers = others > 0 && !['connecting', 'reconnecting', 'offline'].includes(status);
  return (
    <div className="note-status" style={color ? { color } : undefined}>
      {label && <span><span aria-hidden="true">{icon}</span> {label}</span>}
      {showOthers && (
        <span role="img" className="note-status-others" aria-label={`${others} ${others === 1 ? 'other' : 'others'} viewing`}>
          <TeamOutlined aria-hidden="true" /> {others}
        </span>
      )}
    </div>
  );
}

export function Banner({ children }) {
  return children ? <div className="note-banner">{children}</div> : null;
}

// Only the changes worth interrupting a screen reader for.
export function useAnnouncement(status) {
  const [text, setText] = useState('');
  const [previous, setPrevious] = useState(status);
  useEffect(() => {
    if (status === previous) return;
    setPrevious(status);
    if (['offline', 'notsaved', 'viewonly'].includes(status)) setText(STATUS[status][0]);
    else if (status === 'saved' && ['offline', 'reconnecting', 'notsaved'].includes(previous)) setText('Saved');
    else if (status === 'saved' && previous === 'viewonly') setText('Editing restored');
  }, [status, previous]);
  return text;
}

export function ConfirmDialog({ open, title, body, okText, cancelText, onOk, onCancel, danger = false }) {
  return (
    <Modal open={open} title={title} okText={okText} cancelText={cancelText} onOk={onOk} onCancel={onCancel}
      okButtonProps={{ danger }} centered width={340}>
      <p style={{ margin: 0 }}>{body}</p>
    </Modal>
  );
}

const escapeHtml = (text) => runsToHtml([[text, {}]]);

export function RecoveryCard({ userId, id, record }) {
  const [copied, setCopied] = useState(false);
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState('');

  const copy = async () => {
    try { await navigator.clipboard.writeText(record.text); setCopied(true); } catch { setError('Select the text and copy it.'); }
  };
  const save = async () => {
    setBusy(true);
    setError('');
    const body = {
      title: `${record.title || 'Untitled'} (recovered)`, text: escapeHtml(record.text),
      public: false, group_id: '', verses: [], client_key: record.clientKey || newClientKey(), announce_later: false,
    };
    try {
      const res = await createNote(userId, body);
      if (res.ok) {
        const { id: noteId } = await res.json();
        removeRecord('recovery', userId, id);
        emitNoteEvent({ type: 'saved', noteId, groupId: '', note: { ...body, revision: 0, created_at: new Date().toISOString() } });
        message.success('Saved to your notes.');
        return;
      }
      const detail = (await res.json().catch(() => null))?.detail;
      setError(typeof detail === 'string' ? detail : "Couldn't save it. Your text is still here.");
    } catch {
      setError("Couldn't save it. Your text is still here.");
    }
    setBusy(false);
  };
  const dismiss = () => {
    if (window.confirm('Discard your unsaved text?')) removeRecord('recovery', userId, id);
  };

  return (
    <div className="note-recovery" role="group" aria-label="Your unsaved text">
      <strong>Your unsaved text</strong>
      <div className="note-recovery-text" tabIndex={0}>{record.text}</div>
      {error && <span style={{ color: '#ff9c8f' }}>{error}</span>}
      <div style={{ display: 'flex', gap: '0.4rem', flexWrap: 'wrap' }}>
        <Button size="small" onClick={copy}>{copied ? 'Copied' : 'Copy'}</Button>
        <Button size="small" type="primary" loading={busy} onClick={save}>Save to my notes</Button>
        <Button size="small" type="text" onClick={dismiss}>Dismiss</Button>
      </div>
    </div>
  );
}

// Re-render whenever something kept on the device changes.
export function useStoreVersion() {
  const [version, setVersion] = useState(0);
  useEffect(() => subscribeStore(() => setVersion((v) => v + 1)), []);
  return version;
}

export function RecoveryCards({ userId, noteId = null }) {
  useStoreVersion();
  const records = noteId
    ? [[noteId, getRecord('recovery', userId, noteId)]].filter(([, r]) => r)
    : listRecords('recovery', userId);
  return records.map(([id, record]) => <RecoveryCard key={id} userId={userId} id={id} record={record} />);
}

export function AccessLost({ userId, noteId, onClose, heading = 'You no longer have access to this note.' }) {
  return (
    <div className="note-access-lost">
      <LockOutlined style={{ fontSize: 22 }} aria-hidden="true" />
      <h3 tabIndex={-1} ref={(el) => el?.focus()}>{heading}</h3>
      {noteId && <RecoveryCards userId={userId} noteId={noteId} />}
      <Button onClick={onClose}>Close</Button>
    </div>
  );
}
