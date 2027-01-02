// Editor for a live group note, existing or brand new (design notes sections
// 2-7 and 10). The Yjs document in LiveNoteSession is the source of truth once
// synced: local edits are read from the DOM and diffed into it, remote edits
// re-render the DOM and put the caret back where it was in the text.
import React, { useEffect, useLayoutEffect, useRef, useState } from 'react';
import * as Y from 'yjs';
import { Switch } from 'antd';
import { DeleteOutlined, LoadingOutlined } from '@ant-design/icons';
import { sanitizeNoteHtml } from '../../RichText.jsx';
import EditorSurface from './EditorSurface.jsx';
import { AccessLost, Banner, ConfirmDialog, RecoveryCards, SaveStatus, useAnnouncement } from './NoteStates.jsx';
import { approxWords, countCodePoints } from './noteFormat.js';
import { LiveNoteSession } from '../../../lib/liveNote/session.js';
import {
  bodyRuns, getSelectionOffsets, htmlToRuns, plainText, readDom, renderRuns, runsEqual, runsToHtml,
  setSelectionOffsets, writeBody, writeTitle, writeVerses,
} from '../../../lib/liveNote/runs.js';
import { createNote, draftContent, emptyGroupBody, finalizeNote, holdNote, isEmptyContent, noteUrl } from '../../../lib/noteAutosave.js';
import { emitNoteEvent, getRecord, newClientKey, putRecord, removeLiveRecords, removeRecord } from '../../../lib/noteStore.js';
import { blockedFromBody, showUpgradePrompt } from '../../../lib/upgradePrompt.js';

const toTriples = (verses) => (verses || []).filter((v) => Array.isArray(v) && v.length >= 3 && v[0]);

// Insert `insert` runs over the [start, end) range of `runs`.
function spliceRuns(runs, start, end, insert) {
  const slice = (from, to) => {
    let pos = 0;
    return runs.map(([text, attrs]) => {
      const part = text.slice(Math.max(0, from - pos), Math.max(0, to - pos));
      pos += text.length;
      return [part, attrs];
    });
  };
  return [...slice(0, start), ...insert, ...slice(end, Infinity)].filter((r) => r[0]);
}

