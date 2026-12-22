import { useState, useRef, useCallback, useEffect } from 'react';
import { message } from 'antd';
import { API, WS_BASE } from '../config.js';
import { handleBlockedResponse, showUpgradePrompt } from '../lib/upgradePrompt.js';
import { ASK_AI_GATE_CODES, askAiLimitFromFrame, askAiLimitMessage } from '../lib/askAiLimit.js';
import { compareTimestamps } from '../utils.js';
import {
  AgentChatHttpError, ASK_AI_AGENT, ASK_AI_CHAT_LIMIT_MESSAGE, CHAT_DELETE_FAILED_MESSAGE, CHAT_GONE_MESSAGE,
  CHAT_RENAME_FAILED_MESSAGE, chatTitleErrorMessage, createChatErrorMessage, pickInitialChatId, readAskAiCache,
  readLastChat, removeLastChat, writeAskAiCache, writeLastChat,
} from '../lib/agentChats.js';
import { probeSession, markSessionEnded } from '../lib/sessionEnd.js';

// Deferred-summary retry: server presence goes stale after 45 s, so retry ~50 s apart.
const SUMMARIZE_DEFER_RETRY_MS = 50_000;
const SUMMARIZE_DEFER_MAX_RETRIES = 2;

// Pending-send key for the legacy (flag off) single chat.
const LEGACY_CHAT_KEY = '';

function mapHistory(data) {
  return Object.entries(data).map(([, m]) => ({
    text:      m.content,
    mine:      m.title === 'user',
    timestamp: m.timestamp,
    sender:    m.title === 'user' ? '' : 'Agent',
    sources:   Array.isArray(m.sources) ? m.sources : undefined,
  })).sort(compareTimestamps);
}

