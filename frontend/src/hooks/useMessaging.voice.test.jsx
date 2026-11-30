// Task 20261128-chat-voice-messages: useMessaging voice sends -- wire frames,
// refused and offline sends that keep the recording, retry into the right
// conversation, local audio release, previews and the reply / pin labels.
//
// Run with: cd frontend && npm test -- --run src/hooks/useMessaging.voice.test.jsx
import React from 'react';
import { describe, test, expect, vi, beforeEach, afterEach } from 'vitest';
import { renderHook, act } from '@testing-library/react';
import { message } from 'antd';
import { useMessaging } from './useMessaging.js';
import { CapabilitiesContext } from '../context/CapabilitiesContext.jsx';
import { VOICE_FALLBACK_TEXT } from '../lib/voice.js';
import { replyPreviewText } from '../lib/replies.js';
import { pinPreview } from '../lib/pins.js';
import { findLostAckMatch } from '../lib/chatPaging.js';

const USER = { user_id: 'u1', username: 'tester' };
const GROUP = { id: 'g1', type: 'group', group_id: 'g1', toUsers: ['u1'] };
const THREAD = { id: 't1', title: 'Topic', root_message_id: 'r1', root_deleted: false };
const ATTACHMENT = { kind: 'voice', meta: { duration_ms: 4000 }, objectKey: 'attachments/u1/a.m4a', localUrl: 'blob:take' };

class MockWebSocket {
  static instances = [];
  constructor() { this.readyState = 1; this.sent = []; MockWebSocket.instances.push(this); }
  close() { this.readyState = 3; }
  send(d) { this.sent.push(JSON.parse(d)); }
}
const ts = (n) => `2026-11-29T10:00:${String(n).padStart(2, '0')}.000000Z`;
const body = (rows) => ({ messages: rows, page: { has_more: false } });
const ok = (b) => ({ ok: true, status: 200, json: async () => b });
const wrapper = ({ children }) => (
  <CapabilitiesContext.Provider value={{ features: {}, isEnabled: (k) => k === 'chat_replies', refresh: vi.fn() }}>{children}</CapabilitiesContext.Provider>
);

beforeEach(() => {
  MockWebSocket.instances = [];
  global.WebSocket = MockWebSocket;
  global.fetch = vi.fn(async (url) => {
    if (String(url).includes('/threads/t1/messages')) return ok(body([]));
    if (/\/groups\/u1\/g1(\?|$)/.test(String(url))) return ok({ group: { title: 'G', users: ['u1'] }, ...body([]) });
    return { ok: false, status: 404, json: async () => ({}) };
  });
  URL.revokeObjectURL = vi.fn();
  vi.spyOn(message, 'error').mockImplementation(() => {});
  vi.spyOn(console, 'error').mockImplementation(() => {});
});
afterEach(() => { vi.restoreAllMocks(); });

const ws = () => MockWebSocket.instances[0];
const frame = (data) => act(() => { ws().onmessage({ data: JSON.stringify(data) }); });
async function open({ thread = false } = {}) {
  const { result } = renderHook(() => useMessaging({ user: USER }), { wrapper });
  act(() => { result.current.connectWS(); });
  await act(async () => { await result.current.openChat(GROUP); });
  if (thread) await act(async () => { result.current.openThread(THREAD); });
  return result;
}

describe('main chat voice send', () => {
  test('frame carries kind, key and meta; the local URL never goes on the wire; ack settles the bubble', async () => {
    const r = await open();
    act(() => { r.current.sendMessage(VOICE_FALLBACK_TEXT, ATTACHMENT); });
    const sent = ws().sent[0];
    expect(sent).toMatchObject({
      text: VOICE_FALLBACK_TEXT, attachment_kind: 'voice', attachment_key: 'attachments/u1/a.m4a',
      attachment_meta: { duration_ms: 4000 },
    });
    expect(JSON.stringify(sent)).not.toContain('blob:take');
    expect(r.current.messages[0]).toMatchObject({ pending: true, attachmentUrl: 'blob:take' });
    frame({ type: 'ack', client_ref: sent.client_ref, id: 'm1', timestamp: ts(2) });
    expect(r.current.messages[0]).toMatchObject({ id: 'm1', attachmentUrl: 'blob:take' });
  });
  test('offline: failed bubble keeps the audio and retry sends the same object', async () => {
    const r = await open();
    ws().readyState = 3;
    act(() => { r.current.sendMessage(VOICE_FALLBACK_TEXT, ATTACHMENT); });
    expect(r.current.messages[0]).toMatchObject({ failed: true, retryAttachment: ATTACHMENT });
    ws().readyState = 1;
    act(() => { r.current.retryFailedMessage(r.current.messages[0]); });
    expect(r.current.messages).toHaveLength(1);
    expect(ws().sent[0]).toMatchObject({ attachment_kind: 'voice', attachment_key: 'attachments/u1/a.m4a' });
    expect(URL.revokeObjectURL).not.toHaveBeenCalled();
  });
  test('server refusal marks it failed and does not put the fallback text in the composer', async () => {
    const r = await open();
    act(() => { r.current.sendMessage(VOICE_FALLBACK_TEXT, ATTACHMENT); });
    frame({ type: 'error', reason: 'terms_reaccept_required' });
    expect(r.current.messages[0]).toMatchObject({ failed: true, retryAttachment: ATTACHMENT });
    expect(r.current.restoredDraft).toBeNull();
  });
  test('closing the chat releases the local audio', async () => {
    const r = await open();
    act(() => { r.current.sendMessage(VOICE_FALLBACK_TEXT, ATTACHMENT); });
    act(() => { r.current.closeChat(); });
    expect(URL.revokeObjectURL).toHaveBeenCalledWith('blob:take');
  });
});

