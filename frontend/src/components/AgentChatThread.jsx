import React, { useState, useEffect, useLayoutEffect, useRef, useCallback } from 'react';
import { Input, Button, Typography, Spin, Divider } from 'antd';
import {
  SendOutlined, ArrowLeftOutlined, BookOutlined,
  EditOutlined, CloseOutlined, RobotOutlined, PlusOutlined, ArrowUpOutlined,
} from '@ant-design/icons';
import { AgentMessage } from './RichText.jsx';
import SourcesToggle, { normalizeSources } from './SourcesToggle.jsx';
import { validMarkerSet } from '../lib/askAiMarkers.js';
import { StarIcon, BookIcon, NoteIcon } from './askAiIcons.jsx';
import '../styles/askai-ember.css';
import AgentChatSwitcher from './AgentChatSwitcher.jsx';
import { CHAT_GONE_MESSAGE } from '../lib/agentChats.js';

const { Text } = Typography;

function agentLabel(agent) {
  if (agent?.name) return agent.name;
  if (!agent?.role || agent.role.startsWith('You are a spiritual')) return 'Spiritual Guide';
  const firstLine = agent.role.split('\n').find(l => l.trim());
  return (firstLine || '').slice(0, 26) || 'Agent';
}

function EmptyIcon() {
  return (
    <div style={{ width: 42, height: 42, borderRadius: '50%', background: 'rgba(255,198,26,0.07)', border: '1px solid rgba(255,255,255,0.108)', display: 'flex', alignItems: 'center', justifyContent: 'center' }}>
      <RobotOutlined style={{ color: 'rgba(255,198,26,0.4)', fontSize: '1.1rem' }} />
    </div>
  );
}


// ── Ask AI (Ember) pieces ─────────────────────────────────────────────────────

// One finished or streaming Ask AI reply: text with [n] marker pills, then the
// Sources button. Marker tap opens the list and highlights row n; tapping the
// same marker again, or anywhere else, clears the highlight.
function AskAiReply({ m, onNavigate }) {
  const [open, setOpen] = useState(false);
  const [active, setActive] = useState(null);
  const rootRef = useRef(null);
  const sources = normalizeSources(m.sources);
  const ready = m.streaming !== true;
  const valid = validMarkerSet(sources);

  useEffect(() => {
    if (active == null) return undefined;
    const away = (e) => { if (!e.target.closest?.('.ai-marker, .ai-source-row')) setActive(null); };
    document.addEventListener('mousedown', away);
    return () => document.removeEventListener('mousedown', away);
  }, [active]);

  const pick = (n) => {
    if (active === n) { setActive(null); return; }
    setActive(n);
    setOpen(true);
    // After the list renders, bring the row into view without moving content above it.
    setTimeout(() => rootRef.current?.querySelector(`[data-source-n="${n}"]`)?.scrollIntoView?.({ block: 'nearest' }), 0);
  };

  return (
    <div className="ai-reply" ref={rootRef}>
      <div className="ai-reply-label"><span className="ai-avatar ai-avatar--28"><StarIcon /></span>Ask AI</div>
      <AgentMessage text={m.text} isMine={false} onNavigate={onNavigate} ember
        markers={{ valid, ready, active, onPick: pick }} />
      {ready && (
        <SourcesToggle sources={m.sources} open={open} onOpenChange={(o) => { setOpen(o); if (!o) setActive(null); }}
          highlight={active} />
      )}
      {m.timestamp && (
        <div className="ai-meta">{new Date(m.timestamp).toLocaleTimeString([], { hour: '2-digit', minute: '2-digit' })}</div>
      )}
    </div>
  );
}

function EmberBanner({ error, children, action, onAction, onDismiss }) {
  return (
    <div role="status" aria-live="polite" className={`ai-banner${error ? ' ai-banner--error' : ''}`}>
      <span className="ai-banner-text">{children}</span>
      {action && <button type="button" className="ai-banner-action" onClick={onAction}>{action}</button>}
      {onDismiss && <button type="button" aria-label="Dismiss" className="ai-banner-x" onClick={onDismiss}><CloseOutlined /></button>}
    </div>
  );
}

