// One live note: the WebSocket protocol of
// docs/architecture/collab-notes-protocol.md (v1) over two Yjs documents.
// `doc` is what the editor shows; `shadow` is only what the server is known to
// hold, so "unsent" is always the difference between the two.
import * as Y from 'yjs';
import { API, WS_BASE } from '../../config.js';
import { markSessionEnded, probeSession } from '../sessionEnd.js';
import { getRecord, liveRecords, onStopAll, putRecord, removeRecord, saveRecovery } from '../noteStore.js';
import {
  bodyRuns, cloneDoc, diffText, plainText, readContent, runsToHtml, writeContent, writeVerses,
} from './runs.js';

export const REMOTE = Symbol('remote');

const BATCH_MS = 100;
const PERSIST_MS = 300;
const TICK_MS = 500;

const b64 = (bytes) => {
  let s = '';
  for (let i = 0; i < bytes.length; i += 0x8000) s += String.fromCharCode(...bytes.subarray(i, i + 0x8000));
  return btoa(s);
};
const unb64 = (text) => Uint8Array.from(atob(text), (c) => c.charCodeAt(0));

const clocks = (doc) => Y.decodeStateVector(Y.encodeStateVector(doc));

// The text this user typed that the server never acknowledged, as plain text.
function unsentText(shadow, doc) {
  const body = diffText(plainText(bodyRuns(shadow)), plainText(bodyRuns(doc))).insert;
  const title = doc.getText('title').toString();
  const parts = [];
  if (title && title !== shadow.getText('title').toString()) parts.push(title);
  if (body.trim()) parts.push(body);
  return parts.join('\n');
}

const active = new Set();
onStopAll(() => [...active].forEach((s) => s.close()));

export class LiveNoteSession {
  constructor({ userId, noteId, initial = null, onInitialApplied = null }) {
    this.userId = userId;
    this.noteId = noteId;
    this.initial = initial; // () => content typed before the note existed
    this.onInitialApplied = onInitialApplied;
    this.listeners = new Set();
    this.view = null;
    this.ws = null;
    this.inflight = null;
    this.seq = 0;
    this.epoch = null;
    this.synced = false;
    this.ready = false; // welcome received on the current socket
    this.dirty = false;
    this.failures = 0;
    this.mode = null;
    this.owner = false;
    this.public = false;
    this.others = 0;
    this.limit = null;
    this.blocked = null; // { code, message, size }
    this.waiting = false;
    this.banner = null;
    this.notice = null;
    this.lost = null; // 'access' | 'ended' | 'version'
    this.closed = false;
    this.persistFailed = false;
    this.startedAt = Date.now();
    this.unackedSince = null;
    this.downSince = null;
    this.queue = [];
    this.timers = {};

    this.helloId = null; // the client id the current socket named
    this.recordId = null; // this session's own stored copy
    this.adopted = []; // stored copies taken over: [id, as read]
    this.shadow = new Y.Doc();
    const doc = new Y.Doc();
    this.restore(doc);
    this.restored = this.dirty;
    this.setDoc(doc);

    this.onOnline = () => this.reconnectNow();
    this.onVisible = () => { if (document.visibilityState === 'visible') this.reconnectNow(); else this.persist(); };
    this.onPageHide = () => this.persist();
  }

  // Take over the unsent text stored for this note. The document keeps its own
  // new client id: another tab may still be typing under a stored one, and two
  // writers sharing an id silently lose each other's text. Stored text is only
  // ever sent on unchanged, under the id it was typed with (see nextUpdate).
  restore(doc) {
    const records = liveRecords(this.userId, this.noteId).sort(([, a], [, b]) => (b?.at || 0) - (a?.at || 0));
    for (const [id, saved] of records) {
      try {
        const state = new Y.Doc();
        const shadow = new Y.Doc();
        Y.applyUpdate(state, unb64(saved.state), REMOTE);
        Y.applyUpdate(shadow, unb64(saved.shadow), REMOTE);
        if (this.dirty && saved.epoch !== this.epoch) {
          // An older generation of the note: merging would duplicate its text.
          saveRecovery(this.userId, this.noteId, state.getText('title').toString(), unsentText(shadow, state));
          removeRecord('live', this.userId, id);
          continue;
        }
        Y.applyUpdate(doc, unb64(saved.state), REMOTE);
        Y.applyUpdate(this.shadow, unb64(saved.shadow), REMOTE);
        this.epoch = saved.epoch;
        this.dirty = true;
        this.unackedSince = Date.now();
        this.adopted.push([id, JSON.stringify(saved)]);
      } catch { /* unreadable: leave it */ }
    }
  }

