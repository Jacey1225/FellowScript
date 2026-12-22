import React, { useEffect, useId, useRef, useState } from 'react';
import { Button, ConfigProvider, Dropdown, Input, Modal, message } from 'antd';
import { DeleteOutlined, EditOutlined, MoreOutlined } from '@ant-design/icons';
import { formTheme, formTokens } from '../lib/formTokens.js';
import {
  CHAT_ALREADY_DELETED_MESSAGE, CHAT_DELETE_FAILED_MESSAGE, CHAT_GONE_MESSAGE, CHAT_RENAME_FAILED_MESSAGE,
  CHAT_TITLE_COUNTER_FROM, CHAT_TITLE_MAX, chatDisplayTitle, chatTitleErrorMessage, normalizeChatTitle,
} from '../lib/agentChats.js';

// Rename and delete for one Ask AI chat, shared by the contacts list and the
// thread-header popover. Titles are only ever rendered as plain text.

const MODAL_WIDTH = 'min(400px, calc(100vw - 32px))';

export function AskAiChatMenu({ chat, open, onOpenChange, onRename, onDelete, buttonRef }) {
  const items = [
    { key: 'rename', icon: <EditOutlined />, label: 'Rename' },
    { key: 'delete', icon: <DeleteOutlined />, label: 'Delete', danger: true },
  ];
  const onClick = ({ key, domEvent }) => {
    domEvent.stopPropagation();
    onOpenChange?.(false);
    if (key === 'rename') onRename(chat);
    else onDelete(chat);
  };
  return (
    <Dropdown menu={{ items, onClick }} trigger={['click']} placement="bottomRight" overlayClassName="ai-menu"
      {...(open === undefined ? {} : { open, onOpenChange })}>
      <Button ref={buttonRef} type="text" icon={<MoreOutlined />} className="askai-chat-menu-btn"
        aria-label={`Options for ${chatDisplayTitle(chat)}`} aria-haspopup="menu"
        onClick={e => e.stopPropagation()}
        style={{ minWidth: 32, width: 32, height: 32, margin: '0 8px 0 0', flexShrink: 0, color: 'var(--ai-gold-light)' }} />
    </Dropdown>
  );
}

// Shared submit handling: one request at a time, errors keep the dialog open.
function useSubmit(onClose) {
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState(null);
  const busyRef = useRef(false);
  const mounted = useRef(true);
  useEffect(() => {
    mounted.current = true;
    return () => { mounted.current = false; };
  }, []);

  const submit = async (action, { notFound, failed }) => {
    if (busyRef.current) return;
    busyRef.current = true;
    setBusy(true);
    setError(null);
    let result;
    try { result = await action(); }
    catch { result = { ok: false, reason: 'error', message: failed }; }
    busyRef.current = false;
    if (!mounted.current) return;
    setBusy(false);
    if (result?.ok) { onClose('done'); return; }
    if (result?.reason === 'not_found') { message.info(notFound); onClose('gone'); return; }
    if (result?.reason !== 'busy') setError(result?.message || failed);
  };

  const cancel = () => { if (!busyRef.current) onClose('cancel'); };
  return { busy, error, setError, submit, cancel };
}

// onSubmit resolves { ok, reason, message }. onClose gets 'done' | 'gone' | 'cancel'.
export function RenameChatModal({ chat, onSubmit, onClose }) {
  const [value, setValue] = useState(chat.title || '');
  const [edited, setEdited] = useState(false);
  const { busy, error, setError, submit, cancel } = useSubmit(onClose);
  const inputRef = useRef(null);
  const id = useId();
  const errorId = `${id}-error`;
  const norm = normalizeChatTitle(value);
  const invalid = norm.empty || norm.tooLong;
  const shownError = error
    || (norm.tooLong ? chatTitleErrorMessage('title_too_long') : null)
    || (edited && norm.empty ? chatTitleErrorMessage('title_empty') : null);

  useEffect(() => {
    const t = setTimeout(() => inputRef.current?.focus({ cursor: 'all' }), 0);
    return () => clearTimeout(t);
  }, []);

  const save = () => {
    if (invalid) return;
    if (norm.title === (chat.title || '')) { onClose('done'); return; }
    submit(() => onSubmit(chat.id, norm.title), { notFound: CHAT_GONE_MESSAGE, failed: CHAT_RENAME_FAILED_MESSAGE });
  };

  return (
    <ConfigProvider theme={formTheme}>
      <Modal open centered destroyOnHidden width={MODAL_WIDTH} title="Rename chat" rootClassName="ai-modal"
        okText="Save" cancelText="Cancel" onOk={save} onCancel={cancel} focusTriggerAfterClose={false}
        okButtonProps={{ loading: busy, disabled: invalid }} cancelButtonProps={{ disabled: busy }}
        closable={!busy} keyboard={!busy} maskClosable={!busy}>
        <label htmlFor={id} style={{ display: 'block', marginBottom: 6 }}>Chat name</label>
        <Input id={id} ref={inputRef} value={value} placeholder="New chat" readOnly={busy}
          status={shownError ? 'error' : undefined}
          aria-invalid={shownError ? 'true' : 'false'} aria-describedby={shownError ? errorId : undefined}
          onChange={e => { setValue(e.target.value); setEdited(true); setError(null); }}
          onKeyDown={e => {
            if (e.key !== 'Enter' || e.nativeEvent.isComposing || e.keyCode === 229) return;
            e.preventDefault();
            save();
          }} />
        <div style={{ display: 'flex', gap: 8, marginTop: 6, minHeight: 20, fontSize: '0.78rem' }}>
          <div style={{ flex: 1 }}>
            {shownError && <div id={errorId} role="alert" style={{ color: formTokens.error }}>{shownError}</div>}
          </div>
          {norm.length >= CHAT_TITLE_COUNTER_FROM && (
            <span style={{ color: norm.tooLong ? formTokens.error : formTokens.textSecondary }}>
              {norm.length}/{CHAT_TITLE_MAX}
            </span>
          )}
        </div>
      </Modal>
    </ConfigProvider>
  );
}

export function DeleteChatModal({ chat, onSubmit, onClose }) {
  const { busy, error, submit, cancel } = useSubmit(onClose);
  const cancelRef = useRef(null);

  useEffect(() => {
    const t = setTimeout(() => cancelRef.current?.focus(), 0);
    return () => clearTimeout(t);
  }, []);

  const confirm = () => submit(() => onSubmit(chat.id),
    { notFound: CHAT_ALREADY_DELETED_MESSAGE, failed: CHAT_DELETE_FAILED_MESSAGE });

  return (
    <ConfigProvider theme={formTheme}>
      <Modal open centered destroyOnHidden width={MODAL_WIDTH} title="Delete this chat?" rootClassName="ai-modal"
        onCancel={cancel} focusTriggerAfterClose={false} closable={!busy} keyboard={!busy} maskClosable={!busy}
        footer={[
          <Button key="cancel" ref={cancelRef} onClick={cancel} disabled={busy}>Cancel</Button>,
          <Button key="delete" type="primary" danger loading={busy} onClick={confirm}>Delete</Button>,
        ]}>
        <p style={{ margin: 0, overflowWrap: 'anywhere' }}>
          &quot;{chatDisplayTitle(chat)}&quot; and all its messages will be permanently deleted. This can&apos;t be undone.
        </p>
        {error && <div role="alert" style={{ color: formTokens.error, marginTop: 8 }}>{error}</div>}
      </Modal>
    </ConfigProvider>
  );
}
