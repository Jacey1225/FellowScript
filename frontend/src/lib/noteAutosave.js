// Autosave for personal notes (whole-note POST/PUT with a revision) and the
// life cycle of brand-new notes: create once with a client key, finalize when
// the creator leaves. Savers live outside React so a closed editor still
// finishes sending.
import { API } from '../config.js';
import { blockedFromBody, showUpgradePrompt } from './upgradePrompt.js';
import { markSessionEnded } from './sessionEnd.js';
import {
  emitNoteEvent, getRecord, listRecords, liveRecords, newClientKey, onStopAll, putRecord, removeRecord, saveRecovery,
} from './noteStore.js';
import { htmlToRuns, plainText } from './liveNote/runs.js';
import { LiveNoteSession } from './liveNote/session.js';
import { countCodePoints, isNoteSaveBlocked } from '../components/panels/notes/noteFormat.js';

export const noteUrl = (userId, noteId) => `${API}/notes/${userId}?note_id=${encodeURIComponent(noteId)}`;

export function isEmptyContent({ title, text, verses }) {
  const t = (title || '').trim();
  return (!t || t === 'Untitled') && !plainText(htmlToRuns(text)).trim() && !(verses || []).length;
}

const sameContent = (a, b) => (a.title || '') === (b.title || '') && (a.text || '') === (b.text || '')
  && JSON.stringify((a.verses || []).map((v) => v.map(String))) === JSON.stringify((b.verses || []).map((v) => v.map(String)));

// POST a new note; `body` must carry client_key so a retry cannot make two.
export async function createNote(userId, body) {
  return fetch(`${API}/notes/${userId}`, {
    method: 'POST',
    headers: { 'Content-Type': 'application/json' },
    body: JSON.stringify({ user: userId, replies: [], announce_later: true, ...body }),
  });
}

export async function fetchNote(userId, noteId) {
  try {
    const res = await fetch(`${API}/notes/${userId}/note/${noteId}`);
    if (!res.ok) return null;
    const body = await res.json();
    return body.error ? { gone: true } : body;
  } catch {
    return null;
  }
}

// Sent when the creator leaves. Kept on the device until the server answers.
export async function finalizeNote(userId, noteId) {
  putRecord('finalize', userId, noteId, { noteId });
  try {
    const res = await fetch(`${API}/notes/${userId}/note/${noteId}/finalize`, { method: 'POST', keepalive: true });
    if (!res.ok) return null;
    const { result } = await res.json();
    removeRecord('finalize', userId, noteId);
    if (result === 'deleted') emitNoteEvent({ type: 'deleted', noteId });
    return result;
  } catch {
    return null;
  }
}

const savers = new Map();
onStopAll(() => { savers.forEach((s) => s.stop()); savers.clear(); });

class DraftSaver {
  constructor(userId, draft) {
    this.userId = userId;
    this.draft = draft; // { key, noteId, clientKey, groupId, title, text, public, verses, revision, ... }
    this.pending = !!draft.unsent;
    this.changedAt = Date.now();
    this.dirtySince = null;
    this.inflight = null;
    this.failures = 0;
    this.refusal = draft.refusal || null;
    this.conflict = null;
    this.lost = null; // 'deleted' | 'access' | 'ended'
    this.limit = null;
    this.subscribed = null;
    this.manual = false; // flag off: send only when the user taps Save
    this.closing = false;
    this.stopped = false;
    this.persistFailed = false;
    this.listeners = new Set();
    this.timer = null;
    this.onOnline = () => { this.failures = 0; if (!this.manual) this.send(); };
    this.onHide = () => { if (!this.manual && (document.visibilityState === 'hidden')) this.send(true); };
    window.addEventListener('online', this.onOnline);
    window.addEventListener('pagehide', this.onHide);
    document.addEventListener('visibilitychange', this.onHide);
  }

  stop() {
    this.stopped = true;
    clearTimeout(this.timer);
    window.removeEventListener('online', this.onOnline);
    window.removeEventListener('pagehide', this.onHide);
    document.removeEventListener('visibilitychange', this.onHide);
  }

