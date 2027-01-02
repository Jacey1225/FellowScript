// The reader view of a group note, following live changes (design sections 4-5).
import React, { useEffect, useState } from 'react';
import NoteDetail from './NoteDetail.jsx';
import { AccessLost, Banner, RecoveryCards, SaveStatus, useAnnouncement } from './NoteStates.jsx';
import { LiveNoteSession } from '../../../lib/liveNote/session.js';
import { runsToHtml } from '../../../lib/liveNote/runs.js';
import { holdNote } from '../../../lib/noteAutosave.js';

export default function LiveNoteDetail({ userId, onLiveOff, ...props }) {
  const { noteId, note, onBack } = props;
  const [view, setView] = useState({ note, status: 'connecting', mode: null, others: 0 });

  useEffect(() => {
    const release = holdNote(noteId);
    const session = new LiveNoteSession({ userId, noteId });
    let shownAt = 0;
    let lostHandled = false;
    const update = () => {
      // At most about one text change a second.
      const due = Date.now() - shownAt >= 900;
      setView((previous) => {
        let shown = previous.note;
        if (session.synced && due) {
          const c = session.content();
          const next = { ...note, title: c.title || 'Untitled', text: runsToHtml(c.runs), verses: c.verses };
          if (next.title !== shown.title || next.text !== shown.text || JSON.stringify(next.verses) !== JSON.stringify(shown.verses)) {
            shown = next;
            shownAt = Date.now();
          }
        }
        return { note: shown, status: session.status(), mode: session.mode, others: session.others, lost: session.lost, banner: session.banner, notice: session.notice };
      });
      // The same close code means "not a member" and "feature turned off".
      if (session.lost === 'access' && !lostHandled) {
        lostHandled = true;
        onLiveOff?.();
      }
    };
    session.subscribe(update);
    session.start();
    return () => {
      release();
      session.flush().then(() => session.close());
    };
  }, [userId, noteId]);

  const announce = useAnnouncement(view.status);

  if (view.lost === 'access') return <AccessLost userId={userId} noteId={noteId} onClose={onBack} />;

  const stale = view.status === 'offline' ? 'Offline, may be out of date' : view.status === 'reconnecting' ? 'Reconnecting…' : '';
  return (
    <NoteDetail
      {...props}
      note={view.note}
      status={(
        <>
          {view.mode === 'view'
            ? <SaveStatus status="viewonly" others={view.others} />
            : <SaveStatus status={view.status === 'saved' ? '' : view.status} others={view.others} />}
          {stale && view.mode === 'view' && <span className="note-status">{stale}</span>}
          <div role="status" aria-live="polite" className="note-sr-only">{announce}</div>
          <Banner>{view.banner}</Banner>
          <Banner>{view.notice}</Banner>
          <RecoveryCards userId={userId} noteId={noteId} />
        </>
      )}
    />
  );
}