export default function LiveNoteEditor({
  note, noteId: existingId = null, draftKey = null, user, currentGroupId, books, chapterCount, verseCount,
  noteCharLimit = null, isSubscribed = null, onBack, onLiveOff,
}) {
  const userId = user.user_id;
  const isNew = !existingId;
  // A new note starts as a draft on this device; `draftKey` reopens one.
  const draft = useRef(null);
  if (isNew && !draft.current) {
    const stored = draftKey && getRecord('draft', userId, draftKey);
    const clientKey = stored?.clientKey || newClientKey();
    draft.current = stored || {
      key: `new-${clientKey}`, clientKey, groupId: currentGroupId, title: '', text: '', public: false, verses: [],
    };
  }

  const [noteId, setNoteId] = useState(existingId);
  const [, setTick] = useState(0);
  const [title, setTitle] = useState(isNew ? draft.current.title : note?.title === 'Untitled' ? '' : note?.title || '');
  const [verses, setVerses] = useState(() => toTriples(isNew ? draft.current.verses : note?.verses));
  const [body, setBody] = useState((isNew ? draft.current.text : note?.text) || '');
  const [localPublic, setLocalPublic] = useState(!!draft.current?.public);
  const [toggling, setToggling] = useState(false);
  const [toggleError, setToggleError] = useState('');
  const [createFailure, setCreateFailure] = useState(null); // { code, message }
  const [busy, setBusy] = useState(false);
  const [dialog, setDialog] = useState(null);
  const [lost, setLost] = useState(false);

  const titleRef = useRef(null);
  const bodyRef = useRef(null);
  const sessionRef = useRef(null);
  const undoRef = useRef(null);
  const boundRef = useRef(false); // the DOM and the document are in step
  const composing = useRef(false);
  const creating = useRef(null);
  const leftRef = useRef(false);
  const titleSelection = useRef(null);
  const live = useRef({});
  live.current = { title, verses, localPublic };

  const rerender = () => setTick((n) => n + 1);

  const show = (content) => {
    setTitle(content.title);
    setVerses(content.verses);
    setBody(runsToHtml(content.runs));
  };

  // ── Local edits ───────────────────────────────────────────────────────────

  const saveDraft = () => {
    const d = draft.current;
    if (!d || d.sent) return;
    Object.assign(d, {
      title: titleRef.current?.value || '', text: runsToHtml(readDom(bodyRef.current, { editor: true }).runs),
      verses: live.current.verses, public: live.current.localPublic,
    });
    if (isEmptyContent(d)) removeRecord('draft', userId, d.key);
    else putRecord('draft', userId, d.key, { ...d, refusal: d.refusal || null });
  };

  const transact = (fn) => {
    const session = sessionRef.current;
    if (session?.canEdit && boundRef.current) session.doc.transact(() => fn(session.doc), session);
  };

  // Create once the first character or verse is there (design 10.2).
  const ensureCreated = (nextVerses = live.current.verses) => {
    if (!isNew || sessionRef.current || creating.current) return creating.current;
    const d = draft.current;
    const typed = titleRef.current?.value || plainText(readDom(bodyRef.current, { editor: true }).runs).trim();
    if (!typed && !nextVerses.length) return null;
    creating.current = (async () => {
      let res;
      try {
        res = await createNote(userId, emptyGroupBody({ ...d, public: live.current.localPublic }));
      } catch {
        creating.current = null;
        setCreateFailure({ code: 'offline' });
        return null;
      }
      if (res.ok) {
        const { id } = await res.json();
        setCreateFailure(null);
        setNoteId(id);
        attach(id, true);
        return id;
      }
      creating.current = null;
      const detail = (await res.json().catch(() => null))?.detail;
      if (res.status === 403 && detail?.resource === 'note_chars') setCreateFailure({ code: 'cap' });
      else if (res.status === 403 && detail?.resource) setCreateFailure({ code: 'weekly', body: blockedFromBody(403, { detail }) });
      else if (res.status === 403) {
        // No longer in the group.
        putRecord('recovery', userId, d.key, { title: d.title, text: plainText(htmlToRuns(d.text)) });
        removeRecord('draft', userId, d.key);
        setLost(true);
      } else if (res.status === 422) setCreateFailure({ code: 'content', message: typeof detail === 'string' ? detail : '' });
      else setCreateFailure({ code: 'offline' });
      return null;
    })();
    return creating.current;
  };

  const syncBody = () => {
    const html = bodyRef.current?.innerHTML || '';
    const { runs } = readDom(bodyRef.current, { editor: true });
    setBody(runsToHtml(runs));
    if (boundRef.current) {
      if (!composing.current) {
        const caret = getSelectionOffsets(bodyRef.current)?.focus ?? null;
        transact((doc) => writeBody(doc.getText('body'), bodyRuns(doc), runs, caret));
      }
    } else if (isNew && html) {
      saveDraft();
      if (!composing.current) ensureCreated();
    }
  };

  const onTitle = (e) => {
    const value = e.target.value.replace(/[\r\n]+/g, ' ');
    setTitle(value);
    if (boundRef.current) {
      if (!composing.current) transact((doc) => writeTitle(doc.getText('title'), value, e.target.selectionStart));
    } else if (isNew) {
      saveDraft();
      if (!composing.current) ensureCreated();
    }
  };

  const changeVerses = (next) => {
    setVerses(next);
    live.current.verses = next;
    if (boundRef.current) transact((doc) => writeVerses(doc.getMap('verses'), next));
    else if (isNew) { saveDraft(); ensureCreated(next); }
  };

  // ── Remote edits ──────────────────────────────────────────────────────────

  const wrapRemote = (apply) => {
    const session = sessionRef.current;
    const root = bodyRef.current;
    const bound = boundRef.current;
    const doc = session.doc;
    let selection = null;
    const titleFocused = document.activeElement === titleRef.current;
    const ytext = () => session.doc.getText('body');
    const titleText = () => session.doc.getText('title');
    // assoc -1 sticks to the character before: someone else's insert exactly at
    // a collapsed caret goes after it, so two people's words don't interleave.
    const relative = (type, offset, assoc = 0) => Y.createRelativePositionFromTypeIndex(type, Math.min(offset, type.length), assoc);
    const absolute = (rel, fallback) => {
      const pos = session.doc === doc && rel && Y.createAbsolutePositionFromRelativePosition(rel, doc);
      return pos ? pos.index : fallback;
    };
    let titleMark = null;
    if (bound && root) {
      // Anything typed but not yet read must be in the document first.
      if (session.canEdit) syncBody();
      const offsets = getSelectionOffsets(root);
      if (offsets) {
        const assoc = offsets.anchor === offsets.focus ? -1 : 0;
        selection = { offsets, anchor: relative(ytext(), offsets.anchor, assoc), focus: relative(ytext(), offsets.focus, assoc) };
      }
      if (titleFocused) {
        const { selectionStart: a, selectionEnd: b } = titleRef.current;
        const assoc = a === b ? -1 : 0;
        titleMark = { a, b, ra: relative(titleText(), a, assoc), rb: relative(titleText(), b, assoc) };
      }
    }
    apply();
    if (!session.synced) return;
    const content = session.content();
    // Also the first sync, where `apply` has just added what was typed here.
    boundRef.current = true;
    if (!root) return;
    const firstSync = !bound;
    if (firstSync && !selection) {
      const offsets = getSelectionOffsets(root);
      if (offsets) selection = { offsets };
    }
    if (!runsEqual(readDom(root, { editor: true }).runs, content.runs)) {
      renderRuns(root, content.runs);
      if (selection) {
        setSelectionOffsets(root, {
          anchor: absolute(selection.anchor, selection.offsets.anchor),
          focus: absolute(selection.focus, selection.offsets.focus),
        });
      }
    }
    if (titleMark) titleSelection.current = [absolute(titleMark.ra, titleMark.a), absolute(titleMark.rb, titleMark.b)];
    show(content);
  };

  useLayoutEffect(() => {
    if (!titleSelection.current) return;
    titleRef.current?.setSelectionRange(...titleSelection.current);
    titleSelection.current = null;
  });

  // ── Session ───────────────────────────────────────────────────────────────

  const attach = (id, created) => {
    const d = draft.current;
    const session = new LiveNoteSession({
      userId,
      noteId: id,
      // What is on screen when the first sync arrives becomes ordinary edits.
      initial: created ? () => ({
        title: titleRef.current ? titleRef.current.value : d.title,
        runs: bodyRef.current ? readDom(bodyRef.current, { editor: true }).runs : draftContent(d)().runs,
        verses: live.current.verses,
      }) : null,
      onInitialApplied: () => { d.sent = true; removeRecord('draft', userId, d.key); },
    });
    sessionRef.current = session;
    let doc = null;
    const bindUndo = () => {
      if (doc === session.doc) return;
      doc = session.doc;
      undoRef.current?.destroy();
      undoRef.current = new Y.UndoManager([doc.getText('body'), doc.getText('title'), doc.getMap('verses')],
        { trackedOrigins: new Set([session]) });
    };
    session.view = {
      composing: () => composing.current,
      wrapRemote,
    };
    let reported = false;
    session.subscribe(() => {
      bindUndo();
      rerender();
      if (session.lost === 'access' && !reported) { reported = true; onLiveOff?.(); }
    });
    bindUndo();
    session.start();
  };

  const undo = (redo) => {
    const session = sessionRef.current;
    if (!session?.canEdit) return;
    const manager = undoRef.current;
    const offsets = getSelectionOffsets(bodyRef.current);
    const before = plainText(bodyRuns(session.doc)).length;
    if (redo) manager.redo(); else manager.undo();
    const content = session.content();
    renderRuns(bodyRef.current, content.runs);
    if (offsets) {
      const at = Math.max(0, offsets.focus + plainText(content.runs).length - before);
      setSelectionOffsets(bodyRef.current, { anchor: at, focus: at });
    }
    show(content);
  };

  // Replace the selection with runs (Enter, paste), through the same path.
  const insertRuns = (insert) => {
    const root = bodyRef.current;
    const offsets = getSelectionOffsets(root);
    const current = readDom(root, { editor: true });
    const start = offsets ? Math.min(offsets.anchor, offsets.focus) : current.length;
    const end = offsets ? Math.max(offsets.anchor, offsets.focus) : current.length;
    renderRuns(root, spliceRuns(current.runs, start, end, insert));
    const at = start + plainText(insert).length;
    setSelectionOffsets(root, { anchor: at, focus: at });
    syncBody();
  };

  const onKeyDown = (e) => {
    if (!(e.metaKey || e.ctrlKey) || e.altKey || !boundRef.current) return;
    const key = e.key.toLowerCase();
    if (key !== 'z' && key !== 'y') return;
    e.preventDefault();
    undo(key === 'y' || e.shiftKey);
  };

  const handlers = useRef({});
  handlers.current = { insertRuns, undo, syncBody };

  useEffect(() => {
    const root = bodyRef.current;
    if (root) root.innerHTML = sanitizeNoteHtml((isNew ? draft.current.text : note?.text) || '');
    const release = holdNote(existingId || draft.current?.key);
    if (!isNew) attach(existingId, false);
    else {
      titleRef.current?.focus();
      if (draftKey) ensureCreated();
    }

    // Native listener: React does not surface beforeinput's inputType.
    const beforeInput = (e) => {
      if (e.inputType === 'insertParagraph' || e.inputType === 'insertLineBreak') {
        e.preventDefault();
        handlers.current.insertRuns([['\n', {}]]);
      } else if (e.inputType === 'historyUndo' || e.inputType === 'historyRedo') {
        if (!boundRef.current) return;
        e.preventDefault();
        handlers.current.undo(e.inputType === 'historyRedo');
      } else if (e.inputType === 'insertFromDrop') {
        e.preventDefault();
      }
    };
    root?.addEventListener('beforeinput', beforeInput);
    // Retry a create that failed for lack of network.
    const online = () => ensureCreatedRef.current();
    window.addEventListener('online', online);
    const beforeUnload = (e) => {
      const s = sessionRef.current;
      if (s?.unacked && s.persistFailed) e.preventDefault();
    };
    window.addEventListener('beforeunload', beforeUnload);
    return () => {
      release();
      root?.removeEventListener('beforeinput', beforeInput);
      window.removeEventListener('online', online);
      window.removeEventListener('beforeunload', beforeUnload);
      undoRef.current?.destroy();
      const session = sessionRef.current;
      sessionRef.current = null;
      if (session) session.view = null;
      if (leftRef.current) return;
      // Closed without Done (panel closed, navigation).
      if (!session) return;
      session.flush().then((clean) => {
        session.close();
        if (!isNew) return;
        if (clean && session.synced) finalizeNote(userId, session.noteId);
        else putRecord('finalize', userId, session.noteId, { noteId: session.noteId });
      });
    };
  }, []);

  const ensureCreatedRef = useRef(null);
  ensureCreatedRef.current = ensureCreated;

  // ── Closing ───────────────────────────────────────────────────────────────

  const session = sessionRef.current;

  const leave = () => {
    leftRef.current = true;
    const s = sessionRef.current;
    const groupId = currentGroupId;
    if (s) {
      s.view = null;
      s.close();
      emitNoteEvent({ type: 'group-changed', groupId });
    }
    onBack();
  };

  const done = async () => {
    if (busy) return;
    setBusy(true);
    if (isNew && !sessionRef.current) {
      await ensureCreated();
      if (!sessionRef.current) {
        // Never created: nothing is shared, and an empty one leaves no trace.
        saveDraft();
        if (createFailure?.code === 'weekly' && createFailure.body) showUpgradePrompt(createFailure.body);
        setBusy(false);
        leave();
        return;
      }
    }
    const s = sessionRef.current;
    // Give a note that has only just been created time to take the typed text.
    for (let i = 0; i < 20 && s.initial && !s.lost; i += 1) await new Promise((r) => setTimeout(r, 100));
    const clean = (await s.flush()) && !s.initial;
    setBusy(false);
    if (s.blocked) { setDialog('blocked'); return; }
    if (!clean && !s.lost) { setDialog('unsynced'); return; }
    finishAndLeave(clean);
  };

  const finishAndLeave = (clean) => {
    const s = sessionRef.current;
    if (isNew && s) {
      if (s.initial) {
        // Never synced: keep the draft and let the background sender finish.
        saveDraft();
        putRecord('finalize', userId, s.noteId, { noteId: s.noteId });
      } else if (clean) finalizeNote(userId, s.noteId);
      else putRecord('finalize', userId, s.noteId, { noteId: s.noteId });
    }
    leave();
  };

  const discard = async () => {
    const id = sessionRef.current?.noteId;
    if (id) {
      try {
        const res = await fetch(noteUrl(userId, id), { method: 'DELETE' });
        if (!res.ok) { setDialog('discard-failed'); return; }
      } catch { setDialog('discard-failed'); return; }
      removeLiveRecords(userId, id);
      removeRecord('finalize', userId, id);
      sessionRef.current.dirty = false;
      sessionRef.current.inflight = null;
    }
    if (draft.current) removeRecord('draft', userId, draft.current.key);
    setDialog(null);
    leave();
  };

  // ── View ──────────────────────────────────────────────────────────────────

  let status = session ? session.status() : '';
  if (!session && createFailure) status = createFailure.code === 'offline' ? 'offline' : 'notsaved';
  else if (!session && creating.current) status = 'saving';
  // A note being created from what is on screen is "saving", not "connecting".
  if (session?.initial && ['connecting', 'saved'].includes(status)) status = 'saving';
  const announce = useAnnouncement(status);

  if (lost || session?.lost === 'access') {
    return <AccessLost userId={userId} noteId={session?.noteId || draft.current?.key} onClose={leave} />;
  }

  // New notes stay editable throughout; existing ones unlock on first sync.
  const synced = !!session?.synced;
  const readOnly = isNew ? (synced && session.mode !== 'edit') : !(synced && session.mode === 'edit');
  const owner = isNew || !!session?.owner;
  const isPublic = synced ? session.public : isNew ? localPublic : !!note?.public;
  const offline = !!session && !session.ready;
  const count = countCodePoints(body);
  const limit = session?.limit ?? noteCharLimit;
  const hasContent = !!(title || verses.length || approxWords(body));

  const setPublic = async (value) => {
    setToggleError('');
    if (!sessionRef.current) { setLocalPublic(value); live.current.localPublic = value; saveDraft(); return; }
    setToggling(true);
    try { await sessionRef.current.setPublic(value); }
    catch { setToggleError("Couldn't change who can edit. Try again."); }
    setToggling(false);
  };

  const banners = (
    <>
      {status === 'offline' && (
        <Banner>
          {!session ? "You're offline. Your group will see this note once you're back online."
            : !synced && !isNew ? 'You can read this note. Editing starts when you reconnect.'
              : session.unacked ? "You're offline. Changes are kept on this device and will sync when you reconnect."
                : "You're offline. This note may be out of date."}
        </Banner>
      )}
      {session?.blocked?.code === 'content' && <Banner>{session.blocked.message}</Banner>}
      {session?.lost === 'version' && <Banner>Reload FellowScript to keep editing this note. Your text is kept.</Banner>}
      <Banner>{session?.banner}</Banner>
      <Banner>{session?.notice}</Banner>
      <Banner>{toggleError}</Banner>
      {!session && createFailure?.code === 'weekly' && (
        <Banner>
          You&apos;ve reached this week&apos;s free note limit. Your group can&apos;t see this note yet. It is kept on this device.{' '}
          {createFailure.body && <button type="button" className="note-banner-btn" onClick={() => showUpgradePrompt(createFailure.body)}>See plans</button>}
        </Banner>
      )}
      {!session && createFailure?.code === 'content' && <Banner>{createFailure.message}</Banner>}
      {session?.noteId && <RecoveryCards userId={userId} noteId={session.noteId} />}
    </>
  );

  const header = (
    <div className="note-editor-header">
      <SaveStatus status={status} others={session?.others} />
      <div style={{ display: 'flex', alignItems: 'center', gap: '0.45rem', flex: 1, justifyContent: 'center' }}>
        {owner && (
          <>
            <Switch size="small" checked={isPublic} onChange={setPublic} loading={toggling}
              disabled={toggling || (synced && offline)} aria-label="Allow group to edit"
              title={synced && offline ? 'Needs a connection' : undefined}
              style={{ background: isPublic ? 'rgba(255,198,26,0.8)' : undefined }} />
            <span style={{ fontSize: '0.72rem', color: 'rgba(242,242,242,0.55)' }}>Allow group to edit</span>
          </>
        )}
      </div>
      {isNew && hasContent && (
        <button className="note-editor-action-btn note-editor-cancel" aria-label="Discard note" title={session && offline ? 'Needs a connection' : 'Discard note'}
          disabled={!!session && offline} onClick={() => setDialog('discard')}>
          <DeleteOutlined />
        </button>
      )}
      <button className="note-editor-action-btn note-editor-save" onClick={done} disabled={busy}>
        {busy && <LoadingOutlined />} Done
      </button>
    </div>
  );

  const modalCancel = (action) => (e) => {
    if (e?.target?.closest?.('.ant-modal-footer')) action();
    else setDialog(null);
  };

  return (
    <>
      <EditorSurface
        header={header}
        banners={banners}
        verses={verses.map(([book, chapter, verse]) => ({ book, chapter, verse }))}
        onAddVerse={(book, chapter, verse) => {
          if (!verses.some((v) => v.join('|') === `${book}|${chapter}|${verse}`)) changeVerses([...verses, [book, chapter, verse]]);
        }}
        onRemoveVerse={(i) => changeVerses(verses.filter((_, j) => j !== i))}
        books={books} chapterCount={chapterCount} verseCount={verseCount}
        title={title} onTitleChange={onTitle} titleRef={titleRef}
        titleProps={{
          onKeyDown,
          onCompositionStart: () => { composing.current = true; },
          onCompositionEnd: (e) => { composing.current = false; onTitle(e); sessionRef.current?.drain(); },
        }}
        bodyRef={bodyRef} onBodyInput={syncBody}
        bodyProps={{
          onKeyDown,
          style: { whiteSpace: 'pre-wrap' },
          onCompositionStart: () => { composing.current = true; },
          onCompositionEnd: () => { composing.current = false; syncBody(); sessionRef.current?.drain(); sessionRef.current?.sendSoon(); },
          onPaste: (e) => {
            e.preventDefault();
            const html = e.clipboardData?.getData('text/html');
            const text = e.clipboardData?.getData('text/plain') || '';
            insertRuns(html ? htmlToRuns(html.replace(/<!--[\s\S]*?-->/g, '').replace(/>\s*\n\s*</g, '><'))
              : [[text.replace(/\r\n?/g, '\n'), {}]]);
          },
          onDrop: (e) => e.preventDefault(),
        }}
        readOnly={readOnly}
        charCount={count} wordCount={approxWords(body)} charLimit={limit}
        overText={`Shorten your note to save. Your text is kept.${isSubscribed === false ? ' Upgrade for a higher limit.' : ''}`}
        announce={announce}
      />
      <ConfirmDialog open={dialog === 'unsynced'} title="Not synced yet"
        body="Your changes are kept on this device and will sync when you open this note online."
        okText="Close" cancelText="Keep editing"
        onOk={() => { setDialog(null); finishAndLeave(false); }} onCancel={() => setDialog(null)} />
      <ConfirmDialog open={dialog === 'blocked'} title="Changes not saved"
        body={session?.blocked?.message || 'Your note is over the character limit.'}
        okText="Keep editing" cancelText="Close"
        onOk={() => setDialog(null)} onCancel={modalCancel(() => { setDialog(null); finishAndLeave(false); })} />
      <ConfirmDialog open={dialog === 'discard'} danger
        title={noteId ? 'Delete this note?' : 'Discard this draft?'}
        body={!noteId ? 'It has not been shared yet.'
          : session?.others ? 'Someone else is here now. Deleting removes it for everyone.'
            : 'It will be removed for everyone in your group.'}
        okText={noteId ? 'Delete' : 'Discard'} cancelText="Keep"
        onOk={discard} onCancel={() => setDialog(null)} />
      <ConfirmDialog open={dialog === 'discard-failed'} title="Couldn't delete this note"
        body="Check your connection and try again." okText="OK" cancelText="Close"
        onOk={() => setDialog(null)} onCancel={() => setDialog(null)} />
    </>
  );
}
