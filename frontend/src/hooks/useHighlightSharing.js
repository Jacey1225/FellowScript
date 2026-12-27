import { useState, useEffect, useCallback } from 'react';
import { API } from '../config.js';

// "Share my highlights" (GET/PUT /notes/highlight-sharing/{user_id}). Only the
// server-confirmed value is ever shown. A 404 means the server predates the
// setting, so the UI hides it. The Account switch and the one-time prompt stay
// in step through this window event.
const CHANGED = 'fs-highlight-sharing';

export function useHighlightSharing(userId) {
  const [state, setState] = useState({ share: null, asked: true, supported: true, loadFailed: false });
  const [saving, setSaving] = useState(false);
  const [saveError, setSaveError] = useState(false);

  useEffect(() => {
    setState({ share: null, asked: true, supported: true, loadFailed: false });
    setSaveError(false);
    if (!userId) return undefined;
    let live = true;
    (async () => {
      try {
        const res = await fetch(`${API}/notes/highlight-sharing/${userId}`);
        if (res.status === 404) { if (live) setState(s => ({ ...s, supported: false })); return; }
        if (!res.ok) throw new Error(`status ${res.status}`);
        const body = await res.json();
        if (typeof body?.share_highlights !== 'boolean') throw new Error('unexpected response');
        if (live) setState({ share: body.share_highlights, asked: body.asked !== false, supported: true, loadFailed: false });
      } catch {
        if (live) setState(s => ({ ...s, loadFailed: true }));
      }
    })();
    const onChanged = (e) => {
      if (e.detail?.userId === userId) setState(s => ({ ...s, share: e.detail.share, asked: true }));
    };
    window.addEventListener(CHANGED, onChanged);
    return () => { live = false; window.removeEventListener(CHANGED, onChanged); };
  }, [userId]);

  const setShare = useCallback(async (share) => {
    if (!userId) return false;
    setSaving(true);
    setSaveError(false);
    try {
      const res = await fetch(`${API}/notes/highlight-sharing/${userId}`, {
        method: 'PUT',
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify({ share_highlights: share }),
      });
      if (!res.ok) throw new Error(`status ${res.status}`);
      window.dispatchEvent(new CustomEvent(CHANGED, { detail: { userId, share } }));
      return true;
    } catch {
      setSaveError(true);
      return false;
    } finally {
      setSaving(false);
    }
  }, [userId]);

  return { ...state, saving, saveError, setShare };
}
