// Task 20270101-collab-note-editing, testing gate: the live editor against a
// fake socket that speaks docs/architecture/collab-notes-protocol.md.
import { describe, test, expect, beforeEach, afterEach, vi } from 'vitest';
import React from 'react';
import { render, cleanup, act } from '@testing-library/react';
import * as Y from 'yjs';
import LiveNoteEditor from './LiveNoteEditor.jsx';
import { LiveNoteSession } from '../../../lib/liveNote/session.js';
import { getSelectionOffsets, setSelectionOffsets } from '../../../lib/liveNote/runs.js';

const b64 = (bytes) => btoa(String.fromCharCode(...bytes));
const unb64 = (text) => Uint8Array.from(atob(text), (c) => c.charCodeAt(0));

let sockets = [];
class FakeSocket {
  constructor() { this.sent = []; sockets.push(this); }
  send(data) { this.sent.push(JSON.parse(data)); }
  close() {}
  deliver(message) { this.onmessage?.({ data: JSON.stringify(message) }); }
}

beforeEach(() => {
  sockets = [];
  localStorage.clear();
  vi.stubGlobal('WebSocket', FakeSocket);
  vi.stubGlobal('fetch', vi.fn(async () => ({ ok: true, json: async () => ({}) })));
});
afterEach(() => { cleanup(); vi.unstubAllGlobals(); });

const welcome = (server) => ({
  t: 'welcome', v: 1, epoch: 'e1', reset: false, mode: 'edit', owner: false, public: true,
  u: b64(Y.encodeStateAsUpdate(server)), sv: b64(Y.encodeStateVector(server)), limits: { chars: 100000 },
});

async function openEditor(text) {
  const server = new Y.Doc();
  server.getText('body').insert(0, text);
  const view = render(
    <LiveNoteEditor note={{ title: 'T', text }} noteId="n1" user={{ user_id: 'u1' }} currentGroupId="g1"
      books={[]} chapterCount={() => 0} verseCount={() => 0} onBack={() => {}} />,
  );
  await act(async () => {
    sockets[0].onopen?.();
    sockets[0].deliver(welcome(server));
  });
  return { server, body: view.container.querySelector('.note-body-textarea') };
}

// Someone else inserts `text` at `index` of the server's copy.
async function remoteInsert(server, index, text) {
  const before = Y.encodeStateVector(server);
  server.getText('body').insert(index, text);
  await act(async () => sockets[0].deliver({ t: 'update', u: b64(Y.encodeStateAsUpdate(server, before)) }));
}

describe('LiveNoteEditor remote edits', () => {
  test('text added before the caret keeps it on the same words', async () => {
    const { server, body } = await openEditor('hello world');
    setSelectionOffsets(body, { anchor: 5, focus: 5 });
    await remoteInsert(server, 0, '>> ');
    expect(body.textContent).toBe('>> hello world');
    expect(getSelectionOffsets(body).focus).toBe(8);
  });

  // Two people typing at the same spot: a remote insert exactly at this
  // caret must not carry the caret past it, or their words interleave.
  test.each([
    ['at the end of the note', 'start AB', 8],
    ['in the middle of the note', 'start [AB]', 9],
  ])('a remote insert at the caret leaves the caret before it, %s', async (_name, text, at) => {
    const { server, body } = await openEditor(text);
    setSelectionOffsets(body, { anchor: at, focus: at });
    await remoteInsert(server, at, 'xy');
    expect(getSelectionOffsets(body).focus).toBe(at);
  });
});

