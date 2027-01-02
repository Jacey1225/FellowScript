// Editor for a personal note that saves itself (design notes section 9).
// `manual` is the flag-off case with a draft left over: same screen, but
// nothing is sent until Save.
import React, { useEffect, useRef, useState } from 'react';
import { LoadingOutlined } from '@ant-design/icons';
import { sanitizeNoteHtml } from '../../RichText.jsx';
import NoteDetail from './NoteDetail.jsx';
import EditorSurface from './EditorSurface.jsx';
import { AccessLost, Banner, ConfirmDialog, RecoveryCards, SaveStatus, useAnnouncement } from './NoteStates.jsx';
import { approxWords, countCodePoints } from './noteFormat.js';
import { draftSaver, fetchNote, holdNote } from '../../../lib/noteAutosave.js';

const toChips = (verses) => (verses || [])
  .filter((v) => Array.isArray(v) && v.length >= 3 && v[0])
  .map(([book, chapter, verse]) => ({ book, chapter, verse }));

export default function AutosaveNoteEditor({
  note, noteId, draftKey = null, user, books, chapterCount, verseCount,
  noteCharLimit = null, isSubscribed = null, manual = false, onBack,
}) {
  const [saver] = useState(() => {
    const s = draftSaver(user.user_id, { key: draftKey, noteId, note });
    s.manual = manual;
    return s;
  });
  saver.limit = noteCharLimit;

  const [, setTick] = useState(0);
  const [title, setTitle] = useState(saver.draft.title || '');
  const [verses, setVerses] = useState(() => toChips(saver.draft.verses));
  const [body, setBody] = useState(saver.draft.text || '');
  const [busy, setBusy] = useState(false);
  const [dialog, setDialog] = useState(null);
  const [dismissed, setDismissed] = useState(false);
  const [viewOther, setViewOther] = useState(false);
  const titleRef = useRef(null);
  const bodyRef = useRef(null);
  const leftRef = useRef(false);

  const load = (d) => {
    setTitle(d.title || '');
    setVerses(toChips(d.verses));
    setBody(d.text || '');
    if (bodyRef.current) bodyRef.current.innerHTML = sanitizeNoteHtml(d.text || '');
  };

  useEffect(() => {
    load(saver.draft);
    titleRef.current?.focus();
    const release = holdNote(saver.draft.key);
    let copyTitle = saver.draft.title;
    const off = saver.subscribe(() => {
      // A conflict renamed the draft to "(copy)"; text and caret stay put.
      if (saver.conflict && saver.draft.title !== copyTitle) {
        copyTitle = saver.draft.title;
        setTitle(copyTitle);
        setDismissed(false);
      }
      setTick((n) => n + 1);
    });
    // A clean editor follows the server; a pending draft keeps its own text.
    const refresh = async () => {
      if (document.visibilityState === 'hidden' || !saver.draft.noteId || saver.pending || saver.inflight) return;
      const server = await fetchNote(user.user_id, saver.draft.noteId);
      if (!server || saver.pending || saver.inflight) return;
      if (server.gone) { saver.lose('deleted'); return; }
      if (server.revision === saver.draft.revision) return;
      Object.assign(saver.draft, {
        title: server.title, text: server.text, verses: server.verses, public: server.public,
        revision: server.revision, savedSize: countCodePoints(server.text || ''),
      });
      load(saver.draft);
    };
    refresh();
    document.addEventListener('visibilitychange', refresh);
    const beforeUnload = (e) => { if (saver.pending && saver.persistFailed) e.preventDefault(); };
    window.addEventListener('beforeunload', beforeUnload);
    const tick = setInterval(() => setTick((n) => n + 1), 500);
    return () => {
      off();
      release();
      clearInterval(tick);
      document.removeEventListener('visibilitychange', refresh);
      window.removeEventListener('beforeunload', beforeUnload);
      if (!leftRef.current && !manual) saver.flush();
    };
  }, []);

  const change = (fields) => saver.update(fields);
  const onTitle = (e) => { setTitle(e.target.value); change({ title: e.target.value }); };
  const onBody = () => {
    const html = bodyRef.current?.innerHTML || '';
    setBody(html);
    change({ text: html });
  };
  const setVerseChips = (next) => {
    setVerses(next);
    change({ verses: next.map((v) => [v.book, v.chapter, v.verse]) });
  };

  const leave = () => { leftRef.current = true; onBack(); };

  const done = async () => {
    if (busy) return;
    if (saver.refusal?.code === 'weekly') saver.showUpgrade();
    setBusy(true);
    const clean = await saver.flush();
    setBusy(false);
    if (!clean && saver.refusal) { setDialog(saver.refusal); return; }
    if (!clean && manual) return;
    leave();
  };

  const status = saver.status();
  const announce = useAnnouncement(status);

  if (saver.lost && saver.lost !== 'ended') {
    return (
      <AccessLost userId={user.user_id} noteId={saver.draft.noteId || saver.draft.key} onClose={leave}
        heading={saver.lost === 'deleted' ? 'This note was deleted on another device.' : undefined} />
    );
  }
  if (viewOther && saver.conflict) {
    return <NoteDetail note={saver.conflict.note} noteId={saver.conflict.noteId} onBack={() => setViewOther(false)} />;
  }

  const count = countCodePoints(body);
  const refusal = saver.refusal;
  // A half-typed word must not flash the filter's message.
  const showContent = refusal?.code === 'content' && Date.now() - saver.changedAt >= 3000;
  const banner = (
    <>
      {saver.conflict && !dismissed && (
        <Banner>
          This note changed on another device. Your version is saved as a copy.{' '}
          <button type="button" className="note-banner-btn" onClick={() => setViewOther(true)}>View other version</button>
          <button type="button" className="note-banner-btn" onClick={() => setDismissed(true)}>Dismiss</button>
        </Banner>
      )}
      {status === 'offline' && <Banner>You&apos;re offline. Changes are kept on this device and will save when you reconnect.</Banner>}
      {showContent && <Banner>{refusal.message}</Banner>}
      {refusal?.code === 'weekly' && (
        <Banner>
          You&apos;ve reached this week&apos;s free note limit. This draft is kept on your device.{' '}
          <button type="button" className="note-banner-btn" onClick={() => saver.showUpgrade()}>See plans</button>
        </Banner>
      )}
      <RecoveryCards userId={user.user_id} noteId={saver.draft.noteId || saver.draft.key} />
    </>
  );

  return (
    <>
      <EditorSurface
        header={(
          <div className="note-editor-header">
            {manual
              ? <button className="note-editor-action-btn note-editor-cancel" onClick={() => { saver.discard(); leave(); }}>Cancel</button>
              : <SaveStatus status={status} />}
            <div style={{ flex: 1 }} />
            <button className="note-editor-action-btn note-editor-save" onClick={done} disabled={busy}>
              {busy && <LoadingOutlined />} {manual ? 'Save' : 'Done'}
            </button>
          </div>
        )}
        banners={banner}
        verses={verses}
        onAddVerse={(book, chapter, verse) => setVerseChips([...verses, { book, chapter, verse }])}
        onRemoveVerse={(i) => setVerseChips(verses.filter((_, j) => j !== i))}
        books={books} chapterCount={chapterCount} verseCount={verseCount}
        title={title} onTitleChange={onTitle} titleRef={titleRef}
        bodyRef={bodyRef} onBodyInput={onBody}
        charCount={count} wordCount={approxWords(body)} charLimit={noteCharLimit}
        overText={`Shorten your note to save. Your text is kept.${isSubscribed === false ? ' Upgrade for a higher limit.' : ''}`}
        announce={announce}
      />
      <ConfirmDialog
        open={!!dialog}
        title="Changes not saved"
        body={dialog?.code === 'cap' ? 'Your note is over the character limit.'
          : dialog?.code === 'weekly' ? "You've reached this week's free note limit." : dialog?.message}
        okText="Keep editing" cancelText="Close"
        onOk={() => setDialog(null)}
        onCancel={(e) => { if (e?.target?.closest?.('.ant-modal-footer')) leave(); else setDialog(null); }}
      />
    </>
  );
}