  subscribe(fn) { this.listeners.add(fn); return () => this.listeners.delete(fn); }
  emit() { this.listeners.forEach((fn) => fn()); }

  get saving() { return !!this.inflight; }

  status() {
    if (this.refusal) return 'notsaved';
    if (!this.pending && !this.inflight) return this.draft.noteId ? 'saved' : 'blank';
    if (navigator.onLine === false || this.failures >= 3) return 'offline';
    return 'saving';
  }

  fields() {
    const { title, text, verses } = this.draft;
    return { title: (title || '').trim() || 'Untitled', text: text || '', public: !!this.draft.public, verses: verses || [] };
  }

  persist() {
    this.persistFailed = !putRecord('draft', this.userId, this.draft.key,
      { ...this.draft, unsent: true, refusal: this.refusal });
  }

  update(fields) {
    Object.assign(this.draft, fields);
    this.changedAt = Date.now();
    this.dirtySince ||= Date.now();
    this.closing = false;
    if (!this.draft.noteId && !this.inflight && isEmptyContent(this.draft)) {
      this.pending = false;
      removeRecord('draft', this.userId, this.draft.key);
      clearTimeout(this.timer);
      this.emit();
      return;
    }
    this.pending = true;
    if (this.refusal && this.refusal.code !== 'weekly') this.refusal = null;
    this.persist();
    this.schedule();
    this.emit();
  }

  schedule(delay = null) {
    clearTimeout(this.timer);
    if (this.manual || this.stopped || this.lost) return;
    const big = (this.draft.text || '').length > 30000;
    const wait = delay ?? Math.min(big ? 5000 : 2000,
      Math.max(0, (this.dirtySince || Date.now()) + (big ? 30000 : 15000) - Date.now()));
    this.timer = setTimeout(() => this.send(), wait);
  }

  refuse(code, message) {
    this.refusal = { code, message, at: this.changedAt };
    this.persist();
    this.emit();
  }

  lose(reason) {
    this.lost = reason;
    clearTimeout(this.timer);
    if (reason !== 'ended') {
      saveRecovery(this.userId, this.draft.noteId || this.draft.key, this.draft.title,
        plainText(htmlToRuns(this.draft.text)));
      removeRecord('draft', this.userId, this.draft.key);
      this.pending = false;
    }
    this.emit();
  }

  send(leaving = false) {
    if (this.inflight) return this.inflight;
    if (this.stopped || this.lost || !this.pending) return Promise.resolve();
    if (this.refusal?.code === 'weekly' && !this.closing) return Promise.resolve();
    if (!this.draft.noteId && isEmptyContent(this.draft)) return Promise.resolve();
    const size = countCodePoints(this.draft.text);
    if (isNoteSaveBlocked(size, this.limit, this.draft.savedSize || 0, !!this.draft.noteId)) {
      this.refuse('cap');
      return Promise.resolve();
    }
    clearTimeout(this.timer);
    this.inflight = this.request(size, leaving).finally(() => {
      this.inflight = null;
      this.emit();
    });
    this.emit();
    return this.inflight;
  }

