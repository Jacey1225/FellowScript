// Ask AI mode of useAgentChat (flag ask_ai_default_agent): agent-id-free routes.
// Run: cd frontend && npx vitest run src/hooks/useAgentChat.askAi.test.js
import { describe, test, expect, vi, beforeEach, afterEach } from 'vitest';
import { renderHook, act } from '@testing-library/react';
import { useAgentChat } from './useAgentChat.js';
import { ASK_AI_AGENT } from '../lib/agentChats.js';

const USER = { user_id: 'u1', username: 't' };
const CHATS = [
  { id: 'c1', title: 'One', created_at: '2026-10-13T10:00:00Z', last_message_at: '2026-10-14T10:00:00Z' },
  { id: 'c2', title: 'Two', created_at: '2026-10-01T10:00:00Z', last_message_at: '2026-10-02T10:00:00Z' },
];
let sockets;
class FakeWS {
  constructor(url) { this.url = url; this.readyState = 1; sockets.push(this); }
  send() {}
  close() { this.closed = true; }
}
const ok = (body, status = 200) => ({ ok: true, status, json: async () => body });
const bad = (status, body = {}) => ({ ok: false, status, json: async () => body });
function route(handlers) {
  global.fetch = vi.fn(async (url, init) => {
    for (const [frag, h] of Object.entries(handlers)) {
      if (url.includes(frag)) return typeof h === 'function' ? h(url, init) : h;
    }
    return ok({});
  });
}
beforeEach(() => {
  sockets = [];
  vi.stubGlobal('WebSocket', FakeWS);
  const store = new Map();
  vi.stubGlobal('localStorage', { getItem: k => (store.has(k) ? store.get(k) : null), setItem: (k, v) => store.set(k, String(v)), removeItem: k => store.delete(k) });
  vi.spyOn(console, 'error').mockImplementation(() => {});
});
afterEach(() => { vi.restoreAllMocks(); vi.unstubAllGlobals(); });

describe('Ask AI mode', () => {
  test('lists chats without an open thread and never sends an agent id', async () => {
    route({ '/ask-ai/u1/chats': ok({ chats: CHATS }) });
    const { result } = renderHook(() => useAgentChat({ user: USER, askAi: true }));
    await act(async () => { await result.current.refreshChats(); });
    expect(result.current.chats.map(c => c.id)).toEqual(['c1', 'c2']);
    expect(global.fetch.mock.calls.every(([u]) => !u.includes('/agent/'))).toBe(true);
  });

  test('open resumes the requested chat over the agent-id-free socket', async () => {
    route({ '/ask-ai/u1/chats': ok({ chats: CHATS }), '/ask-ai/u1/messages': ok({}) });
    const { result } = renderHook(() => useAgentChat({ user: USER, askAi: true }));
    await act(async () => { await result.current.openAgentChat(ASK_AI_AGENT, 'c2'); });
    expect(result.current.activeChatId).toBe('c2');
    expect(sockets[0].url).toContain('/ask-ai/ws/u1');
    expect(sockets[0].url).toContain('chat_id=c2');
  });

  test('failed refresh keeps the list and flags the error', async () => {
    route({ '/ask-ai/u1/chats': ok({ chats: CHATS }) });
    const { result } = renderHook(() => useAgentChat({ user: USER, askAi: true }));
    await act(async () => { await result.current.refreshChats(); });
    route({ '/ask-ai/u1/chats': bad(500) });
    await act(async () => { await result.current.refreshChats(); });
    expect(result.current.chats.map(c => c.id)).toEqual(['c1', 'c2']);
    expect(result.current.chatsError).toBeTruthy();
  });

  test('cold start with the network down shows the saved list, not an empty one', async () => {
    route({ '/ask-ai/u1/chats': ok({ chats: CHATS }) });
    const first = renderHook(() => useAgentChat({ user: USER, askAi: true }));
    await act(async () => { await first.result.current.refreshChats(); });
    route({ '/ask-ai/u1/chats': bad(503) });
    const second = renderHook(() => useAgentChat({ user: USER, askAi: true }));
    await act(async () => { await second.result.current.refreshChats(); });
    expect(second.result.current.chats.map(c => c.id)).toEqual(['c1', 'c2']);
    expect(second.result.current.chatsError).toBeTruthy();
  });

  test('chat limit uses Ask AI copy', async () => {
    route({ '/ask-ai/u1/chats': (u, init) => (init?.method === 'POST' ? bad(409, { detail: { code: 'chat_limit' } }) : ok({ chats: [] })) });
    const { result } = renderHook(() => useAgentChat({ user: USER, askAi: true }));
    await act(async () => { await result.current.createChat(); });
    expect(result.current.createChatError).toMatch(/chat limit/i);
    expect(result.current.createChatError).not.toMatch(/agent/i);
  });

  test('summarize goes to /ask-ai without an agent id', async () => {
    route({ '/ask-ai/u1/summarize': ok({}) });
    const { result } = renderHook(() => useAgentChat({ user: USER, askAi: true }));
    await act(async () => { await result.current.summarizeSession(ASK_AI_AGENT.id, { id: 's' }, 'g'); });
    expect(global.fetch.mock.calls[0][0]).toMatch(/\/ask-ai\/u1\/summarize$/);
  });
});

