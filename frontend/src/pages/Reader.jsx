import React, { useEffect, useLayoutEffect, useState, useRef, useCallback, useMemo } from 'react';
import { peekGroupToOpen, takeGroupToOpen } from '../lib/pendingInvite.js';
import { useSearchParams, useNavigate } from 'react-router-dom';
import { useOpenDmFromRoute } from '../hooks/useOpenDmFromRoute.js';
import { Layout } from 'antd';
import { DockviewReact } from 'dockview-react';

import AppNav           from '../components/AppNav.jsx';
import AppBloom         from '../components/AppBloom.jsx';
import SessionCreator  from '../components/SessionCreator.jsx';
import Seo               from '../components/Seo.jsx';

import BibleReaderPanelComponent from '../components/panels/BibleReaderPanel.jsx';
import NotesPanelComponent       from '../components/panels/NotesPanel.jsx';
import HighlightsPanelComponent  from '../components/panels/HighlightsPanel.jsx';
import MessagingPanelComponent   from '../components/panels/MessagingPanel.jsx';
import AgentChatPanelComponent   from '../components/panels/AgentChatPanel.jsx';
import ReaderDockRail             from '../components/panels/ReaderDockRail.jsx';
import {
  BibleReaderPanelContext, NotesPanelContext, HighlightsPanelContext,
  MessagingPanelContext, AgentChatPanelContext,
} from '../context/ReaderPanelContexts.jsx';
import {
  PANEL_IDS, loadSavedLayout, buildDefaultLayout, saveLayout, reopenPanel,
} from '../lib/readerDockLayout.js';

import { useAuth }        from '../context/AuthContext.jsx';
import { useCapabilities } from '../hooks/useCapabilities.js';
import ShareToChatModal from '../components/ShareToChatModal.jsx';
import { useChatShare } from '../hooks/useChatShare.js';
import { canShareToThreads } from '../lib/threadShare.js';
import { SharedVerseWidget, SharedNoteCard } from '../components/SharedObjects.jsx';
import { SHARED_FEATURE, verseAttachment, noteAttachment } from '../lib/sharedObjects.js';
import { stripHtml } from '../components/RichText.jsx';
import { useAgentChat }  from '../hooks/useAgentChat.js';
import { ASK_AI_AGENT } from '../lib/agentChats.js';
import { useBible }       from '../hooks/useBible.js';
import { useHighlights }  from '../hooks/useHighlights.js';
import { useNotes }       from '../hooks/useNotes.js';
import { useMessaging }   from '../hooks/useMessaging.js';
import { useSessions }    from '../hooks/useSessions.js';
import { CallFeaturesContext } from '../context/CallFeaturesContext.jsx';
import { useBookmarks }   from '../hooks/useBookmarks.js';

// Registered once — dockview looks panels up by this id, matching PANEL_IDS.
const PANEL_COMPONENTS = {
  [PANEL_IDS.BIBLE]:      BibleReaderPanelComponent,
  [PANEL_IDS.NOTES]:      NotesPanelComponent,
  [PANEL_IDS.HIGHLIGHTS]: HighlightsPanelComponent,
  [PANEL_IDS.MESSAGING]:  MessagingPanelComponent,
  [PANEL_IDS.AGENT_CHAT]: AgentChatPanelComponent,
};

// Edge drop zones (drag a tab to the left/right/bottom/top of the workspace to
// dock it there as its own group). Explicit pixel sizes so the zones are wide
// enough to hit and the preview shows a real dock-sized region.
const DOCK_EDGE_DROP_MODEL = {
  size:           { value: 280, type: 'pixels' },
  activationSize: { value: 56,  type: 'pixels' },
};

// ── Main Reader ───────────────────────────────────────────────────────────────
// Desktop-only. Mobile devices are turned away before this ever mounts (see
// MobileBlockGate in App.jsx) — this used to also carry a parallel mobile
// bottom-tab-bar/overlay layout (dockview doesn't work in a hidden/zero-size
// container), which is why some of the state below only ever fed the desktop
// dockview panels even though a couple of hooks still read a bit oddly.

