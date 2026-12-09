// Ask AI free allowance gate frames in useAgentChat (task 20261209-ask-ai-free-usage-limit, step 7).
// The server rejects a free user's message before saving it with a coded error
// frame. The hook must drop the bubble, hand the text back, clear "thinking",
// and (at the limit) open the upgrade prompt with the local reset time, on
// /ask-ai/ws and on the legacy /agent/ws alike.
// Run: cd frontend && npx vitest run src/hooks/useAgentChat.askAiLimit.test.js
import { describe, test, expect, vi, beforeEach, afterEach, beforeAll, afterAll } from 'vitest';
import { renderHook, act } from '@testing-library/react';
import { useAgentChat } from './useAgentChat.js';
import { ASK_AI_AGENT } from '../lib/agentChats.js';
import { getUpgradePrompt, dismissUpgradePrompt } from '../lib/upgradePrompt.js';

const prevTz = process.env.TZ;
beforeAll(() => { process.env.TZ = 'America/Los_Angeles'; });
afterAll(() => { if (prevTz === undefined) delete process.env.TZ; else process.env.TZ = prevTz; });

const USER = { user_id: 'u1', username: 't' };
const AGENT = { id: 'a1', name: 'Mentor' };
const CHATS = [
  { id: 'c1', title: 'One', created_at: '2026-10-13T10:00:00Z', last_message_at: '2026-10-14T10:00:00Z' },
];
let sockets;
class FakeWS {
  constructor(url) { this.url = url; this.readyState = 1; this.sent = []; sockets.push(this); }
  send(s) { this.sent.push(JSON.parse(s)); }
  close() { this.closed = true; }
}
const ok = (body, status = 200) => ({ ok: true, status, json: async () => body });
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
  dismissUpgradePrompt();
  vi.stubGlobal('WebSocket', FakeWS);
  const store = new Map();
  vi.stubGlobal('localStorage', { getItem: k => (store.has(k) ? store.get(k) : null), setItem: (k, v) => store.set(k, String(v)), removeItem: k => store.delete(k) });
  vi.spyOn(console, 'error').mockImplementation(() => {});
});
afterEach(() => { dismissUpgradePrompt(); vi.restoreAllMocks(); vi.unstubAllGlobals(); });

const frame = (ws, data) => act(async () => { ws.onmessage({ data: JSON.stringify(data) }); });
// Shape from api/backend/interactions/ask_ai_usage.limit_frame. 08:00Z = LA midnight.
const limitFrame = (over = {}) => ({
  role: 'error', code: 'ask_ai_limit', agent_id: 'ask-ai', chat_id: 'c1',
  content: "You've used today's free Ask AI allowance. It resets at 12:00 AM UTC. Subscribe for unlimited Ask AI.",
  resource: 'ask_ai', allowed: false, unlimited: false, used: 75000, limit: 75000, remaining: 0,
  resets_at: '2026-12-10T08:00:00+00:00', period: 'day', ...over,
});

async function openAskAi() {
  route({ '/ask-ai/u1/chats': ok({ chats: CHATS }), '/ask-ai/u1/messages': ok({}) });
  const hook = renderHook(() => useAgentChat({ user: USER, askAi: true }));
  await act(async () => { await hook.result.current.openAgentChat(ASK_AI_AGENT, 'c1'); });
  return hook;
}
async function openLegacy() {
  route({ '/messages': ok({}) });
  const hook = renderHook(() => useAgentChat({ user: USER, multiChat: false }));
  await act(async () => { await hook.result.current.openAgentChat(AGENT); });
  return hook;
}