describe('thread voice send', () => {
  test('refused send keeps the bubble, retries into the same thread and never the main chat', async () => {
    const r = await open({ thread: true });
    act(() => { r.current.sendThreadMessage(VOICE_FALLBACK_TEXT, ATTACHMENT); });
    expect(ws().sent[0]).toMatchObject({
      type: 'thread_message', thread_id: 't1', attachment_kind: 'voice', attachment_key: 'attachments/u1/a.m4a',
    });
    frame({ type: 'error', reason: 'not_allowed' });
    expect(r.current.threadMessages[0]).toMatchObject({ failed: true, pending: false, threadId: 't1' });
    expect(r.current.restoredDraft).toBeNull();
    expect(r.current.messages).toHaveLength(0);
    act(() => { r.current.retryFailedMessage(r.current.threadMessages[0]); });
    expect(ws().sent[1]).toMatchObject({ type: 'thread_message', thread_id: 't1', attachment_kind: 'voice' });
    expect(r.current.threadMessages).toHaveLength(1);
    expect(r.current.threadMessages[0].pending).toBe(true);
    expect(r.current.messages).toHaveLength(0);
  });
  test('retry while disconnected keeps the failed bubble', async () => {
    const r = await open({ thread: true });
    act(() => { r.current.sendThreadMessage(VOICE_FALLBACK_TEXT, ATTACHMENT); });
    frame({ type: 'error', reason: 'not_allowed' });
    ws().readyState = 3;
    act(() => { r.current.retryFailedMessage(r.current.threadMessages[0]); });
    expect(r.current.threadMessages).toHaveLength(1);
    expect(r.current.threadMessages[0].failed).toBe(true);
  });
  test('sendThreadMessage reports false when offline so the recorder keeps the take', async () => {
    const r = await open({ thread: true });
    ws().readyState = 3;
    let result;
    act(() => { result = r.current.sendThreadMessage(VOICE_FALLBACK_TEXT, ATTACHMENT); });
    expect(result).toBe(false);
  });
  test('closing the thread releases the local audio', async () => {
    const r = await open({ thread: true });
    act(() => { r.current.sendThreadMessage(VOICE_FALLBACK_TEXT, ATTACHMENT); });
    act(() => { r.current.closeThread(); });
    expect(URL.revokeObjectURL).toHaveBeenCalledWith('blob:take');
  });
});

describe('upload errors and labels', () => {
  test('requestUploadUrl exposes the HTTP status', async () => {
    const r = await open();
    global.fetch = vi.fn(async () => ({ ok: false, status: 429, json: async () => ({ detail: 'slow down' }) }));
    await expect(r.current.requestUploadUrl('voice', 'audio/mp4', 10)).rejects.toMatchObject({ status: 429 });
  });
  test('contact previews show the label, not the fallback text', async () => {
    const last = { id: 'm', text: VOICE_FALLBACK_TEXT, attachment_kind: 'voice', timestamp: ts(1), from_user: 'f1', mine: false };
    global.fetch = vi.fn(async (url) => {
      const u = String(url);
      if (/\/user\/u1$/.test(u)) return ok({ user_id: 'u1', friends: ['f1'], groups: ['g1'] });
      if (/\/user\/f1$/.test(u)) return ok({ username: 'ada' });
      if (u.includes('/groups/u1/g1')) return ok({ group: { title: 'G', users: ['u1'] }, ...body([last]) });
      if (u.includes('f1')) return ok({ payload: body([last]) });
      return { ok: false, status: 404, json: async () => ({}) };
    });
    const { result } = renderHook(() => useMessaging({ user: USER }), { wrapper });
    let loaded;
    await act(async () => { loaded = await result.current.loadContacts(); });
    expect(loaded.friends.map((f) => f.preview)).toEqual(['Voice message']);
    expect(loaded.groups.map((g) => g.preview)).toEqual(['Voice message']);
  });
  test('reply and pin previews test the kind before the text', () => {
    expect(replyPreviewText({ text: VOICE_FALLBACK_TEXT, attachmentKind: 'voice' })).toBe('Voice message');
    expect(pinPreview({ message: { text: VOICE_FALLBACK_TEXT, attachmentKind: 'voice' } })).toBe('Voice message');
  });
  test('lost-ack matching pairs the optimistic bubble with the stored row', () => {
    const pending = { clientRef: 'c', text: VOICE_FALLBACK_TEXT, attachmentKind: 'voice', timestamp: ts(1) };
    const row = { id: 'm1', mine: true, text: VOICE_FALLBACK_TEXT, attachmentKind: 'voice', timestamp: ts(2) };
    expect(findLostAckMatch([pending], pending, [row])).toBe(row);
  });
});