export default function Reader() {
  const { user } = useAuth();
  const [searchParams, setSearchParams] = useSearchParams();

  const {
    loading, loadError, curBook, curChapter,
    chapterHTML, verseNums, books,
    loadBible, setBook, setChapter, chapterCount, verseCount, getPreamble,
    setChapterRenderedCallback,
  } = useBible();

  const [curVerse,       setCurVerse]       = useState(null);

  const {
    localHl, groupHighlights, groupUsernames,
    loadHighlights, applyHighlights,
    setHighlight, clearHighlight,
    loadGroupHighlights, clearGroupHighlights,
  } = useHighlights({ user, curBook, curChapter });

  const {
    allNotes, groupNotes, currentGroupId, groups, groupLoading,
    filteredNotes, filteredGroup, filterActive,
    loadNotes, loadGroups, selectGroup,
    saveNote, deleteNote, postReply, loadDetailReplies,
    noteCharInfo, loadNoteCharLimit,
    applyFilter, clearFilter,
  } = useNotes({ user, curBook, curChapter, vsValue: curVerse });

  const {
    friends, groups: msgGroups, currentContact, messages, groupMembers,
    wsRef,
    connectWS, disconnectWS, setOnSessionSignal,
    loadContacts, openChat, closeChat, sendMessage, retryFailedMessage,
    addFriend, removeFriend, createGroup, updateGroup, leaveGroup,
    reportUser, blockUser,
    requestUploadUrl, uploadToS3, searchGifs, browseGifs,
    applyGroupChange, dropGroup, addGroupMembers,
    olderPage, loadOlder,
    threadView, threadMessages, threadPage, threadLoad, restoredDraft,
    openThread, closeThread, retryThread, loadOlderThread, startThread, sendThreadMessage,
    deleteMessage, restoreMessage, toggleReaction,
    pinList, pinsEnabled, loadPins, loadMorePins, togglePin, unpinFromList, ensureMessageLoaded,
  } = useMessaging({ user });

  const {
    sessions, activeSessionId, talkingUserId,
    showCreator, editingSession,
    openCreator, closeCreator,
    loadSessions, createSession, updateSession, deleteSession,
    joinSession, leaveSession,
    joinError, clearJoinError,
    handleSignal,
    videoEnabled, videoTiles, toggleVideo, bindVideoTile,
    muted, toggleMute,
    sharePhase, contentTile, shareNotice, meetingPresence, transcriptionActive,
    startScreenShare, stopScreenShare, clearShareNotice,
    rooms: callRooms,
  } = useSessions({ user, wsRef, currentContact });

  // Flag `agent_chats` (capability, fails closed): multiple chats per agent.
  const agentCaps = useCapabilities();
  const askAiEnabled = !!user && !!agentCaps?.isEnabled?.('ask_ai_default_agent');
  // Ask AI implies multi-chat (the server treats the two flags the same way).
  const agentChatsEnabled = askAiEnabled || (!!user && !!agentCaps?.isEnabled?.('agent_chats'));

  const {
    agents, agentMessages, activeAgent, agentThinking,
    loadAgents, openAgentChat, closeAgentChat, sendAgentMessage,
    createAgent, summarizeSession,
    chats, chatsLoading, chatsError, activeChatId, createChatError, creatingChat,
    historyError, historyLoading,
    selectChat, createChat, refreshChats, retryHistory, clearChatErrors,
    renameChat, deleteChat, chatEmpty, sendBlocked, chatNotice, restoredDraft: agentDraft, clearRestoredDraft,
  } = useAgentChat({ user, onNoteSaved: loadNotes, multiChat: agentChatsEnabled, askAi: askAiEnabled });

  const { bookmarks, loadBookmarks, addBookmark, removeBookmark } = useBookmarks({ user });

  const [contactsLoaded, setContactsLoaded] = useState(false);

  // Warm Reader-scoped canvas (design-notes.md §8.1, bounce revision) — the
  // `page-reader` class is what paints the color underneath the fixed
  // AppBloom/grain layers (position: fixed, so they composite over
  // whatever body's own background is); global.css's
  // `[data-theme="dark"] body.page-reader` rule reads this class to warm
  // --bg-page/--bg-page-2 for this route only, leaving every other route's
  // --bg-page untouched. Mount/unmount effect so the class never leaks past
  // this page.
  useEffect(() => {
    document.body.classList.add('page-reader');
    return () => document.body.classList.remove('page-reader');
  }, []);

  // Dockview (desktop) — api ref + layout persistence bookkeeping.
  const dockviewApiRef  = useRef(null);
  const disposableRef   = useRef(null);
  const saveTimerRef    = useRef(null);
  // Left dock rail (item 3) — which panel ids are currently present in the
  // live layout, and which one is active/visible; kept as component state
  // (rather than read imperatively) so the rail re-renders on every
  // dockview panel add/remove/activate. railDisposablesRef holds the three
  // DockviewApi subscriptions this drives, disposed alongside the existing
  // layout-change one on unmount/re-ready.
  // Per-user layout record key (null -> guest). Read through a ref so the
  // stable dockview callbacks always see the current user.
  const layoutUserId = user?.user_id ?? null;
  const layoutUserRef = useRef(layoutUserId);
  layoutUserRef.current = layoutUserId;
  const handleRailSelectRef = useRef(null);
  const [openPanelIds, setOpenPanelIds]   = useState(() => new Set());
  const [activePanelId, setActivePanelId] = useState(null);
  const railDisposablesRef = useRef([]);

  // ── Init ────────────────────────────────────────────────────────────────────
  useEffect(() => {
    loadBible().then(data => {
      if (!data) return;
      const book  = searchParams.get('book');
      const chNum = parseInt(searchParams.get('ch') || '') || null;
      const vsNum = parseInt(searchParams.get('vs') || '') || null;
      if (book && data[book]) {
        // Deep-link from URL params (e.g. verse navigation from sessions)
        setBook(book);
        setChapter(chNum || 1, book, data);
        if (vsNum) setCurVerse(vsNum);
      } else {
        // Restore last visited position, fall back to Genesis 1
        try {
          const saved = JSON.parse(localStorage.getItem('fs_bible_pos') || 'null');
          if (saved?.book && data[saved.book]) {
            setBook(saved.book);
            setChapter(saved.chapter || 1, saved.book, data);
            return;
          }
        } catch {}
        const firstBook = Object.keys(data)[0];
        setBook(firstBook);
        setChapter(1, firstBook, data);
      }
    });
  }, []);

  useEffect(() => {
    if (user) { loadHighlights(); loadNotes(); loadGroups(); loadBookmarks(); connectWS(); loadAgents(); }
    return () => disconnectWS();
  }, [user]);

  // Ask AI: capabilities can arrive after the first load, so (re)load the
  // single assistant and the chat list once the flag is known to be on. A
  // failed refresh keeps the saved list (see useAgentChat.refreshChats).
  useEffect(() => {
    if (user && askAiEnabled) { loadAgents(); refreshChats(); }
  }, [user, askAiEnabled]);

  useEffect(() => { setOnSessionSignal(handleSignal); }, [setOnSessionSignal, handleSignal]);

  // Restore last selected notes group once the groups list is loaded
  const groupRestoredRef = useRef(false);
  useEffect(() => {
    if (!user || groups.length === 0 || groupRestoredRef.current) return;
    groupRestoredRef.current = true;
    try {
      const saved = localStorage.getItem('fs_notes_group');
      if (saved && groups.find(g => g.id === saved)) {
        handleGroupChange(saved);
      } else if (saved) {
        try { localStorage.removeItem('fs_notes_group'); } catch {}
      }
    } catch {}
  }, [user, groups]);

  useEffect(() => {
    if (!curBook) return;
    const params = { book: curBook };
    if (curChapter) params.ch = curChapter;
    if (curVerse)   params.vs = curVerse;
    setSearchParams(params, { replace: true });
  }, [curBook, curChapter, curVerse]);

  useEffect(() => { setChapterRenderedCallback(() => loadHighlights()); }, [setChapterRenderedCallback, loadHighlights]);

  // Disable browser scroll restoration so it can't fight our programmatic scrolls
  useEffect(() => {
    if ('scrollRestoration' in history) history.scrollRestoration = 'manual';
  }, []);

  // Scroll to top synchronously before paint whenever a new chapter loads without a target verse.
  useLayoutEffect(() => {
    if (!chapterHTML || curVerse) return;
    const root = document.getElementById('root');
    if (root) root.scrollTop = 0;
  }, [chapterHTML]);

  // Scroll to a specific verse after paint (needs the element in the DOM first)
  useEffect(() => {
    if (!chapterHTML || !curVerse) return;
    const el = document.getElementById(`vs${curVerse}`);
    if (!el) return;
    const root = document.getElementById('root');
    const offset = el.getBoundingClientRect().top + (root ? root.scrollTop : window.scrollY) - 120;
    if (root) root.scrollTop = offset;
    else window.scrollTo({ top: offset, behavior: 'smooth' });
  }, [chapterHTML]);

  // Clean up the dockview layout-change + rail subscriptions on unmount.
  useEffect(() => {
    return () => {
      disposableRef.current?.dispose();
      railDisposablesRef.current.forEach(d => d?.dispose());
      if (saveTimerRef.current) clearTimeout(saveTimerRef.current);
    };
  }, []);

  // ── Handlers ────────────────────────────────────────────────────────────────
  const handleNavigate = useCallback((book, ch) => {
    setBook(book);
    setChapter(ch, book, null);
    setCurVerse(null);
  }, [setBook, setChapter]);

  const handleNavigateVerse = useCallback((book, ch, vs) => {
    setBook(book);
    setChapter(ch, book, null);
    setCurVerse(vs);
  }, [setBook, setChapter]);

  const getChapterCount = useCallback((book) => chapterCount(book, null), [chapterCount]);

  const handlePrev = useCallback(() => { if (curChapter > 1) { setChapter(curChapter - 1, null, null); setCurVerse(null); } }, [curChapter, setChapter]);
  const handleNext = useCallback(() => { const mx = chapterCount(curBook, null); if (curChapter < mx) { setChapter(curChapter + 1, null, null); setCurVerse(null); } }, [curBook, curChapter, chapterCount, setChapter]);

  const handleGroupChange = useCallback(async (groupId) => {
    await selectGroup(groupId, async (gid) => { if (gid) await loadGroupHighlights(gid); else clearGroupHighlights(); });
  }, [selectGroup, loadGroupHighlights, clearGroupHighlights]);

  const handleLoadContacts = useCallback(async () => { await loadContacts(); setContactsLoaded(true); }, [loadContacts]);

  const handleOpenChat = useCallback(async (contact) => {
    closeAgentChat();
    await openChat(contact);
    loadSessions(contact);
  }, [openChat, loadSessions, closeAgentChat]);

  const handleCloseChat = useCallback(() => { closeChat(); }, [closeChat]);
  const navigate = useNavigate();
  const handleViewProfile = useCallback((id) => navigate(`/profile/${encodeURIComponent(id)}`), [navigate]);
  useOpenDmFromRoute({ loaded: contactsLoaded, onLoad: handleLoadContacts, friends, onOpen: handleOpenChat });

  // Task 20260929-group-invite-links: after joining via a link the join page
  // leaves a one-shot group id; open that group's chat once the contact list
  // (which now includes it) has loaded. If it never shows up, drop the intent
  // rather than opening anything else.
  useEffect(() => {
    const gid = peekGroupToOpen();
    if (!gid) return;
    if (!contactsLoaded) { handleLoadContacts(); return; }
    const g = msgGroups?.[gid];
    takeGroupToOpen();
    if (g) handleOpenChat({ id: gid, name: g.title || gid.slice(0, 8), type: 'group', toUsers: g.users || [], group_id: gid, photoUrl: g.photoUrl || null });
  }, [contactsLoaded, msgGroups, handleLoadContacts, handleOpenChat]);

  const handleOpenAgent = useCallback(async (agent) => {
    closeChat();
    await openAgentChat(agent);
  }, [openAgentChat, closeChat]);

  const handleCloseAgent = useCallback(() => { closeAgentChat(); }, [closeAgentChat]);

  const handleNewAgent = useCallback(async () => {
    const agent = await createAgent();
    if (agent) await handleOpenAgent(agent);
  }, [createAgent, handleOpenAgent]);

  // Ask AI: open the assistant (optionally a specific chat) in the Agent Chat
  // dock panel, or start a new chat when asked.
  const handleOpenAskAi = useCallback(async (chatId = null) => {
    closeChat();
    handleRailSelectRef.current?.(PANEL_IDS.AGENT_CHAT);
    await openAgentChat(ASK_AI_AGENT, typeof chatId === 'string' ? chatId : null);
  }, [openAgentChat, closeChat]);

  // "Start a chat": open the latest chat, or create one when there are none.
  const handleStartAskAi = useCallback(async () => {
    closeChat();
    handleRailSelectRef.current?.(PANEL_IDS.AGENT_CHAT);
    const opened = await openAgentChat(ASK_AI_AGENT);
    if (opened?.empty) await createChat();
  }, [openAgentChat, createChat, closeChat]);

  const handleNewAskAiChat = useCallback(async () => {
    closeChat();
    handleRailSelectRef.current?.(PANEL_IDS.AGENT_CHAT);
    await createChat();
  }, [createChat, closeChat]);

  const handleLeaveSession = useCallback(async () => {
    const session = sessions.find(s => s.id === activeSessionId);
    await leaveSession();
    if (session?.summarize) {
      // Ask AI: the lone assistant is always on and the server resolves it.
      const enabledAgent = askAiEnabled ? ASK_AI_AGENT : agents.find(a => a.enabled !== false);
      if (enabledAgent) {
        const groupId = currentContact?.group_id || currentContact?.id || '';
        await summarizeSession(enabledAgent.id, session, groupId, loadNotes);
        loadNotes();
      }
    }
  }, [sessions, activeSessionId, leaveSession, agents, askAiEnabled, currentContact, summarizeSession, loadNotes]);

  // ── Dockview (desktop) ────────────────────────────────────────────────────────
  const handleDockviewReady = useCallback((event) => {
    const api = event.api;
    dockviewApiRef.current = api;
    const loaded = loadSavedLayout(api, layoutUserRef.current);
    if (!loaded) buildDefaultLayout(api);

    disposableRef.current?.dispose();
    disposableRef.current = api.onDidLayoutChange(() => {
      if (saveTimerRef.current) clearTimeout(saveTimerRef.current);
      saveTimerRef.current = setTimeout(() => saveLayout(api, layoutUserRef.current), 400);
    });

    // Left dock rail (item 3) — mirror the live layout's open panels +
    // active panel into React state so the rail re-renders on every add/
    // remove/activate. Synced once eagerly (covers the just-loaded/built
    // layout) plus on every subsequent lifecycle event.
    const syncOpenPanels = () => setOpenPanelIds(new Set(api.panels.map(p => p.id)));
    syncOpenPanels();
    setActivePanelId(api.activePanel?.id ?? null);
    railDisposablesRef.current.forEach(d => d?.dispose());
    railDisposablesRef.current = [
      api.onDidAddPanel(syncOpenPanels),
      api.onDidRemovePanel(syncOpenPanels),
      api.onDidActivePanelChange((e) => setActivePanelId(e?.panel?.id ?? null)),
    ];
  }, []);

  // Rail icon click: activate the panel if it's already open (including a
  // backgrounded tab, e.g. Highlights/Messages tabbed behind Notes), else
  // reopen it in a sensible default position — this single entry point
  // satisfies both "reveal" and "reopen" per the request's own framing
  // ("when a user exits from one tab, they can pull it back up").
  const handleRailSelect = useCallback((id) => {
    const api = dockviewApiRef.current;
    if (!api) return;
    const panel = api.getPanel(id);
    if (panel) panel.api.setActive();
    else reopenPanel(api, id, layoutUserRef.current);
  }, []);
  handleRailSelectRef.current = handleRailSelect;

  // ── Send in chat (task 20261012-share-verses-notes-in-chat) ────────────────
  // Fails closed: with the server flag off no entry point is offered. The
  // picker opens the chosen chat, then sends once its history has loaded (an
  // earlier send would be wiped by the history replace).
  const caps = useCapabilities();
  const shareEnabled = !!user && ((caps && caps.features) || {})[SHARED_FEATURE] === true;
  const [shareReq, setShareReq] = useState(null); // { attachment, preview }

  const requestVerseShare = useCallback((book, chapter, verse) => {
    if (!contactsLoaded) handleLoadContacts();
    const raw = (typeof document !== 'undefined' && document.getElementById(`vs${verse}`)?.textContent) || '';
    const text = raw.replace(/^\s*\d+\s*/, '').trim();
    setShareReq({
      attachment: verseAttachment(book, chapter, verse),
      preview: (
        <SharedVerseWidget
          message={{ mine: true, attachmentMeta: { book, chapter, verse, reference: `${book} ${chapter}:${verse}`, text } }}
        />
      ),
    });
  }, [contactsLoaded, handleLoadContacts]);

  const requestNoteShare = useCallback((noteId, note) => {
    if (!contactsLoaded) handleLoadContacts();
    setShareReq({
      attachment: noteAttachment(noteId),
      preview: (
        <SharedNoteCard
          message={{
            mine: true,
            attachmentMeta: {
              note_id: noteId, title: note?.title || '', preview: stripHtml(note?.text || '').slice(0, 160),
              timestamp: note?.created_at || note?.timestamp || '', is_group_note: !!currentGroupId,
            },
          }}
        />
      ),
    });
  }, [contactsLoaded, handleLoadContacts, currentGroupId]);

  const performShare = useChatShare({
    shareReq, setShareReq, onOpenChat: handleOpenChat, onShowMessaging: () => handleRailSelect(PANEL_IDS.MESSAGING),
    currentContact, sendMessage, openThread, threadView, threadLoad, sendThreadMessage,
  });

  // ── Derived ─────────────────────────────────────────────────────────────────
  const preamble = getPreamble(curBook, null);
  const chCount  = chapterCount(curBook, null);
  const notesData = { all: allNotes, filtered: filteredNotes, group: groupNotes, filteredGroup };

  // ── Desktop dockview panel context values ────────────────────────────────────
  const bibleReaderPanelValue = useMemo(() => ({
    user, curBook, curChapter, curVerse,
    books, chapterHTML, loading, loadError, preamble,
    getChapterCount, verseCount,
    onNavigate: handleNavigate, onPrev: handlePrev, onNext: handleNext,
    onVerseSelected: setCurVerse,
    applyHighlights, setHighlight, clearHighlight,
    bookmarks, addBookmark, removeBookmark,
    onShareVerse: shareEnabled ? requestVerseShare : undefined,
    askAiEnabled,
  }), [askAiEnabled, shareEnabled, requestVerseShare, user, curBook, curChapter, curVerse, books, chapterHTML, loading, loadError, preamble,
       getChapterCount, verseCount, handleNavigate, handlePrev, handleNext,
       applyHighlights, setHighlight, clearHighlight, bookmarks, addBookmark, removeBookmark]);

  const notesPanelValue = useMemo(() => ({
    user, currentGroupId, groups, onGroupChange: handleGroupChange, onNavigateVerse: handleNavigateVerse,
    notesData, groupLoading, filterActive,
    saveNote, deleteNote, postReply, loadDetailReplies,
    noteCharInfo, loadNoteCharLimit,
    applyFilter, clearFilter,
    books, chapterCount: getChapterCount, verseCount,
    onShareNote: shareEnabled ? requestNoteShare : undefined,
  }), [shareEnabled, requestNoteShare, noteCharInfo, loadNoteCharLimit, user, currentGroupId, groups, handleGroupChange, handleNavigateVerse, notesData, groupLoading,
       filterActive, saveNote, deleteNote, postReply, loadDetailReplies, applyFilter, clearFilter,
       books, getChapterCount, verseCount]);

  const highlightsPanelValue = useMemo(() => ({
    user, currentGroupId, groups, onGroupChange: handleGroupChange, onNavigateVerse: handleNavigateVerse,
    localHl, groupHighlights, groupUsernames,
  }), [user, currentGroupId, groups, handleGroupChange, handleNavigateVerse, localHl, groupHighlights, groupUsernames]);

  const messagingPanelValue = useMemo(() => ({
    user, friends, groups: msgGroups, currentContact, messages, groupMembers,
    onOpen: handleOpenChat, onViewProfile: handleViewProfile, onBack: handleCloseChat,
    onAddFriend: addFriend, onRemoveFriend: removeFriend,
    onReportUser: reportUser, onBlockUser: blockUser,
    onCreateGroup: createGroup, onUpdateGroup: updateGroup, onLeaveGroup: leaveGroup,
    loaded: contactsLoaded, onLoad: handleLoadContacts, sendMessage,
    onRequestUploadUrl: requestUploadUrl, onUploadToS3: uploadToS3, onSearchGifs: searchGifs, onBrowseGifs: browseGifs,
    sessions, activeSessionId, talkingUserId,
    onJoinSession: joinSession, onLeaveSession: handleLeaveSession,
    joinError, onClearJoinError: clearJoinError,
    onOpenSessionCreator: () => openCreator(), onEditSession: openCreator, onDeleteSession: deleteSession,
    onNavigateVerse: handleNavigateVerse,
    videoEnabled, videoTiles, onToggleVideo: toggleVideo, bindVideoTile,
    muted, onToggleMute: toggleMute,
    onGroupChanged: (patch) => { if (currentContact) applyGroupChange(currentContact.id, patch); },
    onGroupGone: (contact) => { if (contact) dropGroup(contact.id); },
    olderPage, onLoadOlder: loadOlder,
    askAi: askAiEnabled ? {
      chats, loading: chatsLoading, error: chatsError, activeChatId: activeAgent ? activeChatId : null,
      creating: creatingChat, createError: createChatError,
      onOpenChat: handleOpenAskAi, onNewChat: handleNewAskAiChat, onRefresh: refreshChats,
      onClearCreateError: clearChatErrors,
      onRenameChat: renameChat, onDeleteChat: deleteChat,
    } : null,
    threadView, threadMessages, threadPage, threadLoad, restoredDraft,
    onOpenThread: openThread, onCloseThread: closeThread, onRetryThread: retryThread,
    onLoadOlderThread: loadOlderThread, onSendThreadMessage: sendThreadMessage,
    onStartThread: startThread, onDeleteMessage: deleteMessage, onRestoreMessage: restoreMessage,
    onAddGroupMembers: addGroupMembers, onRetryMessage: retryFailedMessage, onToggleReaction: toggleReaction,
    pins: {
      enabled: pinsEnabled, list: pinList, onLoad: loadPins, onLoadMore: loadMorePins,
      onToggle: togglePin, onUnpin: unpinFromList, ensureLoaded: ensureMessageLoaded,
    },
  }), [askAiEnabled, chats, chatsLoading, chatsError, activeChatId, activeAgent, creatingChat, createChatError,
       handleOpenAskAi, handleNewAskAiChat, refreshChats, clearChatErrors, renameChat, deleteChat, addGroupMembers, retryFailedMessage, toggleReaction, pinList, pinsEnabled, loadPins, loadMorePins, togglePin, unpinFromList, ensureMessageLoaded, threadView, threadMessages, threadPage, threadLoad, restoredDraft, openThread, closeThread, retryThread,
       loadOlderThread, sendThreadMessage, startThread, deleteMessage, restoreMessage,
       olderPage, loadOlder, applyGroupChange, dropGroup, user, friends, msgGroups, currentContact, messages, groupMembers, handleOpenChat, handleViewProfile, handleCloseChat,
       addFriend, removeFriend, reportUser, blockUser, createGroup, updateGroup, leaveGroup,
       contactsLoaded, handleLoadContacts, sendMessage, requestUploadUrl, uploadToS3, searchGifs, browseGifs,
       sessions, activeSessionId, talkingUserId,
       joinSession, handleLeaveSession, joinError, clearJoinError, openCreator, deleteSession, handleNavigateVerse,
       videoEnabled, videoTiles, toggleVideo, bindVideoTile, muted, toggleMute]);

  // Task 20261011-web-session-screenshare-rooms: live-call extras for
  // SessionCallScreen (gated again there by the server capabilities).
  const callFeaturesValue = useMemo(() => ({
    screenShare: {
      phase: sharePhase, remoteShare: contentTile, notice: shareNotice,
      start: startScreenShare, stop: stopScreenShare, clearNotice: clearShareNotice,
    },
    rooms: callRooms,
    meetingPresence,
    bindVideoTile,
    transcriptionActive,
  }), [sharePhase, contentTile, shareNotice, startScreenShare, stopScreenShare, clearShareNotice,
       callRooms, meetingPresence, bindVideoTile, transcriptionActive]);

  const agentChatPanelValue = useMemo(() => ({
    user, agents, agentMessages, activeAgent, agentThinking,
    onOpenAgent: handleOpenAgent, onCloseAgent: handleCloseAgent, onNewAgent: handleNewAgent,
    sendAgentMessage,
    askAi: askAiEnabled, onOpenAskAi: handleOpenAskAi, onStartAskAi: handleStartAskAi,
    onRenameChat: renameChat, onDeleteChat: deleteChat,
    chatEmpty, sendBlocked, chatNotice, restoredDraft: agentDraft, onDraftRestored: clearRestoredDraft,
    multiChat: agentChatsEnabled, chats, chatsLoading, chatsError, activeChatId,
    createChatError, creatingChat, historyError, historyLoading,
    onSelectChat: selectChat, onCreateChat: createChat, onRefreshChats: refreshChats,
    onRetryHistory: retryHistory, onClearChatErrors: clearChatErrors,
    curBook, curChapter, curVerse, allNotes, onNavigateVerse: handleNavigateVerse,
  }), [user, agents, agentMessages, activeAgent, agentThinking, handleOpenAgent, handleCloseAgent,
       handleNewAgent, sendAgentMessage, askAiEnabled, handleOpenAskAi, handleStartAskAi, renameChat, deleteChat,
       chatEmpty, sendBlocked, chatNotice, agentDraft, clearRestoredDraft, agentChatsEnabled, chats, chatsLoading, chatsError,
       activeChatId, createChatError, creatingChat, historyError, historyLoading,
       selectChat, createChat, refreshChats, retryHistory, clearChatErrors, curBook, curChapter, curVerse, allNotes, handleNavigateVerse]);

  return (
    <BibleReaderPanelContext.Provider value={bibleReaderPanelValue}>
    <Seo
      title="Reader — FellowScript"
      description="Read and highlight Scripture in FellowScript's distraction-free Bible reader."
      path="/reader"
      noindex
    />
    <NotesPanelContext.Provider value={notesPanelValue}>
    <HighlightsPanelContext.Provider value={highlightsPanelValue}>
    <MessagingPanelContext.Provider value={messagingPanelValue}>
    <CallFeaturesContext.Provider value={callFeaturesValue}>
    <AgentChatPanelContext.Provider value={agentChatPanelValue}>
      <Layout style={{ minHeight: '100vh', background: 'transparent', overflow: 'hidden' }}>
        <AppBloom variant="reader" />
        <AppNav />

        <ReaderDockRail
          openPanelIds={openPanelIds}
          activePanelId={activePanelId}
          onSelect={handleRailSelect}
        />
        <div className="reader-dock-container dockview-theme-abyss">
          <DockviewReact
            components={PANEL_COMPONENTS}
            onReady={handleDockviewReady}
            disableFloatingGroups
            dndEdges={DOCK_EDGE_DROP_MODEL}
          />
        </div>

        {shareReq && (
          <ShareToChatModal
            open
            onClose={() => setShareReq(null)}
            preview={shareReq.preview}
            friends={friends}
            groups={msgGroups}
            loaded={contactsLoaded}
            onSend={performShare}
            userId={user?.user_id}
            threadsEnabled={canShareToThreads(caps)}
          />
        )}

        <SessionCreator
          open={showCreator}
          editSession={editingSession}
          onClose={closeCreator}
          onCreate={createSession}
          onUpdate={updateSession}
          books={books}
          chapterCount={getChapterCount}
          verseCount={verseCount}
        />

      </Layout>
    </AgentChatPanelContext.Provider>
    </CallFeaturesContext.Provider>
    </MessagingPanelContext.Provider>
    </HighlightsPanelContext.Provider>
    </NotesPanelContext.Provider>
    </BibleReaderPanelContext.Provider>
  );
}