  // Drop the copies taken over, unless their owner has written to them since.
  removeAdopted() {
    this.adopted.forEach(([id, raw]) => {
      if (JSON.stringify(getRecord('live', this.userId, id)) === raw) removeRecord('live', this.userId, id);
    });
    this.adopted = [];
  }

  removeStored() {
    if (this.recordId) removeRecord('live', this.userId, this.recordId);
    this.recordId = null;
    this.removeAdopted();
  }

  setDoc(doc) {
    if (this.doc) this.doc.off('update', this.onDocUpdate);
    this.doc = doc;
    this.onDocUpdate = (_u, origin) => { if (origin !== REMOTE) this.localChange(); };
    doc.on('update', this.onDocUpdate);
  }

  start() {
    this.closed = false;
    active.add(this);
    window.addEventListener('online', this.onOnline);
    window.addEventListener('offline', this.onPageHide);
    window.addEventListener('pagehide', this.onPageHide);
    document.addEventListener('visibilitychange', this.onVisible);
    this.startedAt = Date.now();
    this.timers.tick = setInterval(() => this.emit(), TICK_MS);
    this.connect();
    return this;
  }

  close() {
    if (this.closed) return;
    this.persist();
    this.closed = true;
    active.delete(this);
    window.removeEventListener('online', this.onOnline);
    window.removeEventListener('offline', this.onPageHide);
    window.removeEventListener('pagehide', this.onPageHide);
    document.removeEventListener('visibilitychange', this.onVisible);
    Object.values(this.timers).forEach((t) => { clearTimeout(t); clearInterval(t); });
    this.timers = {};
    this.dropSocket();
    this.listeners.clear();
  }

  subscribe(fn) { this.listeners.add(fn); return () => this.listeners.delete(fn); }
  emit() { this.listeners.forEach((fn) => fn()); }

  get unacked() { return this.dirty || !!this.inflight; }
  get canEdit() { return this.synced && this.mode === 'edit' && !this.lost; }
  content() { return readContent(this.doc); }

  status(now = Date.now()) {
    if (this.lost) return 'lost';
    if (this.blocked) return 'notsaved';
    if (this.synced && this.ready && this.mode === 'view') return 'viewonly';
    if (navigator.onLine === false || this.failures >= 3 || (!this.synced && now - this.startedAt > 8000)) return 'offline';
    if (!this.synced) return 'connecting';
    if (!this.ready && this.downSince && now - this.downSince > 2000) return 'reconnecting';
    if (this.unacked && this.unackedSince && now - this.unackedSince > 1000) return 'saving';
    return 'saved';
  }

  // ── Socket ────────────────────────────────────────────────────────────────

  connect() {
    if (this.closed || this.lost || this.ws) return;
    clearTimeout(this.timers.retry);
    let ws;
    try {
      ws = new WebSocket(`${WS_BASE}/notes/ws/${this.userId}/${this.noteId}`);
    } catch {
      this.retry();
      return;
    }
    this.ws = ws;
    ws.onopen = () => {
      if (this.ws !== ws) return;
      this.helloId = this.nextUpdate().client;
      this.post({
        t: 'hello', v: 1, client_id: this.helloId, epoch: this.epoch,
        sv: b64(Y.encodeStateVector(this.shadow)),
      });
    };
    ws.onmessage = (event) => {
      if (this.ws !== ws) return;
      let message;
      try { message = JSON.parse(event.data); } catch { return; }
      if (message.t === 'ping') { this.post({ t: 'pong' }); return; }
      this.queue.push(message);
      this.drain();
    };
    ws.onclose = (event) => { if (this.ws === ws) this.closedWith(event.code); };
  }

  post(message) {
    try { this.ws?.send(JSON.stringify(message)); } catch { /* the close handler reconnects */ }
  }