// multiChat = capability `agent_chats`. Off: the legacy single flat chat, no
// chat_id anywhere. On: per-agent chat list, chat-scoped history and socket.
// askAi = capability `ask_ai_default_agent`: one server-owned assistant. Every
// request goes to the agent-id-free /ask-ai routes (no agent id is ever sent),
// the chat list is the user's Ask AI chats, and it implies multi-chat.
export function useAgentChat({ user, onNoteSaved, multiChat: multiChatFlag = false, askAi = false }) {
  const multiChat = multiChatFlag || askAi;
  const [agents,               setAgents]               = useState([]);
  const [agentMessages,        setAgentMessages]        = useState([]);
  const [activeAgent,          setActiveAgent]          = useState(null);
  const [pendingChats,         setPendingChats]         = useState(() => new Set());
  const [chats,                setChats]                = useState([]);
  const [chatsLoaded,          setChatsLoaded]          = useState(false);
  const [chatsLoading,         setChatsLoading]         = useState(false);
  const [chatsError,           setChatsError]           = useState(null);
  const [activeChatId,         setActiveChatId]         = useState(null);
  const [createChatError,      setCreateChatError]      = useState(null);
  const [creatingChat,         setCreatingChat]         = useState(false);
  const [historyError,         setHistoryError]         = useState(null);
  const [historyLoading,       setHistoryLoading]       = useState(false);
  const [heartbeats,           setHeartbeats]           = useState([]);
  const [pendingNotifications, setPendingNotifications] = useState([]);
  // Ask AI only: the thread has no chat at all (a successful, empty list).
  const [threadEmpty,          setThreadEmptyState]     = useState(false);
  // Ask AI only: the open chat was deleted elsewhere and no fallback is known yet.
  const [sendBlocked,          setSendBlockedState]     = useState(false);
  const [chatNotice,           setChatNotice]           = useState(null);
  // { id, text } of a rejected send, for the composer to take back.
  const [restoredDraft,        setRestoredDraft]        = useState(null);
  const agentWsRef     = useRef(null);
  const heartbeatsRef  = useRef([]);
  const firedTodayRef  = useRef(new Set());
  const onNoteSavedRef = useRef(onNoteSaved);
  // Mirrors of state read inside socket/async callbacks.
  const activeAgentRef = useRef(null);
  const activeChatRef  = useRef(null);
  const multiChatRef   = useRef(multiChat);
  const askAiRef       = useRef(askAi);
  const historySeqRef  = useRef(0);   // stale-response guard for history fetches
  const chatsSeqRef    = useRef(0);   // stale-response guard for list fetches
  // Per-chat transcript cache so a failed refresh keeps the prior messages.
  const messageCacheRef = useRef(new Map());
  multiChatRef.current = multiChat;
  askAiRef.current = askAi;
  const chatsRef          = useRef([]);
  const agentWsKeyRef     = useRef(null);  // chat key of the current socket
  const threadEmptyRef    = useRef(false);
  const sendBlockedRef    = useRef(false);
  const openSeqRef        = useRef(0);     // bumps whenever a thread is opened or closed
  const goneRef           = useRef(new Set()); // deleted chats already handled
  const mutatingRef       = useRef(new Set()); // chats with a rename/delete in flight
  const lastSentRef       = useRef(new Map()); // per chat: the not-yet-answered send
  const draftSeqRef       = useRef(0);
  const chatGoneRef       = useRef(null);  // handleChatGone, for the socket callbacks
  const refreshChatsRef   = useRef(null);

  // The list and its ref move together so callbacks can read it immediately.
  const commitChats = useCallback((next) => {
    const list = typeof next === 'function' ? next(chatsRef.current) : next;
    chatsRef.current = list;
    setChats(list);
    return list;
  }, []);
  const setThreadEmpty = useCallback((on) => { threadEmptyRef.current = on; setThreadEmptyState(on); }, []);
  const setSendBlocked = useCallback((on) => { sendBlockedRef.current = on; setSendBlockedState(on); }, []);

  // Base URL for one assistant's HTTP routes. Ask AI ignores agentId.
  const agentBase = useCallback((agentId) => (
    askAiRef.current ? `${API}/ask-ai/${user.user_id}` : `${API}/agent/${user.user_id}/${agentId}`
  ), [user]);

  useEffect(() => { heartbeatsRef.current  = heartbeats;  }, [heartbeats]);
  useEffect(() => { onNoteSavedRef.current = onNoteSaved; }, [onNoteSaved]);

  // ── Load ──────────────────────────────────────────────────────────────────

  const loadAgents = useCallback(async () => {
    if (!user) return;
    if (askAiRef.current) {
      // One built-in assistant: nothing to list or create.
      setAgents(prev => (prev.length === 1 && prev[0].id === ASK_AI_AGENT.id ? prev : [ASK_AI_AGENT]));
      return;
    }
    try {
      const res = await fetch(`${API}/agent/${user.user_id}`);
      if (askAiRef.current) return; // flag flipped on while this was in flight
      if (res.ok) {
        const data = await res.json();
        const list = Object.entries(data).map(([id, a]) => ({ id, ...a }));
        setAgents(list);
      }
    } catch (err) {
      // Background load -- log only, matching useMessaging.loadContacts'
      // established convention for passive/background loads.
      console.error('Failed to load agents:', err);
    }
  }, [user]);

  const loadHeartbeats = useCallback(async (agentList) => {
    if (!user || !agentList?.length) return;
    if (askAiRef.current) {
      // User-wide list; a failed refresh keeps the previous schedule.
      try {
        const res = await fetch(`${API}/ask-ai/${user.user_id}/heartbeats`);
        if (!res.ok) throw new Error(`Heartbeat list failed with status ${res.status}`);
        const list = await res.json();
        setHeartbeats(list.map(hb => ({ ...hb, agent_id: hb.agent_id || ASK_AI_AGENT.id })));
      } catch (err) {
        console.error('Failed to load heartbeats:', err);
      }
      return;
    }
    try {
      const results = await Promise.all(
        agentList.map(agent =>
          fetch(`${API}/agent/${user.user_id}/${agent.id}/heartbeats`)
            .then(r => r.ok ? r.json() : [])
            .then(list => list.map(hb => ({ ...hb, agent_id: agent.id })))
            .catch(err => {
              console.error(`Failed to load heartbeats for agent ${agent.id}:`, err);
              return [];
            })
        )
      );
      setHeartbeats(results.flat());
    } catch (err) {
      console.error('Failed to load heartbeats:', err);
    }
  }, [user]);

  // Reload heartbeats whenever the agents list changes
  useEffect(() => {
    if (agents.length) loadHeartbeats(agents);
  }, [agents, loadHeartbeats]);

  // ── Heartbeat monitor ─────────────────────────────────────────────────────

  useEffect(() => {
    if (!user) return;

    const checkHeartbeats = async () => {
      const now      = new Date();
      const dayName  = now.toLocaleDateString('en-US', { weekday: 'long' }); // e.g. "Monday"
      const todayStr = now.toISOString().slice(0, 10); // "YYYY-MM-DD"

      for (const hb of heartbeatsRef.current) {
        const fireKey = `${hb._id}-${todayStr}`;
        if (firedTodayRef.current.has(fireKey)) continue;

        const scheduled = new Date(hb.timestamp);
        if (isNaN(scheduled.getTime())) continue;

        const dayMatch = (hb.days_per_week || []).includes(dayName);
        if (!dayMatch) continue;

        // Match the heartbeat's scheduled hour/minute against *today's*
        // date rather than requiring this exact tick to land on that exact
        // minute (logic-errors #4): this 60s interval isn't guaranteed to
        // run precisely on the minute (a throttled/backgrounded tab, or the
        // app simply opening after the scheduled time already passed), so
        // this fires as soon as we notice we're at or past today's
        // scheduled time instead of silently losing the check-in for the
        // rest of the day.
        const scheduledToday = new Date(now);
        scheduledToday.setHours(scheduled.getHours(), scheduled.getMinutes(), 0, 0);
        if (now.getTime() < scheduledToday.getTime()) continue;

        try {
          const commitUrl = askAiRef.current
            ? `${API}/ask-ai/${user.user_id}/heartbeats/${hb._id}/commit`
            : `${API}/agent/${user.user_id}/${hb.agent_id}/${hb._id}/commit_heartbeat`;
          const res = await fetch(commitUrl, {
            method:  'POST',
            headers: { 'Content-Type': 'application/json' },
            body:    JSON.stringify({ prompt: hb.prompt }),
          });
          if (!res.ok) throw new Error(`Heartbeat check-in failed with status ${res.status}`);

          // Only mark today's check-in as "fired" once the POST is actually
          // confirmed (H7) -- marking it beforehand meant a failed check-in
          // silently never happened for the rest of the day (Architecture
          // Q27: propagate failures upward rather than silently
          // substituting a default).
          firedTodayRef.current.add(fireKey);

          const data = await res.json();
          if (data.success === 'saved note') {
            onNoteSavedRef.current?.();
          } else if (data.__action === 'create_notification') {
            setPendingNotifications(prev => [...prev, data]);
          }
        } catch (err) {
          console.error(`Heartbeat check-in failed for agent ${hb.agent_id}:`, err);
          // Keyed so a repeated failure on the next 60s tick refreshes this
          // same toast instead of stacking new ones (matches useMessaging's
          // 'fs-ws-status' keyed-toast pattern).
          message.error({
            content: 'A scheduled devotion failed to save. Retrying automatically.',
            key: `fs-heartbeat-${hb._id}`,
            duration: 4,
          });
          // Deliberately not added to firedTodayRef -- since timeMatch above
          // no longer requires an exact minute, the next 60s tick retries
          // automatically until it succeeds or the day rolls over.
        }
      }
    };

    const id = setInterval(checkHeartbeats, 60_000);
    return () => clearInterval(id);
  }, [user]);

  // ── Pending ("thinking") tracking, per chat ───────────────────────────────

  const setPending = useCallback((chatKey, on) => {
    setPendingChats(prev => {
      if (prev.has(chatKey) === on) return prev;
      const next = new Set(prev);
      if (on) next.add(chatKey); else next.delete(chatKey);
      return next;
    });
  }, []);

  // ── WebSocket ─────────────────────────────────────────────────────────────

  // A send the server rejected was not saved: remove its bubble and offer the
  // text back to the composer. Never resent automatically.
  const restoreDraft = useCallback((chatKey) => {
    const sent = lastSentRef.current.get(chatKey);
    if (!sent) return;
    lastSentRef.current.delete(chatKey);
    setAgentMessages(prev => prev.filter(m => m !== sent.bubble));
    setRestoredDraft({ id: ++draftSeqRef.current, text: sent.content });
  }, []);

  // Closed on purpose: the ref is cleared first so onclose never probes.
  const disconnectAgentWS = useCallback(() => {
    const ws = agentWsRef.current;
    agentWsRef.current = null;
    agentWsKeyRef.current = null;
    if (ws) ws.close();
  }, []);

  const connectAgentWS = useCallback((agentId, chatId) => {
    disconnectAgentWS();
    const key = chatId || LEGACY_CHAT_KEY;
    const qs = chatId ? `?chat_id=${encodeURIComponent(chatId)}` : '';
    const wsPath = askAiRef.current
      ? `/ask-ai/ws/${user.user_id}`
      : `/agent/ws/${agentId}/${user.user_id}`;
    const ws = new WebSocket(`${WS_BASE}${wsPath}${qs}`);
    agentWsRef.current = ws;
    agentWsKeyRef.current = key;
    ws.onmessage = (e) => {
      if (agentWsRef.current !== ws) return; // replaced socket
      try {
        const data = JSON.parse(e.data);
        // Coded error frames are state changes, never chat bubbles. Keyed on
        // `code`: chat_id may be "" for a send without one.
        if (askAiRef.current && data.role === 'error' && data.code === 'chat_not_found') {
          setPending(key, false);
          restoreDraft(key);
          chatGoneRef.current?.(data.chat_id || key);
          return;
        }
        if (askAiRef.current && data.role === 'error' && data.code === 'chat_limit') {
          setPending(key, false);
          restoreDraft(key);
          setCreateChatError(ASK_AI_CHAT_LIMIT_MESSAGE);
          return;
        }
        // Ask AI free allowance gate (task 20261209-ask-ai-free-usage-limit).
        // The message was rejected before it was saved, on /ask-ai/ws and the
        // legacy /agent/ws alike: drop the bubble, hand the text back, and
        // show a notice. At the limit, also open the upgrade prompt with the
        // reset time in local time.
        if (data.role === 'error' && ASK_AI_GATE_CODES.includes(data.code)) {
          setPending(key, false);
          restoreDraft(key);
          const limit = askAiLimitFromFrame(data);
          if (limit) {
            setCreateChatError(askAiLimitMessage(limit));
            showUpgradePrompt(limit);
          } else {
            setCreateChatError(data.content || "Ask AI isn't available right now. Please try again in a moment.");
          }
          return;
        }
        // A frame tagged for another chat never touches this transcript.
        if (multiChatRef.current && data.chat_id && data.chat_id !== key) return;
        setPending(key, false);
        lastSentRef.current.delete(key);
        setAgentMessages(prev => [...prev, {
          text:      data.content,
          mine:      false,
          timestamp: data.timestamp,
          sender:    'Agent',
          sources:   Array.isArray(data.sources) ? data.sources : undefined,
        }]);
      } catch (err) {
        // Matches useMessaging's WS onmessage handler -- log a malformed
        // frame rather than crashing the socket handler.
        console.error('Failed to parse incoming agent WS message:', err);
      }
    };
    ws.onclose = (e) => {
      // A replaced socket must not clear a newer socket's state for this chat.
      if (agentWsRef.current !== ws) {
        if (agentWsKeyRef.current !== key) setPending(key, false);
        return;
      }
      setPending(key, false);
      // 4404: the chat was deleted (here or on another device).
      if (askAiRef.current && chatId && e?.code === 4404) {
        chatGoneRef.current?.(chatId);
        return;
      }
      // No reconnect here. The socket was not closed on purpose, so check
      // whether the session ended so the user sees the global "Your session
      // ended" banner instead of a silent dead chat.
      probeSession(user.user_id).then((state) => {
        if (state === 'ended') markSessionEnded();
      });
    };
  }, [user, setPending, disconnectAgentWS, restoreDraft]);

  // ── Chats (flag agent_chats) ──────────────────────────────────────────────

  const fetchChatList = useCallback(async (agentId) => {
    const res = await fetch(`${agentBase(agentId)}/chats`);
    if (!res.ok) throw new AgentChatHttpError(res.status);
    const data = await res.json();
    return Array.isArray(data?.chats) ? data.chats : [];
  }, [user, agentBase]);

  // Load one chat's history. Throws nothing: sets historyError and keeps the
  // cached transcript instead (never shows a failed load as an empty chat).
  // Returns 'ok' | 'not_found' | 'error' | 'stale'.
  const loadHistory = useCallback(async (agentId, chatId) => {
    const seq = ++historySeqRef.current;
    setHistoryLoading(true);
    setHistoryError(null);
    const qs = chatId ? `?chat_id=${encodeURIComponent(chatId)}` : '';
    try {
      const res = await fetch(`${agentBase(agentId)}/messages${qs}`);
      if (seq !== historySeqRef.current) return 'stale';
      if (!res.ok) {
        setHistoryLoading(false);
        if (res.status === 404 && chatId) return 'not_found';
        setHistoryError("Couldn't load this chat. Try again");
        return 'error';
      }
      const data = await res.json();
      if (seq !== historySeqRef.current) return 'stale';
      const msgs = mapHistory(data);
      messageCacheRef.current.set(chatId || LEGACY_CHAT_KEY, msgs);
      setAgentMessages(msgs);
      setHistoryLoading(false);
      return 'ok';
    } catch (err) {
      if (seq !== historySeqRef.current) return 'stale';
      console.error('Failed to load agent chat history:', err);
      setHistoryLoading(false);
      setHistoryError("Couldn't load this chat. Try again");
      return 'error';
    }
  }, [user, agentBase]);

  // Fetch and apply the list. A failed load keeps the existing list and sets
  // chatsError; it never blanks or fabricates chats. status: 'ok' | 'error' |
  // 'stale' (superseded by a newer load or a mutation) | 'skip'.
  const loadChatList = useCallback(async (agent) => {
    const ask = askAiRef.current;
    const target = ask ? ASK_AI_AGENT : (agent || activeAgentRef.current);
    if (!user || !target) return { status: 'skip' };
    const seq = ++chatsSeqRef.current;
    setChatsLoading(true);
    try {
      const list = await fetchChatList(target.id);
      // Ask AI's list is not tied to an open thread, so only the sequence guard applies.
      if (seq !== chatsSeqRef.current || (!ask && activeAgentRef.current?.id !== target.id)) return { status: 'stale' };
      if (ask) writeAskAiCache(user.user_id, list);
      commitChats(list);
      setChatsLoaded(true);
      setChatsError(null);
      setChatsLoading(false);
      return { status: 'ok', list };
    } catch (err) {
      if (seq !== chatsSeqRef.current) return { status: 'stale' };
      console.error('Failed to load agent chats:', err);
      // Ask AI: with nothing on screen yet, fall back to the last saved list
      // (flagged by chatsError) rather than showing a failed load as empty.
      if (ask) commitChats(prev => (prev.length ? prev : readAskAiCache(user.user_id)));
      setChatsError("Couldn't load chats");
      setChatsLoading(false);
      return { status: 'error' };
    }
  }, [user, fetchChatList, commitChats]);

  // Same, retried while superseded, for callers that must have an answer.
  const loadChatListSettled = useCallback(async (agent, stillWanted) => {
    let result = await loadChatList(agent);
    for (let i = 0; i < 2 && result.status === 'stale' && stillWanted(); i += 1) {
      result = await loadChatList(agent);
    }
    return result;
  }, [loadChatList]);

  const activateChat = useCallback(async (agent, chatId) => {
    activeChatRef.current = chatId;
    setActiveChatId(chatId);
    setThreadEmpty(false);
    setSendBlocked(false);
    if (chatId) {
      goneRef.current.delete(chatId);
      writeLastChat(user.user_id, agent.id, chatId);
    }
    setAgentMessages(messageCacheRef.current.get(chatId || LEGACY_CHAT_KEY) || []);
    connectAgentWS(agent.id, chatId);
    const result = await loadHistory(agent.id, chatId);
    if (result === 'not_found' && askAiRef.current) await chatGoneRef.current?.(chatId);
    return result;
  }, [user, connectAgentWS, loadHistory, setThreadEmpty, setSendBlocked]);

  // Open thread with no chat: no socket, no chat_id-less request, no auto-create.
  const enterEmptyState = useCallback(() => {
    disconnectAgentWS();
    historySeqRef.current += 1;
    activeChatRef.current = null;
    setActiveChatId(null);
    setAgentMessages([]);
    setHistoryError(null);
    setHistoryLoading(false);
    setSendBlocked(false);
    setThreadEmpty(true);
  }, [disconnectAgentWS, setSendBlocked, setThreadEmpty]);

  // Drop everything held for a chat that no longer exists.
  const forgetChat = useCallback((chatId) => {
    if (!chatId) return;
    messageCacheRef.current.delete(chatId);
    lastSentRef.current.delete(chatId);
    setPending(chatId, false);
    removeLastChat(user.user_id, ASK_AI_AGENT.id, chatId);
  }, [user, setPending]);

  // Ask AI: the open chat turned out to be deleted (error frame, close 4404,
  // history 404, or a list without it). Only a successful list decides where to
  // go next. `chatId` is '' for the no-chat_id connection.
  const handleChatGone = useCallback(async (chatId, knownList = null) => {
    const id = chatId || '';
    const agent = activeAgentRef.current;
    const isActive = () => (activeChatRef.current || '') === id;
    if (!agent || !isActive()) {
      if (!knownList) await refreshChatsRef.current?.();
      return;
    }
    if (goneRef.current.has(id)) return;
    goneRef.current.add(id);
    const opened = openSeqRef.current;
    const stillWanted = () => openSeqRef.current === opened && isActive();
    setPending(id, false);
    disconnectAgentWS();
    historySeqRef.current += 1;
    setHistoryLoading(false);
    setHistoryError(null);
    setSendBlocked(true);
    setChatNotice(CHAT_GONE_MESSAGE);
    let list = knownList;
    if (!list) {
      const result = await loadChatListSettled(agent, stillWanted);
      if (result.status !== 'ok') { goneRef.current.delete(id); return; }
      list = result.list;
    }
    // Still listed (or the no-chat connection): do not remember it as gone.
    if (!id || list.some(c => c.id === id)) goneRef.current.delete(id);
    // A chat the server lists but rejects is left blocked: no reconnect loop.
    if (!stillWanted() || (id && list.some(c => c.id === id))) return;
    forgetChat(id);
    if (list.length) await activateChat(agent, list[0].id);
    else enterEmptyState();
  }, [setPending, disconnectAgentWS, setSendBlocked, loadChatListSettled, forgetChat, activateChat, enterEmptyState]);
  chatGoneRef.current = handleChatGone;

  // Re-fetch the list. Returns the list, or null when it did not apply.
  const refreshChats = useCallback(async (agent) => {
    const result = await loadChatList(agent);
    if (result.status !== 'ok') return null;
    const { list } = result;
    const open = activeAgentRef.current;
    if (!askAiRef.current || !open) return list;
    // Bring the open thread in line with the list just received.
    const active = activeChatRef.current;
    if (active) {
      if (mutatingRef.current.has(active)) return list;
      if (!list.some(c => c.id === active)) handleChatGone(active, list);
      else if (sendBlockedRef.current) activateChat(open, active);
    } else if (sendBlockedRef.current) {
      handleChatGone('', list);
    } else if (threadEmptyRef.current) {
      if (list.length) activateChat(open, list[0].id);
    } else if (!list.length && agentWsRef.current) {
      enterEmptyState();
    }
    return list;
  }, [loadChatList, handleChatGone, activateChat, enterEmptyState]);
  refreshChatsRef.current = refreshChats;

  const selectChat = useCallback(async (chatId) => {
    const agent = activeAgentRef.current;
    if (!agent || !chatId || (chatId === activeChatRef.current && !sendBlockedRef.current)) return;
    setCreateChatError(null);
    setChatNotice(null);
    const result = await activateChat(agent, chatId);
    if (result === 'not_found' && !askAiRef.current) {
      // Foreign/unknown chat: say so, refetch, fall back (never a fallback by the server).
      setHistoryError('That chat is no longer available.');
      const list = await refreshChats(agent);
      if (list && activeAgentRef.current?.id === agent.id) {
        const fallback = pickInitialChatId(list, readLastChat(user.user_id, agent.id));
        if (fallback && fallback !== chatId) await activateChat(agent, fallback);
      }
    }
  }, [user, activateChat, refreshChats]);

  const createChat = useCallback(async () => {
    const ask = askAiRef.current;
    const agent = ask ? ASK_AI_AGENT : activeAgentRef.current;
    if (!user || !agent || creatingChat) return null;
    setCreatingChat(true);
    setCreateChatError(null);
    try {
      const res = await fetch(`${agentBase(agent.id)}/chats`, {
        method: 'POST',
        headers: { 'Content-Type': 'application/json' },
        body: '{}',
      });
      if (!res.ok) {
        let code = null;
        try { const body = await res.json(); code = body?.detail?.code || body?.code || null; } catch { /* no body */ }
        throw new AgentChatHttpError(res.status, code);
      }
      const chat = await res.json();
      if (!ask && activeAgentRef.current?.id !== agent.id) return null;
      if (ask && !activeAgentRef.current) { activeAgentRef.current = agent; setActiveAgent(agent); }
      // A list fetch that started before this create must not drop the new chat.
      chatsSeqRef.current += 1;
      setChatsLoading(false);
      const next = commitChats(prev => [chat, ...prev.filter(c => c.id !== chat.id)]);
      if (ask) writeAskAiCache(user.user_id, next);
      setThreadEmpty(false);
      setSendBlocked(false);
      setChatNotice(null);
      messageCacheRef.current.set(chat.id, []);
      historySeqRef.current += 1;
      setHistoryLoading(false);
      setHistoryError(null);
      activeChatRef.current = chat.id;
      setActiveChatId(chat.id);
      writeLastChat(user.user_id, agent.id, chat.id);
      setAgentMessages([]);
      connectAgentWS(agent.id, chat.id);
      return chat;
    } catch (err) {
      console.error('Failed to create agent chat:', err);
      // Current chat stays active; no chat is invented client-side.
      setCreateChatError(createChatErrorMessage(err, agent.name || 'this assistant', undefined, ask));
      return null;
    } finally {
      setCreatingChat(false);
    }
  }, [user, creatingChat, connectAgentWS, agentBase, commitChats, setThreadEmpty, setSendBlocked]);

  // ── Rename / delete (Ask AI) ──────────────────────────────────────────────
  // Nothing changes locally until the server confirms. Both resolve
  // { ok: true } or { ok: false, reason, message }; reason is 'not_found',
  // 'invalid', 'error' or 'busy' (a change to this chat is already running).

  const mutateChat = useCallback(async (chatId, init, failedMessage, onSuccess) => {
    if (!user || !chatId) return { ok: false, reason: 'error', message: failedMessage };
    if (mutatingRef.current.has(chatId)) return { ok: false, reason: 'busy', message: null };
    mutatingRef.current.add(chatId);
    let notFound = false;
    try {
      const res = await fetch(`${agentBase(ASK_AI_AGENT.id)}/chats/${encodeURIComponent(chatId)}`, init);
      if (res.status === 404) {
        notFound = true;
        return { ok: false, reason: 'not_found', message: CHAT_GONE_MESSAGE };
      }
      if (res.status === 422) {
        let detail = null;
        try { detail = (await res.json())?.detail; } catch { /* no body */ }
        return { ok: false, reason: 'invalid', message: chatTitleErrorMessage(detail?.code, detail?.max_length) };
      }
      if (!res.ok) throw new AgentChatHttpError(res.status);
      await onSuccess(res);
      return { ok: true };
    } catch (err) {
      console.error('Failed to change agent chat:', err);
      return { ok: false, reason: 'error', message: failedMessage };
    } finally {
      mutatingRef.current.delete(chatId);
      if (notFound) refreshChats();
    }
  }, [user, agentBase, refreshChats]);

  // Applies a confirmed list change and discards list fetches started before it.
  const applyChatMutation = useCallback((change) => {
    chatsSeqRef.current += 1;
    setChatsLoading(false);
    const next = commitChats(change);
    writeAskAiCache(user.user_id, next);
    return next;
  }, [user, commitChats]);

  const renameChat = useCallback((chatId, title) => mutateChat(
    chatId,
    { method: 'PATCH', headers: { 'Content-Type': 'application/json' }, body: JSON.stringify({ title }) },
    CHAT_RENAME_FAILED_MESSAGE,
    async (res) => {
      const chat = await res.json();
      if (typeof chat?.title !== 'string') throw new Error('Rename returned no chat');
      applyChatMutation(prev => prev.map(c => (c.id === chatId ? { ...c, ...chat, id: chatId } : c)));
    },
  ), [mutateChat, applyChatMutation]);

  const deleteChat = useCallback((chatId) => mutateChat(
    chatId,
    { method: 'DELETE' },
    CHAT_DELETE_FAILED_MESSAGE,
    () => {
      const next = applyChatMutation(prev => prev.filter(c => c.id !== chatId));
      setCreateChatError(null); // a slot is free
      goneRef.current.add(chatId);
      forgetChat(chatId);
      // Judged now, not at click time. A closed thread opens and connects nothing.
      const agent = activeAgentRef.current;
      if (!agent || activeChatRef.current !== chatId) return;
      setChatNotice(null);
      disconnectAgentWS();
      if (next.length) activateChat(agent, next[0].id);
      else enterEmptyState();
    },
  ), [mutateChat, applyChatMutation, forgetChat, disconnectAgentWS, activateChat, enterEmptyState]);

  const retryHistory = useCallback(() => {
    const agent = activeAgentRef.current;
    if (agent) loadHistory(agent.id, activeChatRef.current);
  }, [loadHistory]);

  const clearChatErrors = useCallback(() => {
    setCreateChatError(null);
    setHistoryError(null);
    setChatNotice(null);
  }, []);

  const resetChatState = useCallback(() => {
    chatsSeqRef.current += 1;
    historySeqRef.current += 1;
    openSeqRef.current += 1;
    activeChatRef.current = null;
    messageCacheRef.current = new Map();
    goneRef.current = new Set();
    lastSentRef.current = new Map();
    setThreadEmpty(false);
    setSendBlocked(false);
    setChatNotice(null);
    setRestoredDraft(null);
    // Ask AI's chat list outlives any one open thread (it is the Messages
    // section), so only the per-thread state resets there.
    if (!askAiRef.current) {
      commitChats([]);
      setChatsLoaded(false);
      setChatsError(null);
    }
    setChatsLoading(false);
    setActiveChatId(null);
    setCreateChatError(null);
    setHistoryError(null);
    setHistoryLoading(false);
  }, [commitChats, setThreadEmpty, setSendBlocked]);

  // ── Open / close ──────────────────────────────────────────────────────────

  const openAgentChat = useCallback(async (agent, preferredChatId = null) => {
    activeAgentRef.current = agent;
    setActiveAgent(agent);
    setAgentMessages([]);
    resetChatState();

    if (!multiChatRef.current) {
      // Legacy single flat chat: unchanged (no chat_id, no chat UI).
      try {
        const res = await fetch(`${API}/agent/${user.user_id}/${agent.id}/messages`);
        if (res.ok) {
          const data = await res.json();
          setAgentMessages(mapHistory(data));
        }
      } catch (err) {
        console.error('Failed to load agent chat history:', err);
        message.error('Could not load that conversation. Check your connection and try again.');
      }
      connectAgentWS(agent.id);
      return;
    }

    const ask = askAiRef.current;
    // Ask AI: an old socket must not take sends while the list loads.
    if (ask) disconnectAgentWS();
    const opened = openSeqRef.current;
    // Something else (a create, a newer open) may take over while this waits.
    const superseded = () => ask && (openSeqRef.current !== opened || !!activeChatRef.current);
    const result = ask
      ? await loadChatListSettled(agent, () => !superseded())
      : await loadChatList(agent);
    if (activeAgentRef.current?.id !== agent.id || superseded()) return;
    if (result.status !== 'ok') {
      // List failed: chatsError is set. Absent chat_id is the server's default
      // chat, so history and sends still work without inventing a chat.
      await activateChat(agent, null);
      return;
    }
    const { list } = result;
    if (ask && !list.length) {
      enterEmptyState();
      return { empty: true };
    }
    const wanted = preferredChatId && list.some(c => c.id === preferredChatId) ? preferredChatId : null;
    await activateChat(agent, wanted || pickInitialChatId(list, readLastChat(user.user_id, agent.id)));
  }, [user, resetChatState, loadChatList, loadChatListSettled, activateChat, enterEmptyState, disconnectAgentWS, connectAgentWS]);

  const closeAgentChat = useCallback(() => {
    activeAgentRef.current = null;
    setActiveAgent(null);
    setAgentMessages([]);
    resetChatState();
    disconnectAgentWS();
  }, [disconnectAgentWS, resetChatState]);

  // ── Send ──────────────────────────────────────────────────────────────────

  // Returns false when nothing was sent, so the composer keeps its text.
  const sendAgentMessage = useCallback((content) => {
    if (!agentWsRef.current || agentWsRef.current.readyState !== 1) return false;
    if (sendBlockedRef.current || threadEmptyRef.current) return false;
    const chatId = multiChatRef.current ? activeChatRef.current : null;
    const frame = chatId ? { content, chat_id: chatId } : { content };
    agentWsRef.current.send(JSON.stringify(frame));
    const bubble = { text: content, mine: true, timestamp: new Date().toISOString(), sender: '' };
    lastSentRef.current.set(chatId || LEGACY_CHAT_KEY, { content, bubble });
    setAgentMessages(prev => [...prev, bubble]);
    setPending(chatId || LEGACY_CHAT_KEY, true);
    return true;
  }, [setPending]);

  const clearRestoredDraft = useCallback(() => setRestoredDraft(null), []);

  // ── CRUD ──────────────────────────────────────────────────────────────────

  const createAgent = useCallback(async (role) => {
    if (!user) return null;
    const body = { user_id: user.user_id, chats: [], enabled: true };
    if (role) body.role = role;
    try {
      const res = await fetch(`${API}/agent/${user.user_id}`, {
        method: 'POST',
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify(body),
      });
      if (res.ok || res.status === 201) {
        const data = await res.json();
        await loadAgents();
        return { id: data.id, user_id: user.user_id, role: role || '', chats: [], enabled: true };
      }
      message.error('Could not create that agent. Please try again.');
    } catch (err) {
      console.error('Failed to create agent:', err);
      message.error('Could not create that agent. Check your connection and try again.');
    }
    return null;
  }, [user, loadAgents]);

  const updateAgent = useCallback(async (agentId, updates) => {
    if (!user) return false;
    try {
      const res = await fetch(`${API}/agent/${user.user_id}/${agentId}`, {
        method: 'PUT',
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify(updates),
      });
      if (res.ok) { await loadAgents(); return true; }
      message.error('Could not update that agent. Please try again.');
    } catch (err) {
      console.error('Failed to update agent:', err);
      message.error('Could not update that agent. Check your connection and try again.');
    }
    return false;
  }, [user, loadAgents]);

  const deleteAgent = useCallback(async (agentId) => {
    if (!user) return false;
    try {
      const res = await fetch(`${API}/agent/${user.user_id}/${agentId}`, { method: 'DELETE' });
      if (res.ok || res.status === 204) {
        setAgents(prev => prev.filter(a => a.id !== agentId));
        return true;
      }
      message.error('Could not delete that agent. Please try again.');
    } catch (err) {
      console.error('Failed to delete agent:', err);
      message.error('Could not delete that agent. Check your connection and try again.');
    }
    return false;
  }, [user]);

  const addHeartbeat = useCallback(async (agentId, heartbeat) => {
    if (!user) return false;
    try {
      const payload = askAiRef.current
        ? { user_id: user.user_id, ...heartbeat }
        : { agent_id: agentId, user_id: user.user_id, ...heartbeat };
      const res = await fetch(`${agentBase(agentId)}/heartbeat`, {
        method: 'POST',
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify(payload),
      });
      if (res.ok || res.status === 201) {
        await loadHeartbeats(agents);
        return true;
      }
      if (await handleBlockedResponse(res)) return false;
      message.error('Could not save that scheduled devotion. Please try again.');
    } catch (err) {
      console.error('Failed to add heartbeat:', err);
      message.error('Could not save that scheduled devotion. Check your connection and try again.');
    }
    return false;
  }, [user, agents, loadHeartbeats, agentBase]);

  // Task 20261013-session-call-live-transcript-summary (bounce 2): the server
  // answers {ok: true, deferred: true} (no note yet) while another paid
  // attendee still counts as present. A ghost attendee goes stale after 45 s,
  // so retry the same request a couple of times just past that window. The
  // retry timers live here (not in a component that unmounts on leave); if the
  // tab is closed they are simply lost. Retries are silent and never re-flush
  // the transcript tail (that happens before the first call).
  const postSummarize = useCallback(async (userId, agentId, sessionData, groupId) => {
    const base = askAiRef.current ? `${API}/ask-ai/${userId}` : `${API}/agent/${userId}/${agentId}`;
    const res = await fetch(`${base}/summarize`, {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({ session: sessionData, group_id: groupId }),
    });
    let deferred = false;
    if (res.ok) {
      try { deferred = (await res.json())?.deferred === true; } catch { deferred = false; }
    }
    return { res, deferred };
  }, []);

  const summarizeSession = useCallback(async (agentId, sessionData, groupId, onGenerated) => {
    if (!user) return false;
    const userId = user.user_id;
    try {
      const { res, deferred } = await postSummarize(userId, agentId, sessionData, groupId);
      if (!res.ok) {
        if (await handleBlockedResponse(res)) return false;
        message.error('Could not summarize that session. Please try again.');
        return false;
      }
      if (deferred) {
        let attempt = 0;
        const retry = () => {
          attempt += 1;
          setTimeout(async () => {
            try {
              const r = await postSummarize(userId, agentId, sessionData, groupId);
              if (!r.res.ok) return;                       // non-retryable: give up silently
              if (r.deferred) {
                if (attempt < SUMMARIZE_DEFER_MAX_RETRIES) retry();
                return;
              }
              if (typeof onGenerated === 'function') onGenerated();
            } catch { /* network error on a silent retry: give up */ }
          }, SUMMARIZE_DEFER_RETRY_MS);
        };
        retry();
      }
      return true;
    } catch (err) {
      console.error('Failed to summarize session:', err);
      message.error('Could not summarize that session. Check your connection and try again.');
    }
    return false;
  }, [user, postSummarize]);

  // Thinking reflects only the active chat.
  const agentThinking = pendingChats.has(activeChatId || LEGACY_CHAT_KEY);

  return {
    agents, agentMessages, activeAgent, agentThinking, agentWsRef,
    multiChat, chats, chatsLoaded, chatsLoading, chatsError, activeChatId,
    createChatError, creatingChat, historyError, historyLoading,
    selectChat, createChat, refreshChats, retryHistory, clearChatErrors,
    heartbeats, pendingNotifications,
    loadAgents, loadHeartbeats, openAgentChat, closeAgentChat, sendAgentMessage,
    createAgent, updateAgent, deleteAgent, addHeartbeat, summarizeSession,
    renameChat, deleteChat, chatEmpty: threadEmpty, sendBlocked, chatNotice, restoredDraft, clearRestoredDraft,
  };
}