// ── Agent chat thread ─────────────────────────────────────────────────────────

// chatUi: optional multi-chat bundle (flag `agent_chats`). Absent = legacy UI, unchanged.
export default function AgentChatThread({ chatUi, agent, messages, user, onBack, onSend, agentThinking, curBook, curChapter, curVerse, allNotes, onNavigateVerse }) {
  const [text,           setText]           = useState('');
  const [context,        setContext]        = useState([]);
  const [notePickerOpen, setNotePickerOpen] = useState(false);
  const endRef        = useRef(null);
  const notePickerRef = useRef(null);

  const scrollerRef    = useRef(null);
  const nearBottomRef  = useRef(true);
  const prevSigRef     = useRef(null);
  const prevFirstRef   = useRef(null);

  const handleScroll = useCallback((e) => {
    const sc = e.currentTarget;
    nearBottomRef.current = sc.scrollHeight - sc.scrollTop - sc.clientHeight < 80;
  }, []);

  // Task 20261206-chat-scrollback-jumps: this used to scroll to the end on every
  // `messages` identity change (history refresh, cache restore, any reply),
  // yanking a reader away from older messages. Now it scrolls only when the
  // thread opens or switches chat, the user sent the newest message, or the
  // user is already near the bottom. A refresh with the same content is a no-op.
  useLayoutEffect(() => {
    const last = messages[messages.length - 1];
    const first = messages[0];
    const sig = last ? `${messages.length}|${last.timestamp ?? ''}|${last.text ?? ''}` : null;
    const firstSig = first ? `${first.timestamp ?? ''}|${first.text ?? ''}` : null;
    const prevSig = prevSigRef.current;
    const opened = prevSig === null || prevFirstRef.current !== firstSig;
    prevSigRef.current = sig;
    prevFirstRef.current = firstSig;
    if (sig === null || sig === prevSig) return;
    if (opened || nearBottomRef.current || last.mine) {
      nearBottomRef.current = true;
      endRef.current?.scrollIntoView?.({ behavior: opened ? 'auto' : 'smooth', block: 'end' });
    }
  }, [messages]);

  useEffect(() => {
    const hide = e => { if (notePickerRef.current && !notePickerRef.current.contains(e.target)) setNotePickerOpen(false); };
    document.addEventListener('mousedown', hide);
    return () => document.removeEventListener('mousedown', hide);
  }, []);

  const addVerseContext = () => {
    if (!curBook) return;
    const ref = curVerse ? `${curBook} ${curChapter}:${curVerse}` : `${curBook} ${curChapter}`;
    setContext(prev => prev.includes(ref) ? prev : [...prev, ref]);
  };

  const addNoteContext = (note) => {
    const stripped = (note.text || '').replace(/<[^>]+>/g, '').slice(0, 120);
    const ref = `"${note.title || 'Note'}" — ${stripped}${stripped.length >= 120 ? '…' : ''}`;
    setContext(prev => [...prev, ref]);
    setNotePickerOpen(false);
  };

  // A send the server rejected comes back to an empty composer (never resent).
  const draft = chatUi?.restoredDraft;
  useEffect(() => {
    if (!draft) return;
    setText(prev => prev || draft.text);
    chatUi.onDraftRestored?.();
  }, [draft?.id]);

  const emptyChats = !!chatUi?.chatEmpty;
  const sendBlocked = !!chatUi?.sendBlocked;
  const notice = chatUi && (chatUi.createChatError || chatUi.chatNotice || chatUi.historyError);
  const refreshFailed = sendBlocked && !!chatUi?.chatsError;

  const handleSend = () => {
    if (!text.trim() || sendBlocked) return;
    const fullContent = context.length
      ? `${text.trim()}\n\n[Context: ${context.join('; ')}]`
      : text.trim();
    // Nothing was sent (no open socket or chat): keep what was typed.
    if (onSend(fullContent) === false) return;
    setText('');
    setContext([]);
  };


  if (chatUi?.askAi) {
    const verseCtx = context.find(c => !c.startsWith('"'));
    const noteCtx = context.filter(c => c.startsWith('"'));
    const toggleVerse = () => {
      if (verseCtx) setContext(prev => prev.filter(c => c !== verseCtx));
      else addVerseContext();
    };
    const sendDisabled = !text.trim() || agentThinking || sendBlocked;
    const onKey = (e) => {
      if (e.key === 'Enter' && !e.shiftKey && !e.nativeEvent?.isComposing) { e.preventDefault(); handleSend(); }
    };
    return (
      <div className="ai-panel">
        <div className="ai-header">
          <span className="ai-avatar ai-avatar--32"><StarIcon /></span>
          <span className="ai-header-title">{agentLabel(agent)}</span>
          <AgentChatSwitcher chatUi={chatUi} agentName={agentLabel(agent)} />
          <button type="button" className="ai-ring" aria-label="Close Ask AI" onClick={onBack}><CloseOutlined /></button>
        </div>

        {notice && (
          <EmberBanner error={!chatUi.chatNotice} onDismiss={chatUi.onClearChatErrors}
            action={chatUi.historyError && !chatUi.createChatError && !chatUi.chatNotice && chatUi.historyError !== CHAT_GONE_MESSAGE ? 'Try again' : null}
            onAction={chatUi.onRetryHistory}>{notice}</EmberBanner>
        )}
        {refreshFailed && (
          <EmberBanner action="Try again" onAction={() => chatUi.onRefreshChats()}>Couldn&apos;t refresh. Showing saved chats.</EmberBanner>
        )}

        {emptyChats ? (
          <div className="ai-scroller">
            <div className="ai-empty">
              <span className="ai-avatar ai-avatar--hero"><StarIcon /></span>
              <h3>No AI chats yet.</h3>
              <p>Start one and it will show up here.</p>
              <button type="button" className="ai-btn ai-btn--primary ai-btn--tall" onClick={() => chatUi.onCreateChat()} disabled={chatUi.creatingChat}>
                <PlusOutlined />Start a chat
              </button>
            </div>
          </div>
        ) : (<>
          <div data-agent-scroller ref={scrollerRef} onScroll={handleScroll} className="ai-scroller">
            <div className="ai-column">
              {chatUi.historyLoading && messages.length === 0 && (
                <div role="status" aria-label="Loading chat" style={{ textAlign: 'center', padding: '2rem' }}><Spin size="small" /></div>
              )}
              {messages.length === 0 && !agentThinking && !(chatUi.historyLoading || chatUi.historyError) && (
                <div className="ai-empty">
                  <span className="ai-avatar ai-avatar--hero"><StarIcon /></span>
                  <h3>Ask about Scripture</h3>
                  <p>Ask AI is ready. Ask anything.</p>
                </div>
              )}
              {messages.map((m, i) => (m.mine ? (
                <div key={i} className="ai-user"><AgentMessage text={m.text} isMine onNavigate={onNavigateVerse} /></div>
              ) : (
                <AskAiReply key={i} m={m} onNavigate={onNavigateVerse} />
              )))}
              {agentThinking && (
                <div className="ai-thinking" role="status">
                  <span className="ai-avatar ai-avatar--32"><StarIcon /></span>Thinking
                  <span className="ai-dots" aria-hidden="true"><i /><i /><i /></span>
                </div>
              )}
              <div ref={endRef} />
            </div>
          </div>

          {notePickerOpen && (
            <div ref={notePickerRef} className="ai-note-picker">
              <div className="ai-note-head">Select a note</div>
              {!(allNotes || []).length
                ? <div className="ai-note-item" style={{ cursor: 'default' }}>No notes saved yet.</div>
                : (allNotes || []).slice(0, 12).map((note, i) => (
                    <button type="button" key={note.id || i} className="ai-note-item" onClick={() => addNoteContext(note)}>
                      {note.title || 'Untitled note'}
                    </button>
                  ))}
            </div>
          )}

          <div className="ai-composer">
            <div className="ai-composer-card">
              <textarea className="ai-composer-input" rows={1} value={text} placeholder="Ask about Scripture…"
                aria-label="Message Ask AI"
                onChange={e => setText(e.target.value)} onKeyDown={onKey}
                style={{ maxHeight: 96 }} />
              <div className="ai-composer-row">
                <button type="button" className={`ai-chipbtn${verseCtx ? ' ai-chipbtn--on' : ''}`} onClick={toggleVerse}
                  disabled={!curBook && !verseCtx} aria-pressed={!!verseCtx}>
                  <BookIcon />{verseCtx ? `Verse · ${verseCtx}` : 'Verse'}
                </button>
                <button type="button" className="ai-chipbtn" onClick={() => setNotePickerOpen(v => !v)}>
                  <NoteIcon />Notes
                </button>
                {noteCtx.map((c, i) => (
                  <span key={i} className="ai-ctx"><span>{c}</span>
                    <button type="button" aria-label="Remove note" onClick={() => setContext(prev => prev.filter(x => x !== c))}><CloseOutlined /></button>
                  </span>
                ))}
              </div>
              <button type="button" className="ai-send" aria-label="Send" onClick={handleSend} disabled={sendDisabled}><ArrowUpOutlined /></button>
            </div>
          </div>
        </>)}
      </div>
    );
  }

  return (
    <div style={{ display: 'flex', flexDirection: 'column', height: '100%', overflow: 'hidden', position: 'relative' }}>
      {/* Header */}
      <div style={{ display: 'flex', alignItems: 'center', gap: '0.6rem', padding: '0.8rem 1rem', borderBottom: '1px solid rgba(255,255,255,0.09)', flexShrink: 0 }}>
        <Button type="text" icon={<ArrowLeftOutlined />} onClick={onBack} style={{ color: 'rgba(255,198,26,0.65)', padding: '0 4px' }} />
        <div style={{ width: 26, height: 26, borderRadius: '50%', background: 'rgba(255,198,26,0.12)', border: '1px solid rgba(255,255,255,0.15)', display: 'flex', alignItems: 'center', justifyContent: 'center', flexShrink: 0 }}>
          <RobotOutlined style={{ color: 'var(--gold)', fontSize: '0.78rem' }} />
        </div>
        <Text strong style={{ fontFamily: 'inherit', fontSize: '0.88rem', color: 'var(--parchment)', flex: 1 }}>
          {agentLabel(agent)}
        </Text>
        {chatUi && <AgentChatSwitcher chatUi={chatUi} agentName={agentLabel(agent)} />}
      </div>

      {notice && (
        <div role="status" aria-live="polite" style={{ display: 'flex', alignItems: 'center', gap: '0.5rem', padding: '0.35rem 1rem', fontSize: '0.72rem', fontFamily: 'inherit', color: 'rgba(242,242,242,0.75)', background: 'rgba(255,198,26,0.06)', borderBottom: '1px solid rgba(255,255,255,0.06)', flexShrink: 0 }}>
          <span style={{ flex: 1 }}>{notice}</span>
          {chatUi.historyError && !chatUi.createChatError && !chatUi.chatNotice && chatUi.historyError !== CHAT_GONE_MESSAGE && (
            <Button size="small" type="text" onClick={chatUi.onRetryHistory} style={{ color: 'rgba(255,198,26,0.8)' }}>Try again</Button>
          )}
          <CloseOutlined aria-label="Dismiss" role="button" tabIndex={0} onClick={chatUi.onClearChatErrors}
            onKeyDown={e => { if (e.key === 'Enter') chatUi.onClearChatErrors(); }}
            style={{ cursor: 'pointer', fontSize: '0.6rem' }} />
        </div>
      )}

      {refreshFailed && (
        <div role="status" aria-live="polite" style={{ display: 'flex', alignItems: 'center', gap: '0.5rem', padding: '0.35rem 1rem', fontSize: '0.72rem', fontFamily: 'inherit', color: 'rgba(242,242,242,0.75)', borderBottom: '1px solid rgba(255,255,255,0.06)', flexShrink: 0 }}>
          <span style={{ flex: 1 }}>Couldn&apos;t refresh. Showing saved chats.</span>
          <Button size="small" type="text" onClick={() => chatUi.onRefreshChats()} style={{ color: 'rgba(255,198,26,0.8)' }}>Try again</Button>
        </div>
      )}

      {emptyChats && (
        <div style={{ flex: 1, overflowY: 'auto', display: 'flex', flexDirection: 'column', alignItems: 'center', justifyContent: 'center', gap: '0.7rem', padding: '1.2rem', textAlign: 'center' }}>
          <EmptyIcon />
          <Text style={{ fontSize: '0.75rem', color: 'rgba(242,242,242,0.6)', fontFamily: 'inherit' }}>No AI chats yet.</Text>
          <Button icon={<PlusOutlined />} onClick={() => chatUi.onCreateChat()} loading={chatUi.creatingChat} disabled={chatUi.creatingChat}
            style={{ minHeight: 44, background: 'linear-gradient(135deg, var(--gold-light), var(--gold) 60%, var(--gold-dim))', border: 'none', color: 'var(--ink)', fontFamily: "'Space Grotesk', sans-serif", fontWeight: 600, borderRadius: 999 }}>
            Start a chat
          </Button>
        </div>
      )}

      {!emptyChats && (<>
      {/* Messages */}
      <div data-agent-scroller ref={scrollerRef} onScroll={handleScroll} style={{ flex: 1, overflowY: 'auto', padding: '0.75rem 0.85rem', display: 'flex', flexDirection: 'column', gap: '0.45rem' }}>
        {chatUi?.historyLoading && messages.length === 0 && (
          <div role="status" aria-label="Loading chat" style={{ textAlign: 'center', padding: '2rem' }}><Spin size="small" /></div>
        )}
        {messages.length === 0 && !agentThinking && !(chatUi && (chatUi.historyLoading || chatUi.historyError)) && (
          <div style={{ textAlign: 'center', padding: '2.5rem 1rem', display: 'flex', flexDirection: 'column', alignItems: 'center', gap: '0.7rem' }}>
            <EmptyIcon />
            <Text style={{ fontSize: '0.72rem', color: 'rgba(242,242,242,0.22)', fontFamily: 'inherit', fontStyle: 'italic' }}>
              {chatUi?.askAi ? 'Ask AI is ready. Ask anything.' : chatUi ? `Ask ${agentLabel(agent)} anything` : 'Your spiritual guide is ready. Ask anything.'}
            </Text>
          </div>
        )}
        {messages.map((m, i) => (
          m.mine ? (
            <div key={i} className="msg-bubble sent">
              <AgentMessage text={m.text} isMine onNavigate={onNavigateVerse} />
              {m.timestamp && (
                <div className="msg-bubble-meta">
                  {new Date(m.timestamp).toLocaleTimeString([], { hour: '2-digit', minute: '2-digit' })}
                </div>
              )}
            </div>
          ) : (
            // The agent's reply floats directly on the chat background —
            // no bubble container — centered rather than left-aligned.
            <div key={i} className="agent-response">
              <AgentMessage text={m.text} isMine={false} onNavigate={onNavigateVerse} />
              <SourcesToggle sources={m.sources} />
              {m.timestamp && (
                <div className="agent-response-meta">
                  {new Date(m.timestamp).toLocaleTimeString([], { hour: '2-digit', minute: '2-digit' })}
                </div>
              )}
            </div>
          )
        ))}
        {agentThinking && (
          <div className="agent-response">
            <span style={{ display: 'inline-flex', alignItems: 'center', gap: '0.4rem' }}>
              <Spin size="small" />
              <span style={{ fontSize: '0.72rem', color: 'rgba(242,242,242,0.38)', fontStyle: 'italic' }}>Thinking…</span>
            </span>
          </div>
        )}
        <div ref={endRef} />
      </div>

      {/* Note picker dropdown */}
      {notePickerOpen && (
        <div ref={notePickerRef} style={{
          position: 'absolute', bottom: 100, left: 8, right: 8,
          background: 'rgba(10,7,2,0.98)', border: 'none',
          borderRadius: 8, maxHeight: 190, overflowY: 'auto', zIndex: 20, padding: '0.35rem',
        }}>
          <Text style={{ display: 'block', fontSize: '0.52rem', letterSpacing: '0.18em', textTransform: 'uppercase', color: 'rgba(255,198,26,0.4)', padding: '0.3rem 0.5rem 0.4rem' }}>
            Select a note
          </Text>
          {!(allNotes || []).length
            ? <Text style={{ fontSize: '0.7rem', color: 'rgba(242,242,242,0.3)', display: 'block', padding: '0.4rem 0.6rem' }}>No notes saved yet.</Text>
            : (allNotes || []).slice(0, 12).map((note, i) => (
                <div
                  key={note.id || i}
                  onClick={() => addNoteContext(note)}
                  style={{ padding: '0.4rem 0.6rem', cursor: 'pointer', borderRadius: 5, fontSize: '0.72rem', fontFamily: 'inherit', color: 'rgba(242,242,242,0.7)', transition: 'background 0.12s' }}
                  onMouseEnter={e => e.currentTarget.style.background = 'rgba(255,198,26,0.09)'}
                  onMouseLeave={e => e.currentTarget.style.background = 'transparent'}
                >
                  {note.title || 'Untitled note'}
                </div>
              ))
          }
        </div>
      )}

      {/* Context bar */}
      <div style={{ padding: '0.28rem 0.75rem', borderTop: '1px solid rgba(255,255,255,0.06)', background: 'rgba(255,198,26,0.035)', display: 'flex', flexWrap: 'wrap', gap: '0.3rem', alignItems: 'center', flexShrink: 0, minHeight: 32 }}>
        <Button size="small" type="text" icon={<BookOutlined style={{ fontSize: '0.66rem' }} />} onClick={addVerseContext} disabled={!curBook}
          style={{ fontSize: '0.6rem', color: 'rgba(255,198,26,0.65)', padding: '0 5px', height: 22 }}>
          Verse
        </Button>
        <Button size="small" type="text" icon={<EditOutlined style={{ fontSize: '0.66rem' }} />} onClick={() => setNotePickerOpen(v => !v)}
          style={{ fontSize: '0.6rem', color: 'rgba(255,198,26,0.65)', padding: '0 5px', height: 22 }}>
          Notes
        </Button>
        {context.length > 0 && <Divider type="vertical" style={{ borderColor: 'rgba(255,255,255,0.09)', margin: '0 1px', height: 12 }} />}
        {context.map((c, i) => (
          <span key={i} style={{ display: 'inline-flex', alignItems: 'center', gap: '0.2rem', padding: '0.1rem 0.38rem', background: 'rgba(255,198,26,0.1)', border: '1px solid rgba(255,255,255,0.132)', borderRadius: 3, fontSize: '0.58rem', color: 'rgba(242,242,242,0.75)', fontFamily: 'inherit', maxWidth: 130 }}>
            <span style={{ overflow: 'hidden', textOverflow: 'ellipsis', whiteSpace: 'nowrap', flex: 1 }}>{c}</span>
            <CloseOutlined style={{ fontSize: '0.5rem', cursor: 'pointer', color: 'rgba(255,198,26,0.6)', flexShrink: 0 }} onClick={() => setContext(prev => prev.filter(x => x !== c))} />
          </span>
        ))}
      </div>

      {/* Input */}
      <div style={{ display: 'flex', gap: '0.4rem', padding: '0.6rem 0.75rem', borderTop: '1px solid rgba(255,255,255,0.09)', flexShrink: 0, alignItems: 'flex-end' }}>
        <Input
          value={text}
          onChange={e => setText(e.target.value)}
          onPressEnter={e => { if (!e.shiftKey) { e.preventDefault(); handleSend(); } }}
          placeholder="Ask your spiritual guide…"
          style={{ flex: 1, borderRadius: 20, fontSize: '0.82rem' }}
        />
        <Button type="primary" shape="circle" icon={<SendOutlined />} onClick={handleSend} disabled={!text.trim() || agentThinking || sendBlocked} aria-label="Send" style={{ flexShrink: 0 }} />
      </div>
      </>)}
    </div>
  );
}