  dropSocket() {
    const ws = this.ws;
    this.ws = null;
    this.ready = false;
    this.queue = [];
    if (this.inflight) { this.inflight = null; this.dirty = true; }
    if (ws) { try { ws.close(1000); } catch { /* already gone */ } }
  }

  closedWith(code) {
    this.ws = null;
    this.dropSocket();
    this.others = 0;
    this.downSince ||= Date.now();
    this.persist();
    if (code === 4404) { this.loseAccess('access'); return; }
    if (code === 4401) { this.loseSession(); return; }
    if (code === 4426) { this.stop('version'); return; }
    if (code === 4409 || code === 4413) { this.resync(); return; }
    // 1000 here means another tab took over this id to deliver a stored copy of
    // it (a close made by this client has already let go of the socket).
    this.failures += 1;
    if (code === 4429) this.retry(30000);
    else this.retry();
    if (this.failures >= 2) {
      // A refused handshake looks like a dropped network in a browser.
      probeSession(this.userId, globalThis.fetch, API).then((r) => { if (r === 'ended' && !this.closed) this.loseSession(); });
    }
    this.emit();
  }

  retry(min = 0) {
    if (this.closed || this.lost) return;
    const base = Math.min(1000 * 2 ** Math.max(0, this.failures - 1), 30000);
    clearTimeout(this.timers.retry);
    this.timers.retry = setTimeout(() => this.connect(), Math.max(min, base * (0.8 + Math.random() * 0.4)));
  }

  reconnectNow() {
    if (!this.ws) this.connect();
  }

  reconnectFresh() {
    this.dropSocket();
    this.retry();
  }

  loseSession() {
    this.stop('ended');
    markSessionEnded();
  }

  stop(reason) {
    this.persist();
    this.lost = reason;
    clearTimeout(this.timers.retry);
    this.dropSocket();
    this.emit();
  }

  // Removed, left, moved or deleted: keep only this user's own unsent text.
  loseAccess() {
    if (this.unacked) saveRecovery(this.userId, this.noteId, this.doc.getText('title').toString(), unsentText(this.shadow, this.doc));
    this.removeStored();
    this.dirty = false;
    this.inflight = null;
    this.lost = 'access';
    this.shadow = new Y.Doc();
    this.setDoc(new Y.Doc());
    clearTimeout(this.timers.retry);
    this.dropSocket();
    this.emit();
  }

  // Keep the unsent text aside and continue from the server's document.
  discardLocal(doc = cloneDoc(this.shadow)) {
    if (this.unacked) {
      const text = unsentText(this.shadow, this.doc);
      if (text) saveRecovery(this.userId, this.noteId, this.doc.getText('title').toString(), text);
      else this.banner = "Your last change wasn't saved.";
    }
    this.dirty = false;
    this.inflight = null;
    this.blocked = null;
    this.setDoc(doc);
    this.removeStored();
  }

  resync() {
    this.wrapRemote(() => {
      this.discardLocal(new Y.Doc());
      this.shadow = new Y.Doc();
      this.epoch = null;
    });
    this.failures += 1;
    this.retry();
    this.emit();
  }

  // ── Incoming ──────────────────────────────────────────────────────────────

  // Remote changes wait while the user is composing with an IME.
  drain() {
    while (this.queue.length && !this.view?.composing()) this.receive(this.queue.shift());
  }

  wrapRemote(apply) {
    if (this.view) this.view.wrapRemote(apply);
    else apply();
  }

  receive(message) {
    const handler = {
      welcome: () => this.welcome(message),
      ack: () => this.ack(message),
      update: () => this.wrapRemote(() => {
        const update = unb64(message.u);
        Y.applyUpdate(this.shadow, update, REMOTE);
        Y.applyUpdate(this.doc, update, REMOTE);
      }),
      reject: () => this.reject(message),
      mode: () => this.modeChanged(message),
      presence: () => { this.others = message.others || 0; },
      notice: () => {
        this.notice = message.message;
        clearTimeout(this.timers.notice);
        this.timers.notice = setTimeout(() => { this.notice = null; this.emit(); }, 10000);
      },
    }[message.t];
    if (!handler) return;
    try {
      handler();
    } catch (err) {
      console.error('Live note message failed:', err?.name);
      this.resync();
      return;
    }
    this.emit();
  }