describe('Ask AI rename and delete', () => {
  const lastPath = (u) => u.split('/').pop();
  // A tiny server: GET lists `server`, PATCH/DELETE change it.
  function backend(initial = CHATS, over = {}) {
    const state = { chats: [...initial] };
    route({
      '/ask-ai/u1/chats/': (u, init) => {
        if (over.mutate) return over.mutate(u, init);
        const id = lastPath(u);
        if (init.method === 'DELETE') { state.chats = state.chats.filter(c => c.id !== id); return ok(null, 204); }
        const chat = { ...state.chats.find(c => c.id === id), title: JSON.parse(init.body).title };
        state.chats = state.chats.map(c => (c.id === id ? chat : c));
        return ok(chat);
      },
      '/ask-ai/u1/chats': (u, init) => (init?.method === 'POST'
        ? ok({ id: 'c9', title: '', created_at: '2026-10-20T00:00:00Z' }, 201)
        : (over.list ? over.list() : ok({ chats: state.chats }))),
      '/ask-ai/u1/messages': (u) => (over.history ? over.history(u) : ok({})),
    });
    return state;
  }
  async function opened(chatId = 'c1') {
    const hook = renderHook(() => useAgentChat({ user: USER, askAi: true }));
    await act(async () => { await hook.result.current.openAgentChat(ASK_AI_AGENT, chatId); });
    return hook;
  }
  const cached = () => JSON.parse(localStorage.getItem('askAiChats.u1')).map(c => c.id);
  const frame = (ws, data) => act(async () => { ws.onmessage({ data: JSON.stringify(data) }); });

  test('rename updates the list and cache and leaves order and socket alone', async () => {
    backend();
    const { result } = await opened();
    await act(async () => { expect(await result.current.renameChat('c2', 'Renamed')).toEqual({ ok: true }); });
    expect(result.current.chats.map(c => c.title)).toEqual(['One', 'Renamed']);
    expect(JSON.parse(localStorage.getItem('askAiChats.u1'))[1].title).toBe('Renamed');
    expect(sockets).toHaveLength(1);
    const patch = global.fetch.mock.calls.find(([, i]) => i?.method === 'PATCH');
    expect(patch[1].headers['Content-Type']).toBe('application/json');
  });

  test('failed and invalid changes keep the prior list', async () => {
    backend(CHATS, { mutate: (u, init) => (init.method === 'DELETE' ? bad(500) : bad(422, { detail: { code: 'title_too_long', max_length: 80 } })) });
    const { result } = await opened();
    await act(async () => {
      expect(await result.current.deleteChat('c1')).toMatchObject({ ok: false, reason: 'error' });
      expect(await result.current.renameChat('c1', 'x')).toEqual({ ok: false, reason: 'invalid', message: 'Names can be up to 80 characters.' });
    });
    expect(result.current.chats).toEqual(CHATS);
    expect(result.current.activeChatId).toBe('c1');
    expect(sockets[0].closed).toBeUndefined();
  });

  test('deleting the open chat switches to the most recent remaining one', async () => {
    backend();
    const { result } = await opened();
    await act(async () => { await result.current.deleteChat('c1'); });
    expect(result.current.activeChatId).toBe('c2');
    expect(cached()).toEqual(['c2']);
    expect(localStorage.getItem('agentLastChat.u1.ask-ai')).toBe('c2');
    expect(sockets[0].closed).toBe(true);
    expect(sockets[1].url).toContain('chat_id=c2');
    expect(result.current.chatNotice).toBeNull();
  });

  test('deleting another chat only changes the list', async () => {
    backend();
    const { result } = await opened();
    await act(async () => { await result.current.deleteChat('c2'); });
    expect(result.current.chats.map(c => c.id)).toEqual(['c1']);
    expect(result.current.activeChatId).toBe('c1');
    expect(sockets).toHaveLength(1);
  });

  test('deleting the last chat gives the empty state; Start a chat reconnects', async () => {
    backend([CHATS[0]]);
    const { result } = await opened();
    await act(async () => { await result.current.deleteChat('c1'); });
    expect(result.current.chatEmpty).toBe(true);
    expect(result.current.activeChatId).toBeNull();
    expect(sockets).toHaveLength(1);
    expect(localStorage.getItem('agentLastChat.u1.ask-ai')).toBeNull();
    let sent;
    act(() => { sent = result.current.sendAgentMessage('hi'); });
    expect(sent).toBe(false);
    await act(async () => { await result.current.createChat(); });
    expect(result.current.chatEmpty).toBe(false);
    expect(sockets[1].url).toContain('chat_id=c9');
  });

  test('opening with an empty list makes no socket and no history request', async () => {
    backend([]);
    const hook = renderHook(() => useAgentChat({ user: USER, askAi: true }));
    let r;
    await act(async () => { r = await hook.result.current.openAgentChat(ASK_AI_AGENT); });
    expect(r).toEqual({ empty: true });
    expect(sockets).toHaveLength(0);
    expect(global.fetch.mock.calls.some(([u]) => u.includes('/messages'))).toBe(false);
  });

  test('deleting with the panel closed connects nothing', async () => {
    backend();
    const { result } = await opened();
    act(() => result.current.closeAgentChat());
    await act(async () => { await result.current.deleteChat('c1'); });
    expect(sockets).toHaveLength(1);
    expect(result.current.chats.map(c => c.id)).toEqual(['c2']);
  });

  test('a list refresh started before a delete cannot bring the chat back', async () => {
    let release;
    let hold = false;
    backend(CHATS, { list: () => (hold ? new Promise(r => { release = () => r(ok({ chats: CHATS })); }) : ok({ chats: CHATS })) });
    const { result } = await opened();
    hold = true;
    let pending;
    act(() => { pending = result.current.refreshChats(); });
    await act(async () => { await result.current.deleteChat('c2'); });
    await act(async () => { release(); await pending; });
    expect(result.current.chats.map(c => c.id)).toEqual(['c1']);
    expect(result.current.chatsLoading).toBe(false);
  });

  test('404 on delete refreshes and falls back', async () => {
    const state = backend(CHATS, { mutate: () => { state.chats = [CHATS[1]]; return bad(404); } });
    const { result } = await opened();
    await act(async () => { expect(await result.current.deleteChat('c1')).toMatchObject({ reason: 'not_found' }); });
    expect(result.current.activeChatId).toBe('c2');
    expect(result.current.chatNotice).toBe('That chat is no longer available.');
  });

  test.each(['', 'c1'])('chat_not_found frame (chat_id "%s") is not a bubble, restores the draft and falls back', async (chatId) => {
    const state = backend();
    const { result } = await opened();
    act(() => { result.current.sendAgentMessage('lost words'); });
    state.chats = [CHATS[1]];
    await frame(sockets[0], { role: 'error', code: 'chat_not_found', chat_id: chatId, content: 'That chat could not be found.' });
    expect(result.current.activeChatId).toBe('c2');
    expect(result.current.agentMessages).toEqual([]);
    expect(result.current.agentThinking).toBe(false);
    expect(result.current.restoredDraft.text).toBe('lost words');
    expect(result.current.chatNotice).toBe('That chat is no longer available.');
    expect(sockets[0].closed).toBe(true);
    expect(sockets).toHaveLength(2);
  });

  test('close 4404, history 404 and refresh run the fallback once each', async () => {
    const state = backend();
    const { result } = await opened();
    state.chats = [CHATS[1]];
    await act(async () => { sockets[0].onclose({ code: 4404 }); sockets[0].onclose({ code: 4404 }); });
    expect(result.current.activeChatId).toBe('c2');
    expect(sockets).toHaveLength(2);
    state.chats = [];
    await act(async () => { await result.current.refreshChats(); });
    expect(result.current.chatEmpty).toBe(true);
    expect(sockets).toHaveLength(2);
  });

  test('history 404 falls back', async () => {
    const state = backend(CHATS, { history: (u) => (u.includes('c2') ? bad(404) : ok({})) });
    const { result } = await opened();
    state.chats = [CHATS[0]];
    await act(async () => { await result.current.selectChat('c2'); });
    expect(result.current.activeChatId).toBe('c1');
    expect(result.current.chatNotice).toBe('That chat is no longer available.');
  });

  test('a chat the server still lists but rejects does not loop', async () => {
    backend();
    const { result } = await opened();
    await act(async () => { sockets[0].onclose({ code: 4404 }); });
    expect(result.current.sendBlocked).toBe(true);
    expect(sockets).toHaveLength(1);
  });

  test('if the refresh fails the list stays, sending stops, and a later refresh recovers', async () => {
    let fail = false;
    let list = CHATS;
    backend(CHATS, { list: () => (fail ? bad(500) : ok({ chats: list })) });
    const { result } = await opened();
    fail = true;
    await act(async () => { sockets[0].onclose({ code: 4404 }); });
    expect(result.current.chats).toEqual(CHATS);
    expect(result.current.sendBlocked).toBe(true);
    expect(sockets).toHaveLength(1);
    let sent;
    act(() => { sent = result.current.sendAgentMessage('x'); });
    expect(sent).toBe(false);
    fail = false;
    list = [CHATS[1]];
    await act(async () => { await result.current.refreshChats(); });
    expect(result.current.activeChatId).toBe('c2');
    expect(result.current.sendBlocked).toBe(false);
  });

  test('chat_limit frame shows the limit message and restores the draft', async () => {
    backend();
    const { result } = await opened();
    act(() => { result.current.sendAgentMessage('q'); });
    await frame(sockets[0], { role: 'error', code: 'chat_limit', chat_id: '', content: 'limit' });
    expect(result.current.createChatError).toMatch(/Delete a chat/);
    expect(result.current.restoredDraft.text).toBe('q');
    expect(result.current.agentMessages).toEqual([]);
  });
});
