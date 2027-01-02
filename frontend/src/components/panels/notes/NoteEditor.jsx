import React, { useState, useEffect, useRef } from 'react';
import { Switch } from 'antd';
import { sanitizeNoteHtml } from '../../RichText.jsx';
import EditorSurface from './EditorSurface.jsx';
import { countCodePoints, approxWords, noteLimitState, isNoteSaveBlocked } from './noteFormat.js';

// ── Note editor (Apple Notes style) ──────────────────────────────────────────
export default function NoteEditor({ note, noteId, user, currentGroupId, books, chapterCount, verseCount, noteCharLimit = null, isSubscribed = null, onSave, onBack }) {
  const [titleVal,   setTitleVal]   = useState(note?.title || '');
  const [isPublic,   setIsPublic]   = useState(noteId ? (note?.public || false) : false);
  const [verseList,  setVerseList]  = useState(() => {
    if (!note?.verses) return [];
    return note.verses
      .filter(v => Array.isArray(v) && v.length >= 3 && v[0])
      .map(([b, c, v]) => ({ book: b, chapter: c, verse: v }));
  });
  // Live length of the body exactly as it will be sent (innerHTML), counted in
  // code points to match the server. origCount is the stored length, used for
  // the shrink-only grandfather rule. The counter is UX only; the server is
  // authoritative.
  const origCount = useRef(countCodePoints(note?.text || '')).current;
  const [charCount, setCharCount] = useState(origCount);
  const [wordCount, setWordCount] = useState(() => approxWords(note?.text || ''));

  const titleRef     = useRef(null);
  const bodyRef      = useRef(null);

  // Sanitized through sanitizeNoteHtml() — note.text can contain
  // attacker-influenceable HTML (e.g. group-shared notes, AI-summarized
  // content), so it must never be assigned to innerHTML raw.
  useEffect(() => {
    if (bodyRef.current) bodyRef.current.innerHTML = sanitizeNoteHtml(note?.text || '');
  }, []);

  useEffect(() => { titleRef.current?.focus(); }, []);

  const updateCounts = () => {
    const html = bodyRef.current?.innerHTML || '';
    setCharCount(countCodePoints(html));
    setWordCount(approxWords(html));
  };

  const limitState = noteLimitState(charCount, noteCharLimit);
  const saveBlocked = isNoteSaveBlocked(charCount, noteCharLimit, origCount, !!noteId);
  // Announce only when the state changes, not on every keystroke.
  const announce = limitState === 'over'
    ? (saveBlocked ? 'Note is over the character limit. Saving is disabled until you shorten it.' : 'Note is over the character limit. You can save only if you shorten it.')
    : limitState === 'warn' ? 'Approaching the character limit.' : '';

  const addVerse    = (book, chapter, verse) => setVerseList(p => [...p, { book, chapter, verse }]);
  const removeVerse = (i) => setVerseList(p => p.filter((_, j) => j !== i));

  const handleSave = async () => {
    if (saveBlocked) return;
    const ok = await onSave({
      user:     user.user_id,
      // Group attachment is now its own decision, independent of the
      // edit-permission toggle below: a note opened in a group context
      // always gets tagged into that group. `public` no longer has any say
      // in *whether* the note is shared -- only in whether other group
      // members may edit it once it's there.
      group_id: currentGroupId || '',
      replies:  note?.replies || [],
      title:    titleVal.trim() || 'Untitled',
      text:     bodyRef.current?.innerHTML || '',
      public:   isPublic,
      verses:   verseList.map(v => [v.book, v.chapter, v.verse]),
    }, noteId || null);
    if (ok) onBack();
  };

  return (
    <EditorSurface
      header={(
        <div className="note-editor-header">
          <button className="note-editor-action-btn note-editor-cancel" onClick={onBack}>Cancel</button>
          <div style={{ display: 'flex', alignItems: 'center', gap: '0.45rem', flex: 1, justifyContent: 'center' }}>
            {/* Edit-permission toggle only means anything once the note has a
                group -- a personal note (no currentGroupId) has no one else
                who could edit it, so the control is hidden rather than shown
                disabled. */}
            {currentGroupId && (
              <>
                <Switch size="small" checked={isPublic} onChange={setIsPublic}
                  style={{ background: isPublic ? 'rgba(255,198,26,0.8)' : undefined }} />
                <span style={{ fontSize: '0.72rem', color: 'rgba(242,242,242,0.55)', fontFamily: 'inherit' }}>Allow group to edit</span>
              </>
            )}
          </div>
          <button
            className="note-editor-action-btn note-editor-save"
            onClick={handleSave}
            disabled={saveBlocked}
            aria-disabled={saveBlocked}
            style={saveBlocked ? { opacity: 0.45, cursor: 'not-allowed' } : undefined}
          >Save</button>
        </div>
      )}
      verses={verseList}
      onAddVerse={addVerse}
      onRemoveVerse={removeVerse}
      books={books} chapterCount={chapterCount} verseCount={verseCount}
      title={titleVal} onTitleChange={e => setTitleVal(e.target.value)} titleRef={titleRef}
      bodyRef={bodyRef} onBodyInput={updateCounts}
      charCount={charCount} wordCount={wordCount} charLimit={noteCharLimit}
      overText={`${saveBlocked ? 'Shorten your note to save. Your text is kept.' : 'Saving is allowed only if you shorten it.'}${isSubscribed === false ? ' Upgrade for a higher limit.' : ''}`}
      announce={announce}
    />
  );
}