  welcome(message) {
    this.wrapRemote(() => {
      const clientId = this.doc.clientID;
      const hasContent = Y.decodeStateVector(Y.encodeStateVector(this.doc)).size > 0;
      if (message.reset || (this.epoch === null && hasContent)) {
        // Two histories of the same text must never be merged.
        this.discardLocal(new Y.Doc());
        this.shadow = new Y.Doc();
      }
      const update = unb64(message.u);
      Y.applyUpdate(this.shadow, update, REMOTE);
      Y.applyUpdate(this.doc, update, REMOTE);
      this.doc.clientID = clientId;
      this.epoch = message.epoch;
      this.mode = message.mode;
      this.owner = !!message.owner;
      this.public = !!message.public;
      this.limit = message.limits?.chars || null;
      this.ready = true;
      this.synced = true;
      this.failures = 0;
      this.downSince = null;
      if (this.mode !== 'edit' && this.unacked) this.discardLocal();
      if (this.initial && this.mode === 'edit') this.applyInitial();
    });
    this.sendSoon();
  }

  // Text typed before the note existed goes in as ordinary local edits, ahead
  // of anything another member has already added.
  applyInitial() {
    const typed = this.initial();
    this.initial = null;
    const current = readContent(this.doc);
    const verses = [...typed.verses, ...current.verses.filter((v) => !typed.verses.some((t) => t.join('|') === v.join('|')))];
    this.doc.transact(() => {
      if (typed.title) this.doc.getText('title').insert(0, typed.title);
      let at = 0;
      for (const [text, attrs] of typed.runs) {
        this.doc.getText('body').insert(at, text, { b: null, i: null, u: null, s: null, h: null, c: null, ...attrs });
        at += text.length;
      }
      writeVerses(this.doc.getMap('verses'), verses);
    }, this);
    this.persist();
    this.onInitialApplied?.();
  }

  ack(message) {
    if (!this.inflight || message.seq !== this.inflight.seq) return;
    Y.applyUpdate(this.shadow, this.inflight.update, REMOTE);
    this.inflight = null;
    this.blocked = null;
    this.banner = null;
    // Stored text went out under its old id; what is ours follows under ours.
    if (this.helloId !== this.doc.clientID) this.dirty = true;
    if (!this.dirty) {
      this.unackedSince = null;
      this.removeStored();
    } else {
      this.persistSoon();
      this.sendSoon();
    }
  }

  modeChanged(message) {
    const was = this.mode;
    this.mode = message.mode;
    this.public = !!message.public;
    this.publicRequest?.check();
    if (was === 'edit' && this.mode === 'view') {
      this.banner = 'The owner turned off group editing.';
      if (this.unacked) this.wrapRemote(() => this.discardLocal());
      this.reconnectFresh();
    } else if (was === 'view' && this.mode === 'edit') {
      this.banner = null;
    }
  }

  reject({ seq, code, message }) {
    if (!this.inflight || seq !== this.inflight.seq) return;
    if (code === 'rate') {
      const held = this.inflight;
      this.timers.rate = setTimeout(() => {
        if (this.inflight === held) this.post(held.frame);
      }, 2000);
      return;
    }
    this.inflight = null;
    this.dirty = true;
    if (code === 'cap' || code === 'content') {
      // The text stays in the editor. The rejected history cannot be sent
      // again, so rebuild it on the server's state under a new client id.
      this.wrapRemote(() => {
        const next = cloneDoc(this.shadow);
        writeContent(next, readContent(this.doc), this);
        this.setDoc(next);
      });
      this.blocked = { code, message, size: this.size() };
      this.waiting = true;
    } else {
      this.wrapRemote(() => this.discardLocal());
      if (code === 'view_only') this.mode = 'view';
    }
    this.persist();
    this.reconnectFresh();
  }

  // ── Outgoing ──────────────────────────────────────────────────────────────

  size() { return [...runsToHtml(bodyRuns(this.doc))].length; }