  async request(size, leaving) {
    const { draft } = this;
    const sent = this.fields();
    const version = this.changedAt;
    const creating = !draft.noteId;
    const payload = { user: this.userId, group_id: draft.groupId || '', replies: draft.replies || [], ...sent };
    if (creating) Object.assign(payload, { client_key: draft.clientKey, announce_later: true });
    else payload.base_revision = draft.revision;
    const body = JSON.stringify(payload);
    let res;
    try {
      res = await fetch(creating ? `${API}/notes/${this.userId}` : noteUrl(this.userId, draft.noteId), {
        method: creating ? 'POST' : 'PUT',
        headers: { 'Content-Type': 'application/json' },
        body,
        keepalive: leaving && body.length < 60000,
      });
    } catch {
      this.backoff();
      return;
    }
    if (this.stopped) return;
    if (res.ok) {
      const data = (await res.json().catch(() => null)) || {};
      this.failures = 0;
      this.refusal = null;
      if (creating) {
        draft.noteId = data.id;
        draft.created = true;
      }
      if (data.revision != null) draft.revision = data.revision;
      if (data.replayed) {
        // An earlier try made the note. Untouched since, send the newer text;
        // otherwise the next PUT is based on an old revision and conflicts.
        if (data.revision !== 0) draft.revision = -1;
        this.persist();
        this.schedule(0);
        return;
      }
      draft.lastSent = sent;
      draft.savedSize = size;
      emitNoteEvent({ type: 'saved', noteId: draft.noteId, groupId: draft.groupId, note: { ...payload, revision: draft.revision, created_at: draft.createdAt } });
      if (this.changedAt === version) {
        this.pending = false;
        this.dirtySince = null;
        removeRecord('draft', this.userId, draft.key);
        if (this.closing && draft.created) await finalizeNote(this.userId, draft.noteId);
      } else {
        this.persist();
        this.schedule();
      }
      return;
    }
    const detail = (await res.json().catch(() => null))?.detail;
    if (res.status === 409) await this.resolveConflict();
    else if (res.status === 401) { this.lose('ended'); markSessionEnded(); }
    else if (res.status === 404) this.lose('deleted');
    else if (res.status === 422) this.refuse('content', typeof detail === 'string' ? detail : 'That note could not be saved.');
    else if (res.status === 403 && detail?.resource === 'note_chars') {
      this.limit = detail.limit ?? this.limit;
      this.refuse('cap');
    } else if (res.status === 403 && creating && detail?.resource) {
      this.blockedBody = blockedFromBody(403, { detail });
      this.refuse('weekly');
    } else if (res.status === 403) this.lose('access');
    else this.backoff(Number(res.headers?.get?.('Retry-After')) * 1000 || 0);
  }

  backoff(min = 0) {
    this.failures += 1;
    this.schedule(Math.max(min, Math.min(3000 * 2 ** (this.failures - 1), 30000)));
    this.emit();
  }

  // 409: nothing was written. Keep both versions.
  async resolveConflict() {
    const { draft } = this;
    const server = await fetchNote(this.userId, draft.noteId);
    if (!server) { this.backoff(); return; }
    if (server.gone) { this.lose('deleted'); return; }
    if ((draft.lastSent && sameContent(server, draft.lastSent)) || sameContent(server, this.fields())) {
      draft.revision = server.revision;
      this.schedule(0);
      return;
    }
    this.conflict = { noteId: draft.noteId, note: server };
    emitNoteEvent({ type: 'saved', noteId: draft.noteId, groupId: draft.groupId, note: server });
    const title = `${(draft.title || '').trim() || 'Untitled'} (copy)`;
    Object.assign(draft, {
      noteId: null, revision: null, clientKey: newClientKey(), groupId: '', public: false, title,
      lastSent: null, savedSize: 0, createdAt: new Date().toISOString(),
    });
    this.changedAt = Date.now();
    this.persist();
    this.schedule(0);
    this.emit();
  }

  showUpgrade() { if (this.blockedBody) showUpgradePrompt(this.blockedBody); }

  // Flush on Done/close. Resolves true when nothing is left unsent.
  async flush(timeout = 2000) {
    this.closing = true;
    const work = (async () => {
      await this.send(true);
      if (this.pending && !this.refusal && !this.failures) await this.send(true);
    })();
    let timer;
    await Promise.race([work, new Promise((r) => { timer = setTimeout(r, timeout); })]);
    clearTimeout(timer);
    // Created in this session and now saved (or emptied): finish it. If a send
    // is still running it finalizes itself.
    if (!this.pending && !this.inflight && this.draft.created) await finalizeNote(this.userId, this.draft.noteId);
    return !this.pending;
  }