// A server for one note that applies the protocol's update rule (section 5): an
// update may only advance the client id its connection named, up to `clock`.
function fakeServer() {
  const doc = new Y.Doc();
  const sv = () => Y.decodeStateVector(Y.encodeStateVector(doc));
  const answered = new Map();
  const pump = async () => {
    for (let round = 0; round < 40; round += 1) {
      await act(async () => { await vi.advanceTimersByTimeAsync(200); });
      for (const socket of sockets) {
        if (socket.closed) continue;
        if (!answered.has(socket)) { answered.set(socket, 0); socket.onopen?.(); }
        while (answered.get(socket) < socket.sent.length) {
          const m = socket.sent[answered.get(socket)];
          answered.set(socket, answered.get(socket) + 1);
          if (m.t === 'hello') {
            socket.id = m.client_id;
            await act(async () => socket.deliver({
              ...welcome(doc), u: b64(Y.encodeStateAsUpdate(doc, unb64(m.sv))),
            }));
          } else if (m.t === 'update') {
            const next = new Y.Doc();
            Y.applyUpdate(next, Y.encodeStateAsUpdate(doc));
            const before = sv();
            Y.applyUpdate(next, unb64(m.u));
            const after = Y.decodeStateVector(Y.encodeStateVector(next));
            expect(next.store.pendingStructs).toBeNull();
            expect(next.store.pendingDs).toBeNull();
            expect(after.get(socket.id) || 0).toBe(m.clock);
            for (const [id, clock] of after) if (id !== socket.id) expect(clock).toBe(before.get(id));
            Y.applyUpdate(doc, unb64(m.u));
            await act(async () => socket.deliver({ t: 'ack', seq: m.seq }));
          }
        }
      }
    }
  };
  return { doc, pump, text: () => doc.getText('body').toString() };
}

describe('LiveNoteSession restore', () => {
  beforeEach(() => {
    vi.useFakeTimers();
    vi.stubGlobal('WebSocket', class extends FakeSocket { close() { this.closed = true; } });
  });
  afterEach(() => vi.useRealTimers());

  const open = () => new LiveNoteSession({ userId: 'u1', noteId: 'n9' }).start();
  const type = (session, text) => {
    const body = session.doc.getText('body');
    body.insert(body.length, text);
  };
  const stored = () => Object.keys(localStorage).filter((k) => k.startsWith('fs_note_live:u1:n9'));

  // A session that has synced and then lost its network.
  const offline = async (server) => {
    const session = open();
    await server.pump();
    session.dropSocket();
    return session;
  };

  test('unsent text survives a close and is sent under the id it was typed with', async () => {
    const server = fakeServer();
    const first = await offline(server);
    type(first, 'unsent');
    const typedAs = first.doc.clientID;
    first.close();
    sockets = [];

    const session = open();
    expect(session.doc.getText('body').toString()).toBe('unsent');
    expect(session.doc.clientID).not.toBe(typedAs);
    type(session, '!');
    await server.pump();

    expect(server.text()).toBe('unsent!');
    expect(sockets[0].sent[0].client_id).toBe(typedAs);
    expect(sockets.at(-1).sent[0].client_id).toBe(session.doc.clientID);
    expect(session.unacked).toBe(false);
    expect(stored()).toEqual([]);
    session.close();
  });

  test('text restored several times, with deletions, is all delivered', async () => {
    const server = fakeServer();
    const first = await offline(server);
    type(first, 'one ');
    first.close();
    for (const word of ['two ', 'three']) {
      const again = open();
      again.dropSocket();
      type(again, word);
      again.close();
    }
    const session = open();
    session.doc.getText('body').delete(0, 4);
    await server.pump();
    expect(server.text()).toBe('two three');
    expect(stored()).toEqual([]);
    session.close();
  });

  // Two tabs of one user: the second restores what the first has not sent while
  // the first is still typing. Sharing its client id lost the second's text.
  test('two live tabs never write under one id and lose nothing', async () => {
    const server = fakeServer();
    const first = await offline(server);
    type(first, 'from-first');
    await act(async () => { await vi.advanceTimersByTimeAsync(400); });

    const second = open();
    expect(second.doc.clientID).not.toBe(first.doc.clientID);
    type(first, ' F2');
    type(second, ' S2');
    await server.pump();
    expect(server.text()).toBe('from-first S2');
    // The first tab's newer text is still stored, whatever the second did.
    first.persist();
    expect(stored()).toHaveLength(1);

    first.connect();
    await server.pump();
    expect(server.text()).toContain('F2');
    expect(server.text()).toContain('S2');
    expect(server.text().match(/from-first/g)).toHaveLength(1);
    expect(first.status()).toBe('saved');
    expect(stored()).toEqual([]);

    // Superseded: it comes back rather than sit on "Reconnecting".
    await act(async () => { first.ws.onclose({ code: 1000 }); });
    await server.pump();
    expect(first.ready).toBe(true);
    first.close();
    second.close();
  });
});