  localChange() {
    this.dirty = true;
    this.unackedSince ||= Date.now();
    this.persistSoon();
    if (this.blocked) {
      // Try again once the user pauses; while over the cap, only if shorter.
      this.waiting = true;
      clearTimeout(this.timers.retryEdit);
      this.timers.retryEdit = setTimeout(() => {
        const size = this.size();
        if (this.blocked?.code === 'cap' && this.limit && size > this.limit && size >= this.blocked.size) return;
        this.waiting = false;
        this.sendSoon();
      }, 1500);
    } else {
      this.sendSoon();
    }
    this.emit();
  }

  sendSoon() {
    if (this.timers.send || this.closed) return;
    this.timers.send = setTimeout(() => { this.timers.send = null; this.send(); }, BATCH_MS);
  }

  // The server takes one client's new structs per update, from a connection
  // that named that client: stored text under earlier ids goes first, each as
  // it was typed, then this document's own.
  nextUpdate() {
    const have = clocks(this.shadow);
    const mine = clocks(this.doc);
    const since = Y.encodeStateVector(this.shadow);
    for (const [client, clock] of mine) {
      if (client === this.doc.clientID || clock <= (have.get(client) || 0)) continue;
      const only = new Map(mine).set(client, have.get(client) || 0);
      const next = cloneDoc(this.shadow);
      Y.applyUpdate(next, Y.encodeStateAsUpdate(this.doc, Y.encodeStateVector(only)));
      // Deletions of text the server does not have yet travel with that text.
      next.store.pendingStructs = null;
      next.store.pendingDs = null;
      // Not complete: it builds on another id's unsent text, which goes first.
      if (clocks(next).get(client) === clock) return { client, clock, update: Y.encodeStateAsUpdate(next, since) };
    }
    const client = this.doc.clientID;
    return { client, clock: mine.get(client) || 0, update: Y.encodeStateAsUpdate(this.doc, since) };
  }

  send() {
    if (!this.ready || this.inflight || !this.dirty || this.waiting || this.mode !== 'edit' || this.view?.composing()) return;
    const { client, clock, update } = this.nextUpdate();
    if (client !== this.helloId) {
      this.dropSocket();
      this.connect();
      return;
    }
    this.seq += 1;
    const frame = { t: 'update', seq: this.seq, u: b64(update), clock };
    this.inflight = { seq: this.seq, update, frame };
    this.dirty = false;
    this.post(frame);
  }

  persistSoon() {
    if (this.timers.persist) return;
    this.timers.persist = setTimeout(() => { this.timers.persist = null; this.persist(); }, PERSIST_MS);
  }

  persist() {
    if (this.closed || this.lost || !this.unacked) return;
    const id = `${this.noteId}:${this.doc.clientID}`;
    this.persistFailed = !putRecord('live', this.userId, id, {
      at: Date.now(),
      noteId: this.noteId,
      epoch: this.epoch,
      clientId: this.doc.clientID,
      state: b64(Y.encodeStateAsUpdate(this.doc)),
      shadow: b64(Y.encodeStateAsUpdate(this.shadow)),
      unacknowledged: true,
    });
    if (this.persistFailed) return;
    if (this.recordId && this.recordId !== id) removeRecord('live', this.userId, this.recordId);
    this.recordId = id;
    this.removeAdopted(); // this copy now holds everything they did
  }

  // Resolves true once everything typed is acknowledged, false on timeout.
  flush(timeout = 2000) {
    clearTimeout(this.timers.send);
    this.timers.send = null;
    if (this.blocked) return Promise.resolve(false);
    this.send();
    if (!this.unacked) return Promise.resolve(true);
    return new Promise((resolve) => {
      const started = Date.now();
      const poll = setInterval(() => {
        if (!this.unacked || Date.now() - started >= timeout) {
          clearInterval(poll);
          resolve(!this.unacked);
        }
      }, 50);
    });
  }

  // Owner only. Resolves when the server confirms, rejects after 5 s.
  setPublic(value) {
    if (!this.ready) return Promise.reject(new Error('offline'));
    return new Promise((resolve, reject) => {
      const done = (fn, arg) => { clearTimeout(timer); this.publicRequest = null; fn(arg); };
      const timer = setTimeout(() => done(reject, new Error('timeout')), 5000);
      this.publicRequest = { check: () => { if (this.public === value) done(resolve); } };
      this.post({ t: 'set_public', public: value });
    });
  }
}