  discard() {
    this.pending = false;
    clearTimeout(this.timer);
    removeRecord('draft', this.userId, this.draft.key);
  }
}

// The saver for an existing note (`note`), a stored draft (`key`) or a new one.
export function draftSaver(userId, { key = null, noteId = null, note = null, groupId = '' } = {}) {
  const id = key || noteId || `new-${newClientKey()}`;
  const mapKey = `${userId}:${id}`;
  const known = savers.get(mapKey);
  if (known && !known.lost && !known.stopped && (known.pending || known.inflight)) return known;
  known?.stop();
  const stored = getRecord('draft', userId, id);
  const saver = new DraftSaver(userId, stored || {
    key: id,
    noteId,
    clientKey: noteId ? null : newClientKey(),
    groupId: note?.group_id || groupId || '',
    title: note?.title === 'Untitled' && !note?.text ? '' : note?.title || '',
    text: note?.text || '',
    public: !!note?.public,
    verses: (note?.verses || []).filter((v) => Array.isArray(v) && v.length >= 3 && v[0]),
    replies: note?.replies || [],
    revision: note?.revision ?? null,
    savedSize: countCodePoints(note?.text || ''),
    createdAt: note?.created_at || new Date().toISOString(),
  });
  savers.set(mapKey, saver);
  return saver;
}

// ── Brand-new group notes that could not be created while the editor was open ─

export const emptyGroupBody = (draft) => ({
  group_id: draft.groupId, title: '', text: '', public: !!draft.public, verses: [], client_key: draft.clientKey,
});

export const draftContent = (draft) => () => ({
  title: draft.title || '', runs: htmlToRuns(draft.text), verses: draft.verses || [],
});

async function syncLive(userId, noteId, draft = null) {
  const session = new LiveNoteSession({
    userId,
    noteId,
    initial: draft ? draftContent(draft) : null,
    onInitialApplied: draft ? () => removeRecord('draft', userId, draft.key) : null,
  }).start();
  await new Promise((resolve) => {
    const started = Date.now();
    const poll = setInterval(() => {
      if ((session.synced && !session.unacked) || session.lost || session.blocked || Date.now() - started > 15000) {
        clearInterval(poll);
        resolve();
      }
    }, 100);
  });
  const done = session.synced && !session.unacked;
  session.close();
  return done;
}

const openNotes = new Set();
// The note an editor or reader has on screen; background work leaves it alone.
export function holdNote(id) { openNotes.add(id); return () => openNotes.delete(id); }

let resuming = false;
// Launch, foreground and network return: send what is still on the device.
export async function resumePending(userId, { autosave, live }) {
  if (resuming || !userId || navigator.onLine === false) return;
  resuming = true;
  try {
    for (const [key, draft] of listRecords('draft', userId)) {
      if (openNotes.has(key) || openNotes.has(draft.noteId)) continue;
      if (draft.groupId) {
        if (!live || draft.refusal) continue;
        const res = await createNote(userId, emptyGroupBody(draft));
        if (!res.ok) continue;
        const { id } = await res.json();
        if (await syncLive(userId, id, draft)) await finalizeNote(userId, id);
        else putRecord('finalize', userId, id, { noteId: id });
        emitNoteEvent({ type: 'group-changed', groupId: draft.groupId });
      } else if (autosave && draft.refusal?.code !== 'weekly') {
        const saver = draftSaver(userId, { key });
        saver.closing = true; // nobody is editing it: finish it once saved
        if (draft.created || !draft.noteId) saver.draft.created = true;
        await saver.send();
      }
    }
    for (const [noteId] of listRecords('finalize', userId)) {
      if (openNotes.has(noteId)) continue;
      // Finalizing with text still unsent could delete the note as empty.
      if (liveRecords(userId, noteId).length && !(await syncLive(userId, noteId))) continue;
      await finalizeNote(userId, noteId);
    }
  } catch (err) {
    console.error('Failed to send pending notes:', err?.name);
  } finally {
    resuming = false;
  }
}
