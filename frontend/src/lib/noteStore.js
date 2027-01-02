// What the note editors keep on this device, always keyed by the signed-in
// user: unsent autosave drafts, unsent live-editing state, recovered text and
// pending "finalize" calls. Nothing here is ever read for another user.

const PREFIX = { draft: 'fs_note_draft', live: 'fs_note_live', recovery: 'fs_note_recovery', finalize: 'fs_note_finalize' };
const listeners = new Set();
const events = new Set();

const keyOf = (kind, userId, id) => `${PREFIX[kind]}:${userId}:${id}`;

const changed = () => listeners.forEach((cb) => cb());
export function subscribeStore(cb) { listeners.add(cb); return () => listeners.delete(cb); }

// Server-confirmed changes, so the notes lists can follow along.
export function subscribeNoteEvents(cb) { events.add(cb); return () => events.delete(cb); }
export function emitNoteEvent(event) { events.forEach((cb) => cb(event)); }

export function putRecord(kind, userId, id, value) {
  try {
    localStorage.setItem(keyOf(kind, userId, id), JSON.stringify(value));
  } catch {
    return false; // full or unavailable: the caller warns before unload
  }
  changed();
  return true;
}

export function getRecord(kind, userId, id) {
  try { return JSON.parse(localStorage.getItem(keyOf(kind, userId, id))); } catch { return null; }
}

export function removeRecord(kind, userId, id) {
  try {
    const key = keyOf(kind, userId, id);
    if (localStorage.getItem(key) === null) return;
    localStorage.removeItem(key);
  } catch { return; }
  changed();
}

export function listRecords(kind, userId) {
  const prefix = keyOf(kind, userId, '');
  const out = [];
  try {
    for (let i = 0; i < localStorage.length; i += 1) {
      const key = localStorage.key(i);
      if (!key?.startsWith(prefix)) continue;
      try { out.push([key.slice(prefix.length), JSON.parse(localStorage.getItem(key))]); } catch { /* skip */ }
    }
  } catch { /* storage unavailable */ }
  return out;
}

// Unsent live-editing state is stored once per editing session
// (`<noteId>:<clientId>`), so two tabs never overwrite each other's.
export function liveRecords(userId, noteId) {
  return listRecords('live', userId).filter(([id]) => id === noteId || id.startsWith(`${noteId}:`));
}

export function removeLiveRecords(userId, noteId) {
  liveRecords(userId, noteId).forEach(([id]) => removeRecord('live', userId, id));
}

const stoppers = new Set();
export function onStopAll(fn) { stoppers.add(fn); }

// Explicit sign-out: stop every sender and drop the copies of shared notes
// (protocol section 6). The user's own unsent personal drafts stay for their
// next sign-in. Account deletion removes everything.
export function clearOnSignOut(userId) {
  stoppers.forEach((fn) => fn());
  if (!userId) return;
  listRecords('live', userId).forEach(([id]) => removeRecord('live', userId, id));
}

export function clearAllNoteData(userId) {
  stoppers.forEach((fn) => fn());
  if (!userId) return;
  Object.keys(PREFIX).forEach((kind) => listRecords(kind, userId).forEach(([id]) => removeRecord(kind, userId, id)));
}

export function saveRecovery(userId, noteId, title, text) {
  if (!text) return;
  // Two tabs can each have text to set aside: keep both.
  const kept = getRecord('recovery', userId, noteId)?.text;
  if (kept?.includes(text)) return;
  if (kept && !text.includes(kept)) text = `${kept}\n${text}`;
  putRecord('recovery', userId, noteId, { title, text });
}

export const newClientKey = () => globalThis.crypto.randomUUID();