describe('ask_ai_limit on /ask-ai/ws', () => {
  test('no bubble, draft restored, thinking cleared, upgrade prompt with local reset time', async () => {
    const { result } = await openAskAi();
    expect(sockets[0].url).toContain('/ask-ai/ws/u1');
    act(() => { result.current.sendAgentMessage('What does grace mean?'); });
    expect(result.current.agentThinking).toBe(true);
    expect(result.current.agentMessages).toHaveLength(1);

    await frame(sockets[0], limitFrame());

    expect(result.current.agentMessages).toEqual([]);
    expect(result.current.agentThinking).toBe(false);
    expect(result.current.restoredDraft.text).toBe('What does grace mean?');
    // Local time (browser), not the server's "UTC" wording.
    expect(result.current.createChatError).toMatch(/^You've used today's free Ask AI allowance\. It resets at 12:00\sAM\.$/);
    expect(result.current.createChatError).not.toMatch(/too many|slow down|rate|UTC/i);
    const prompt = getUpgradePrompt();
    expect(prompt).not.toBeNull();
    expect(prompt.info).toMatchObject({ resource: 'ask_ai', used: 75000, limit: 75000, period: 'day' });
    expect(prompt.info.resetsAt.toISOString()).toBe('2026-12-10T08:00:00.000Z');
    // Nothing was resent automatically.
    expect(sockets[0].sent).toHaveLength(1);
    expect(sockets).toHaveLength(1);
  });

  test('the monthly ceiling gives the month copy', async () => {
    const { result } = await openAskAi();
    act(() => { result.current.sendAgentMessage('q'); });
    await frame(sockets[0], limitFrame({ period: 'month', resets_at: '2027-01-01T08:00:00+00:00' }));
    expect(result.current.createChatError).toBe("You've used this month's free Ask AI allowance. It resets on January 1.");
    expect(getUpgradePrompt().info.period).toBe('month');
  });

  test('a limit frame tagged with chat_id "" (no chat) is still handled, never a bubble', async () => {
    const { result } = await openAskAi();
    act(() => { result.current.sendAgentMessage('q'); });
    await frame(sockets[0], limitFrame({ chat_id: '' }));
    expect(result.current.agentMessages).toEqual([]);
    expect(result.current.restoredDraft.text).toBe('q');
  });

  test.each([
    ['ask_ai_input_too_long', 'That message is too long for free Ask AI. Shorten it to 4000 characters or less.'],
    ['ask_ai_usage_unavailable', "Ask AI isn't available right now. Please try again in a moment."],
  ])('%s: draft restored, server copy shown, no upgrade prompt', async (code, content) => {
    const { result } = await openAskAi();
    act(() => { result.current.sendAgentMessage('long words'); });
    await frame(sockets[0], { role: 'error', code, agent_id: 'ask-ai', chat_id: 'c1', content });
    expect(result.current.agentMessages).toEqual([]);
    expect(result.current.agentThinking).toBe(false);
    expect(result.current.restoredDraft.text).toBe('long words');
    expect(result.current.createChatError).toBe(content);
    expect(getUpgradePrompt()).toBeNull();
  });

  test('a gate frame with no content falls back to neutral copy', async () => {
    const { result } = await openAskAi();
    act(() => { result.current.sendAgentMessage('q'); });
    await frame(sockets[0], { role: 'error', code: 'ask_ai_usage_unavailable' });
    expect(result.current.createChatError).toMatch(/isn't available right now/);
  });

  test('regression: a normal reply after a limit still renders as a bubble', async () => {
    const { result } = await openAskAi();
    act(() => { result.current.sendAgentMessage('q'); });
    await frame(sockets[0], limitFrame());
    act(() => { result.current.sendAgentMessage('q2'); });
    await frame(sockets[0], { role: 'assistant', chat_id: 'c1', content: 'An answer', timestamp: '2026-12-09T10:00:00Z' });
    expect(result.current.agentMessages.map(m => m.text)).toEqual(['q2', 'An answer']);
    expect(result.current.agentThinking).toBe(false);
  });
});

describe('legacy /agent/ws (flag ask_ai_default_agent off)', () => {
  test('ask_ai_limit: no bubble, draft restored, upgrade prompt shown', async () => {
    const { result } = await openLegacy();
    expect(sockets[0].url).toContain('/agent/ws/a1/u1');
    act(() => { result.current.sendAgentMessage('legacy question'); });
    await frame(sockets[0], limitFrame({ agent_id: 'a1', chat_id: '' }));
    expect(result.current.agentMessages).toEqual([]);
    expect(result.current.agentThinking).toBe(false);
    expect(result.current.restoredDraft.text).toBe('legacy question');
    expect(getUpgradePrompt().info.resource).toBe('ask_ai');
  });

  test('ask_ai_input_too_long: draft restored, no prompt', async () => {
    const { result } = await openLegacy();
    act(() => { result.current.sendAgentMessage('x'.repeat(4001)); });
    await frame(sockets[0], { role: 'error', code: 'ask_ai_input_too_long', content: 'Too long.' });
    expect(result.current.agentMessages).toEqual([]);
    expect(result.current.restoredDraft.text).toHaveLength(4001);
    expect(getUpgradePrompt()).toBeNull();
  });

  test('regression: an uncoded error frame keeps the old bubble behaviour', async () => {
    const { result } = await openLegacy();
    act(() => { result.current.sendAgentMessage('hi'); });
    await frame(sockets[0], { role: 'error', content: 'Something went wrong.' });
    expect(result.current.agentMessages.map(m => m.text)).toEqual(['hi', 'Something went wrong.']);
    expect(getUpgradePrompt()).toBeNull();
  });
});
