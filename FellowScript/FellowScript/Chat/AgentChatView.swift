// SOURCE: hooks/useAgentChat.js (WebSocket chat, message rendering),
//         Reader.jsx (AgentChatPanel, msg-bubble-markdown styling)
// KEY STATE: messages, inputText, isThinking
// INTERACTIONS: send message via WebSocket, receive streamed response, markdown rendering
// DEPENDENCY: Theme.swift, Models.swift
//
// VISUAL: ported onto the "Ember Glass" language already established by
// ChatThreadView.swift (task 20260830-agent-chat-visual-parity-ios) — same
// custom in-body header (RoundIconButton + avatar-initial badge + identity
// label + bottom hairline), same whole-canvas ambient RadialGradient wash,
// same Reconnecting… pill, same Capsule composer + circular gold-gradient
// send button. Per-message bubbles (AgentMessageBubble), however, diverge
// from MessageGroupRow: task 20260831-agent-chat-header-removal dropped the
// per-message avatar badge and sender-name/time row entirely so message
// text can use the width that column reserved — sender identity now lives
// only in the accessibility label. The screen-level header intentionally
// omits the regular chat's "Schedule" pill (agent chats have no scheduling
// concept) — a plain two-element header (back + identity), not a truncated
// three-element one. Presentation-only: AgentChatViewModel's websocket/
// reconnect/send lifecycle is untouched.

import SwiftUI
import Combine

// ── Last-visited chat (client-side, per user + agent) ────────────────────────
// Stored in UserDefaults and validated against the fetched chat list on open
// (AgentChatViewModel.loadChats), so a stale id falls back to the most recent
// chat. Survives relaunch; no server field.
struct AgentLastVisitedChatStore {
    var defaults: UserDefaults = .standard

    private func key(_ userId: String, _ agentId: String) -> String {
        "agentLastChat.\(userId).\(agentId)"
    }
    func chatId(userId: String, agentId: String) -> String? {
        defaults.string(forKey: key(userId, agentId))
    }
    func set(_ chatId: String, userId: String, agentId: String) {
        defaults.set(chatId, forKey: key(userId, agentId))
    }
    /// Forgets the stored chat, only if it is `chatId`.
    func remove(_ chatId: String, userId: String, agentId: String) {
        guard self.chatId(userId: userId, agentId: agentId) == chatId else { return }
        defaults.removeObject(forKey: key(userId, agentId))
    }
}

// ── ViewModel (WebSocket + history) ──────────────────────────────────────────

@MainActor
final class AgentChatViewModel: ObservableObject {
    @Published var messages:   [FSAgentMessage] = []
    @Published var isThinking  = false
    // Multi-chat (flag `agent_chats`). `chats` is the server list (most recent
    // first); `activeChatId` is nil in legacy/flag-off mode, where the socket
    // and history calls behave exactly as before.
    @Published var chats: [FSAgentChat] = []
    @Published var activeChatId: String? = nil
    @Published var isLoadingChats = false
    @Published var chatsError: String? = nil
    @Published var isLoadingHistory = false
    @Published var isCreatingChat = false
    /// Surfaced as the "Couldn't Start Chat" alert.
    @Published var createChatError: String? = nil
    private(set) var chatsEnabled = false
    // Ask AI rename/delete (and a chat deleted elsewhere).
    /// A successful list was empty: no socket, no composer, no auto-create.
    @Published private(set) var hasNoChats = false
    /// The open chat is gone and no fallback is known yet.
    @Published private(set) var isSendBlocked = false
    /// "Chat Unavailable" alert.
    @Published var chatUnavailableNotice: String? = nil
    /// Text of a send the server rejected, for the composer to take back.
    @Published var restoredDraft: String? = nil
    private var isAskAi: Bool { agentId == FSAgent.askAiId }
    private var hasLoadedChats = false
    // Bumped by a successful create/rename/delete so older list fetches are dropped.
    private var chatsGeneration = 0
    private var mutatingChatIds = Set<String>()
    private var handledGoneIds = Set<String>()
    private var lastSent: [String: FSAgentMessage] = [:]
    // Chats with a send in flight; isThinking reflects the active chat only.
    private var pendingChats = Set<String>()
    private var service: DataServiceProtocol?
    private let lastVisited: AgentLastVisitedChatStore

    init(lastVisited: AgentLastVisitedChatStore = AgentLastVisitedChatStore()) {
        self.lastVisited = lastVisited
    }

    var activeChat: FSAgentChat? { chats.first { $0.id == activeChatId } }
    // Surfaced in the view as a small "Reconnecting…" banner, same pattern as
    // ChatThreadViewModel. Previously receiveLoop() only re-armed itself in
    // the `.success` branch of wsTask.receive — on `.failure` (dropped
    // connection, backgrounding, idle-timeout) the closure just returned and
    // the chat silently stopped receiving replies for the rest of the view's
    // lifetime with no reconnect attempt or visible error state (backend
    // step 11 finding #3).
    @Published var isConnected: Bool = true
    // Task 20261017-chat-ws-reconnect-stuck: handshake rejected as
    // unauthenticated (401/403); reconnect loop stopped, banner shown.
    @Published var sessionEnded: Bool = false
    // Set when a send fails outright (wsTask?.send's completion handler) so
    // the input bar can show the message wasn't delivered instead of just
    // silently clearing isThinking after the 30s timeout.
    @Published var sendError: String? = nil

    private var wsTask: URLSessionWebSocketTask?
    private var wsBase:   String = ""
    private var agentId:  String = ""
    private var userId:   String = ""
    private var reconnectAttempt = 0
    private var reconnectTask: Task<Void, Never>?
    // Set by disconnect() (view going away) so a `.failure` from that
    // intentional cancel doesn't trigger a reconnect loop.
    private var isDisconnecting = false

    func load(service: DataServiceProtocol, agentId: String, userId: String, chatsEnabled: Bool = false) async {
        self.service = service
        self.agentId = agentId
        self.userId  = userId
        self.chatsEnabled = chatsEnabled
        self.wsBase = service.wsBase
        isDisconnecting = false
        // A repeated load decides these again from a fresh list.
        hasNoChats = false
        isSendBlocked = false
        if chatsEnabled {
            var result = await fetchChatList()
            if isAskAi {
                // Superseded by a change made while loading: ask again.
                if case .stale = result { result = await fetchChatList() }
                if case .ok(let list) = result, list.isEmpty {
                    enterEmptyState()
                    return
                }
            }
            if case .ok(let list) = result { pickActiveChat(from: list) }
            if activeChatId != nil {
                await loadActiveHistory()
            } else {
                // Chat list unavailable: fall back to the legacy flat history
                // (the server maps it to the default chat). Nothing is
                // fabricated locally.
                messages = (try? await service.fetchAgentMessages(userId: userId, agentId: agentId)) ?? []
            }
            // The chat turned out to be gone: the fallback owns the socket.
            if isAskAi && (isSendBlocked || hasNoChats || wsTask != nil) { return }
        } else {
            messages = (try? await service.fetchAgentMessages(userId: userId, agentId: agentId)) ?? []
        }
        // The view may have gone away while this was loading.
        guard !isDisconnecting else { return }
        connectWebSocket(wsBase: service.wsBase, agentId: agentId, userId: userId)
    }

    private enum ChatListResult {
        case ok([FSAgentChat]), failed, stale
    }

    /// Fetches and applies the list. On failure the previously shown list is
    /// kept (preserve-cache). A result older than a local change is dropped.
    private func fetchChatList() async -> ChatListResult {
        guard let service else { return .failed }
        let generation = chatsGeneration
        isLoadingChats = true
        chatsError = nil
        defer { isLoadingChats = false }
        do {
            let fetched = try await service.fetchAgentChats(userId: userId, agentId: agentId)
            guard generation == chatsGeneration else { return .stale }
            chats = fetched
            hasLoadedChats = true
            return .ok(fetched)
        } catch {
            guard generation == chatsGeneration else { return .stale }
            chatsError = "Couldn't load chats"
            return .failed
        }
    }

    /// The stored last-visited id if it is still in the list, otherwise the
    /// most recent chat.
    private func pickActiveChat(from list: [FSAgentChat]) {
        if activeChatId == nil || !list.contains(where: { $0.id == activeChatId }) {
            let stored = lastVisited.chatId(userId: userId, agentId: agentId)
            activeChatId = list.first(where: { $0.id == stored })?.id ?? list.first?.id
            if let id = activeChatId { lastVisited.set(id, userId: userId, agentId: agentId) }
        }
    }

    /// Re-fetches the chat list and brings the open thread in line with it.
    func loadChats() async {
        guard case .ok(let list) = await fetchChatList() else { return }
        guard isAskAi else {
            pickActiveChat(from: list)
            return
        }
        if let active = activeChatId {
            if mutatingChatIds.contains(active) { return }
            if !list.contains(where: { $0.id == active }) {
                await chatGone(active, knownList: list)
            } else if isSendBlocked {
                await activate(active)
            }
        } else if isSendBlocked {
            await chatGone("", knownList: list)
        } else if list.isEmpty {
            enterEmptyState()
        } else {
            let stored = lastVisited.chatId(userId: userId, agentId: agentId)
            await activate(list.first(where: { $0.id == stored })?.id ?? list[0].id)
        }
    }

    private func loadActiveHistory() async {
        guard let service, let chatId = activeChatId else { return }
        isLoadingHistory = true
        defer { isLoadingHistory = false }
        do {
            let fetched = try await service.fetchAgentMessages(userId: userId, agentId: agentId, chatId: chatId)
            // A newer switch may have happened while this fetch was in flight.
            guard activeChatId == chatId else { return }
            messages = fetched
        } catch {
            guard activeChatId == chatId else { return }
            // Ask AI: a list without this chat means it was deleted.
            if isAskAi, case .ok(let list) = await fetchChatList(), !list.contains(where: { $0.id == chatId }) {
                await chatGone(chatId, knownList: list)
                return
            }
            guard activeChatId == chatId else { return }
            messages = []
            sendError = "Couldn't load this chat."
        }
        refreshThinking()
    }

    /// Make `chatId` the open chat on a fresh socket (after a fallback).
    private func activate(_ chatId: String) async {
        activeChatId = chatId
        lastVisited.set(chatId, userId: userId, agentId: agentId)
        messages = []
        isSendBlocked = false
        hasNoChats = false
        handledGoneIds.remove(chatId)
        refreshThinking()
        reconnectForActiveChat()
        await loadActiveHistory()
    }

    private func reconnectForActiveChat() {
        closeSocket()
        // Never reconnect for a view that has gone away.
        guard !isDisconnecting, !wsBase.isEmpty, !sessionEnded else { return }
        reconnectAttempt = 0
        connectWebSocket(wsBase: wsBase, agentId: agentId, userId: userId)
    }

    /// Intentional close: the task is dropped first, so its failure is ignored
    /// and no reconnect follows.
    private func closeSocket() {
        reconnectTask?.cancel()
        let task = wsTask
        wsTask = nil
        task?.cancel(with: .goingAway, reason: nil)
        isConnected = true
    }

    private func enterEmptyState() {
        closeSocket()
        activeChatId = nil
        messages = []
        pendingChats.removeAll()
        lastSent.removeAll()
        isThinking = false
        isSendBlocked = false
        isLoadingHistory = false
        hasNoChats = true
    }

    /// Drops everything held for a chat that no longer exists.
    private func forgetChat(_ chatId: String) {
        guard !chatId.isEmpty else { return }
        pendingChats.remove(chatId)
        lastSent[chatId] = nil
        lastVisited.remove(chatId, userId: userId, agentId: agentId)
    }

    /// The open Ask AI chat turned out to be deleted. Only a successful list
    /// decides where to go next. `chatId` is "" for a socket with no chat.
    func chatGone(_ chatId: String, knownList: [FSAgentChat]? = nil) async {
        guard isAskAi, (activeChatId ?? "") == chatId,
              !mutatingChatIds.contains(chatId), !handledGoneIds.contains(chatId) else { return }
        handledGoneIds.insert(chatId)
        pendingChats.remove(chatId)
        refreshThinking()
        closeSocket()
        isSendBlocked = true
        chatUnavailableNotice = AskAiChatCopy.gone
        let list: [FSAgentChat]
        if let knownList {
            list = knownList
        } else {
            var result = await fetchChatList()
            if case .stale = result { result = await fetchChatList() }
            guard case .ok(let fetched) = result else {
                handledGoneIds.remove(chatId)
                return
            }
            list = fetched
        }
        let stillListed = list.contains { $0.id == chatId }
        if chatId.isEmpty || stillListed { handledGoneIds.remove(chatId) }
        // A chat the server lists but rejects stays blocked: no reconnect loop.
        guard (activeChatId ?? "") == chatId, !stillListed else { return }
        forgetChat(chatId)
        if let next = list.first {
            await activate(next.id)
        } else {
            enterEmptyState()
        }
    }

    /// Switch to an existing chat from the Chats sheet.
    func selectChat(_ id: String) async {
        guard chatsEnabled, id != activeChatId || isSendBlocked,
              chats.contains(where: { $0.id == id }) else { return }
        chatUnavailableNotice = nil
        if isSendBlocked {
            await activate(id)
            return
        }
        activeChatId = id
        lastVisited.set(id, userId: userId, agentId: agentId)
        messages = []
        refreshThinking()
        await loadActiveHistory()
    }

    /// Create a new empty chat and make it active. On failure the current
    /// chat stays active and `createChatError` is set.
    func createChat() async {
        guard chatsEnabled, !isCreatingChat, let service else { return }
        isCreatingChat = true
        defer { isCreatingChat = false }
        do {
            let chat = try await service.createAgentChat(userId: userId, agentId: agentId)
            let needsSocket = hasNoChats || isSendBlocked
            chatsGeneration += 1
            chats.insert(chat, at: 0)
            activeChatId = chat.id
            lastVisited.set(chat.id, userId: userId, agentId: agentId)
            messages = []
            hasNoChats = false
            isSendBlocked = false
            chatUnavailableNotice = nil
            refreshThinking()
            if needsSocket { reconnectForActiveChat() }
        } catch {
            createChatError = error.localizedDescription
        }
    }

    // ── Rename / delete (Ask AI) ──────────────────────────────────────────────
    // Lists, caches and the last-visited chat change only after server success.

    func renameChat(_ chatId: String, title: String) async throws {
        guard let service else { throw AppError.networkError(AskAiChatCopy.renameFailed) }
        guard !mutatingChatIds.contains(chatId) else { throw AgentChatMutationError.busy }
        mutatingChatIds.insert(chatId)
        let renamed: FSAgentChat
        do {
            renamed = try await service.renameAgentChat(userId: userId, chatId: chatId, title: title)
            mutatingChatIds.remove(chatId)
        } catch {
            mutatingChatIds.remove(chatId)
            if error as? AgentChatMutationError == .notFound { await refreshAfterNotFound() }
            throw error
        }
        chatsGeneration += 1
        let apply: ([FSAgentChat]) -> [FSAgentChat] = { list in
            list.map { $0.id == chatId ? $0.retitled(renamed.title) : $0 }
        }
        chats = apply(chats)
        await updateAskAiCache(apply)
    }

    func deleteChat(_ chatId: String) async throws {
        guard let service else { throw AppError.networkError(AskAiChatCopy.deleteFailed) }
        guard !mutatingChatIds.contains(chatId) else { throw AgentChatMutationError.busy }
        mutatingChatIds.insert(chatId)
        do {
            try await service.deleteAgentChat(userId: userId, chatId: chatId)
        } catch {
            mutatingChatIds.remove(chatId)
            if error as? AgentChatMutationError == .notFound { await refreshAfterNotFound() }
            throw error
        }
        defer { mutatingChatIds.remove(chatId) }
        chatsGeneration += 1
        createChatError = nil   // a slot is free
        let apply: ([FSAgentChat]) -> [FSAgentChat] = { list in list.filter { $0.id != chatId } }
        chats = apply(chats)
        handledGoneIds.insert(chatId)
        forgetChat(chatId)
        await updateAskAiCache(apply)
        // Judged now, not at tap time.
        guard activeChatId == chatId else { return }
        chatUnavailableNotice = nil
        closeSocket()
        guard !isDisconnecting else { return }
        if let next = chats.first {
            await activate(next.id)
        } else {
            enterEmptyState()
        }
    }

    /// The surface that made the request shows its own notice.
    private func refreshAfterNotFound() async {
        await loadChats()
        chatUnavailableNotice = nil
    }

    /// Writes the Ask AI list cache; a list that was never loaded is not
    /// written over it (the cached copy is edited instead).
    private func updateAskAiCache(_ apply: ([FSAgentChat]) -> [FSAgentChat]) async {
        guard isAskAi else { return }
        let key = "askAiChats:\(userId)"
        if hasLoadedChats {
            await DiskCache.shared.save(chats, forKey: key)
        } else if let cached: [FSAgentChat] = await DiskCache.shared.load([FSAgentChat].self, forKey: key) {
            await DiskCache.shared.save(apply(cached), forKey: key)
        }
    }

    private func refreshThinking() {
        isThinking = activeChatId.map { pendingChats.contains($0) } ?? !pendingChats.isEmpty
    }

    func sendMessage(text: String) {
        guard !text.isEmpty && !isThinking && !hasNoChats && !isSendBlocked else { return }
        let iso = ISO8601DateFormatter().string(from: Date())
        let outgoing = FSAgentMessage(id: UUID().uuidString, text: text, mine: true, timestamp: iso)
        messages.append(outgoing)
        let sendChat = activeChatId
        lastSent[sendChat ?? ""] = outgoing
        pendingChats.insert(sendChat ?? "")
        refreshThinking()
        var body = ["content": text]
        if let sendChat { body["chat_id"] = sendChat }
        guard let data = try? JSONSerialization.data(withJSONObject: body),
              let str  = String(data: data, encoding: .utf8) else {
            pendingChats.remove(sendChat ?? "")
            refreshThinking()
            sendError = "Could not send message."
            return
        }
        wsTask?.send(.string(str)) { [weak self] error in
            guard let self, let error else { return }
            // Previously discarded entirely — the message stayed in the
            // transcript looking sent, and isThinking spun for the full 30s
            // timeout with no indication anything went wrong.
            Task { @MainActor in
                self.pendingChats.remove(sendChat ?? "")
                self.refreshThinking()
                self.sendError  = "Message could not be sent: \(error.localizedDescription)"
            }
        }
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 30_000_000_000)
            if self?.pendingChats.remove(sendChat ?? "") != nil { self?.refreshThinking() }
        }
    }

    /// One incoming socket frame. Ask AI's coded error frames are state
    /// changes keyed on `code` (chat_id may be ""), never chat bubbles.
    func handleSocketText(_ text: String) {
        guard let data = text.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
        let frameChat = json["chat_id"] as? String
        if isAskAi, json["role"] as? String == "error", let code = json["code"] as? String,
           code == "chat_not_found" || code == "chat_limit" {
            // One socket serves every chat here, so a tagged frame may be about
            // a chat that is no longer on screen. "" means the active one.
            let active = activeChatId ?? ""
            let key = frameChat.flatMap { $0.isEmpty ? nil : $0 } ?? active
            pendingChats.remove(key)
            refreshThinking()
            if key == active {
                restoreDraft(key)
            } else {
                lastSent[key] = nil   // never put into another chat's composer
            }
            if code == "chat_limit" {
                createChatError = AskAiChatCopy.chatLimit
            } else if key == active {
                Task { await self.chatGone(key) }
            } else {
                Task { await self.loadChats() }
            }
            return
        }
        // Ask AI free allowance gate (task 20261209-ask-ai-free-usage-limit). The
        // message was rejected before it was saved, on /ask-ai/ws and the legacy
        // /agent/ws alike: never a bubble. Hand the draft back; at the limit open
        // the upgrade prompt with the reset time, otherwise say why it wasn't sent.
        if json["role"] as? String == "error", let code = json["code"] as? String,
           AskAiAllowance.gateCodes.contains(code) {
            let active = activeChatId ?? ""
            let key = frameChat.flatMap { $0.isEmpty ? nil : $0 } ?? active
            pendingChats.remove(key)
            refreshThinking()
            if key == active {
                restoreDraft(key)
            } else {
                lastSent[key] = nil   // never put into another chat's composer
            }
            if let info = AskAiAllowance.blockedInfo(fromFrame: json) {
                UpgradePromptCenter.shared.present(info)
            } else {
                let content = (json["content"] as? String) ?? ""
                sendError = content.isEmpty ? AskAiAllowance.unavailableCopy : content
            }
            return
        }
        guard let content = json["content"] as? String else { return }
        let reply = FSAgentMessage(
            id:        UUID().uuidString,
            text:      content,
            mine:      false,
            timestamp: (json["timestamp"] as? String) ?? ISO8601DateFormatter().string(from: Date()),
            sources:   FSAgentSource.clean(FSAgentSource.decodeList(json["sources"]))
        )
        handleReply(reply, frameChat: frameChat)
    }

    /// The rejected send was not saved: drop its bubble and hand the text back.
    private func restoreDraft(_ chatKey: String) {
        guard let sent = lastSent.removeValue(forKey: chatKey) else { return }
        messages.removeAll { $0.id == sent.id }
        restoredDraft = sent.text
    }

    func disconnect() {
        isDisconnecting = true
        reconnectTask?.cancel()
        wsTask?.cancel(with: .goingAway, reason: nil)
        wsTask = nil
    }

    private func connectWebSocket(wsBase: String, agentId: String, userId: String) {
        self.wsBase  = wsBase
        self.agentId = agentId
        self.userId  = userId
        sessionEnded = false   // a fresh attempt; a rejection flips it back
        // Task 20261106-remove-agents-ask-ai: the Ask AI handle uses the
        // agent-id-free socket; the server resolves the default agent.
        var urlString = agentId == FSAgent.askAiId
            ? "\(wsBase)/ask-ai/ws/\(userId)"
            : "\(wsBase)/agent/ws/\(agentId)/\(userId)"
        if let chat = activeChatId,
           let q = chat.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) {
            urlString += "?chat_id=\(q)"
        }
        guard let url = URL(string: urlString) else { return }
        wsTask = URLSession.shared.webSocketTask(with: url)
        wsTask?.resume()
        isConnected = true
        // Do NOT reset reconnectAttempt here — this is called both for the
        // initial connect (where reconnectAttempt is already 0) and for
        // every retry scheduleReconnect() makes. Resetting it here made the
        // exponential backoff never actually grow past its first ~1s delay,
        // since scheduleReconnect() calls straight back into this function.
        // reconnectAttempt is reset instead in receiveLoop()'s `.success`
        // case, once a frame actually arrives and the connection is
        // confirmed genuinely live.
        receiveLoop(on: wsTask)
    }

    private func receiveLoop(on t: URLSessionWebSocketTask?) {
        t?.receive { [weak self] result in
            guard let self else { return }
            switch result {
            case .success(let msg):
                // A frame arrived, so this connection is confirmed live —
                // this is the "genuinely fresh/successful connection" point,
                // not merely a call to connectWebSocket(). Reset backoff here.
                self.reconnectAttempt = 0
                if case .string(let text) = msg {
                    Task { @MainActor in
                        // Frames from a replaced socket are ignored.
                        guard self.wsTask === t else { return }
                        self.handleSocketText(text)
                    }
                }
                // Keep listening regardless of whether this particular frame
                // parsed — an unparseable frame (e.g. a control frame)
                // shouldn't end the loop the same way a dropped connection does.
                self.receiveLoop(on: t)
            case .failure:
                // The task itself failed. This used to just return, silently
                // ending the chat for the rest of the view's lifetime.
                // Reconnect with capped exponential backoff instead, unless
                // the handshake was rejected as unauthenticated.
                let status = (t?.response as? HTTPURLResponse)?.statusCode
                Task { @MainActor in self.handleSocketFailure(task: t, handshakeStatus: status) }
            }
        }
    }

    /// Routes a reply frame. A frame for a different chat than the one on
    /// screen is already persisted server-side, so it is not appended here
    /// (it shows when that chat is opened); it only clears that chat's
    /// pending state. Frames without a chat_id (legacy server) go to the
    /// active chat.
    func handleReply(_ reply: FSAgentMessage, frameChat: String?) {
        let target = frameChat ?? activeChatId
        pendingChats.remove(target ?? "")
        lastSent[target ?? ""] = nil
        if frameChat == nil || frameChat == activeChatId || activeChatId == nil {
            messages.append(reply)
        }
        refreshThinking()
        // Onboarding: a real agent reply arrived over the socket.
        if !reply.mine { OnboardingEngine.shared.report(.agentReplyReceived) }
    }

    private func handleSocketFailure(task t: URLSessionWebSocketTask?, handshakeStatus: Int?) {
        // A failure from a socket that was since replaced/cancelled (manual
        // retry, session-ended stop) must not start a second connection.
        guard wsTask === t else { return }
        switch SessionEndPolicy.decide(handshakeStatus: handshakeStatus,
                                       isDisconnecting: isDisconnecting,
                                       nextAttempt: reconnectAttempt + 1) {
        case .ignore: return
        case .stopSessionEnded:
            reconnectTask?.cancel()
            wsTask = nil
            isConnected = false
            sessionEnded = true
        case .retry(let delay):
            scheduleReconnect(after: delay)
            // A deleted chat is rejected on every retry: check the list, and
            // if it is gone move on (which cancels the backoff).
            if isAskAi, let chatId = activeChatId { Task { await self.verifyChatStillExists(chatId) } }
        }
    }

    private func verifyChatStillExists(_ chatId: String) async {
        guard case .ok(let list) = await fetchChatList(), !list.contains(where: { $0.id == chatId }) else { return }
        await chatGone(chatId, knownList: list)
    }

    /// Manual Retry from the session-ended banner.
    func retryConnection() {
        guard !wsBase.isEmpty else { return }
        reconnectTask?.cancel()
        wsTask?.cancel(with: .goingAway, reason: nil)
        isDisconnecting = false
        reconnectAttempt = 0
        sessionEnded = false
        connectWebSocket(wsBase: wsBase, agentId: agentId, userId: userId)
    }

    /// AppState's global 401 path fired: stop reconnecting now.
    func noteSessionEnded() {
        reconnectTask?.cancel()
        wsTask?.cancel(with: .goingAway, reason: nil)
        wsTask = nil
        isConnected = false
        sessionEnded = true
    }

    private func scheduleReconnect(after delaySeconds: TimeInterval) {
        guard !isDisconnecting else { return }
        isConnected = false
        wsTask = nil
        reconnectAttempt += 1
        reconnectTask?.cancel()
        reconnectTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delaySeconds * 1_000_000_000))
            guard let self, !Task.isCancelled, !self.isDisconnecting else { return }
            self.connectWebSocket(wsBase: self.wsBase, agentId: self.agentId, userId: self.userId)
        }
    }
}

// ── View ──────────────────────────────────────────────────────────────────────

struct AgentChatView: View {
    let agent: FSAgent
    /// iPad workspace hosts this view inline (not presented), so the back arrow
    /// calls this instead of the environment `dismiss`. nil = presented as a sheet.
    var onBack: (() -> Void)? = nil
    /// iPad dock hosts this pane over the dock panel's own glass, like the
    /// embedded Bible/Messages panes, so it paints no ambient background.
    var embedded: Bool = false
    /// iPad Ask AI panel: when set (with `embedded`), the Chats button returns to the
    /// panel's inline chat list instead of presenting the modal sheet.
    var onShowChats: (() -> Void)? = nil
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @EnvironmentObject var appState: AppState

    @StateObject private var vm = AgentChatViewModel()
    @State private var inputText = ""
    @State private var showChatsSheet = false
    @StateObject private var chatActions = AskAiChatActionModel()
    // Task 20260908-chat-scroll-to-bottom-on-open, second pass -- same
    // root cause/fix as ChatThreadView.swift: calling `proxy.scrollTo`
    // imperatively from inside `.task` right after an `await` continuation
    // resumes doesn't reliably participate in the same SwiftUI update
    // transaction as a synchronous callback, and can silently no-op even
    // though `scrollProxy`/`readyForInitialScroll` are both set. `.task`
    // below only flips this plain @State flag; the actual scroll happens in
    // `.onChange(of: readyForInitialScroll)`, alongside the existing
    // `.onChange(of: vm.messages.count)`/`.onChange(of: vm.isThinking)`
    // handlers, inside the ScrollViewReader's own closure where `proxy` is
    // directly in scope.
    @State private var readyForInitialScroll = false
    // Task 20261013-ios-chat-initial-scroll-bottom: same one-shot scrollTo
    // defect as ChatThreadView (estimated LazyVStack heights, no re-pin as
    // markdown bubbles size). Uses the same pure pin state machine.
    @State private var pin = ChatBottomPin()
    @State private var userScrolling = false
    @State private var lastMetrics = ChatScrollMetrics()
    @State private var repinSuppressed = false
    @State private var settleTask: Task<Void, Never>? = nil
    private static let bottomSentinelId = "agent-chat-bottom-sentinel"

    private func pinToBottom(_ proxy: ScrollViewProxy) {
        proxy.scrollTo(Self.bottomSentinelId, anchor: .bottom)
    }

    private func settleBottomPin(proxy: ScrollViewProxy) {
        settleTask?.cancel()
        settleTask = Task { @MainActor in
            var previousHeight: CGFloat = -1
            for _ in 0..<12 {
                guard pin.isPinned, !Task.isCancelled else { return }
                pinToBottom(proxy)
                try? await Task.sleep(nanoseconds: 100_000_000)
                guard pin.isPinned, !Task.isCancelled else { return }
                let m = lastMetrics
                if m.distanceFromBottom <= ChatBottomPin.settledTolerance, m.contentHeight == previousHeight {
                    pin.markBottomEstablished()
                    return
                }
                previousHeight = m.contentHeight
            }
        }
    }

    private var userInitial: String {
        let name = appState.currentUser?.username ?? ""
        return name.isEmpty ? "U" : String(name.prefix(1)).uppercased()
    }

    private var sessionEndedBanner: SessionEndedBanner {
        SessionEndedBanner(
            onSignIn: { appState.signOut() },
            onRetry: {
                appState.clearSessionEnded()
                vm.retryConnection()
            }
        )
    }

    /// The session-ended wiring is applied here, outside `content`, so the
    /// already-long modifier chain inside `content` does not grow.
    var body: some View {
        content
            .modifier(SessionEndedWiring(
                appEnded: appState.sessionEnded, vmEnded: vm.sessionEnded,
                onAppEnded: { vm.noteSessionEnded() }, onVmEnded: { appState.markSessionEnded() }))
            .modifier(AgentChatDeletedWiring(vm: vm, inputText: $inputText, sheetShown: showChatsSheet))
    }

    private var content: some View {
        ZStack {
            if !embedded {
                Ember.ground
            }

            VStack(spacing: 0) {
                header

                // ── Message list ──────────────────────────────────────────
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: Theme.spacingMD) {
                            if vm.isLoadingHistory {
                                ProgressView().tint(Theme.gold).scaleEffect(0.75)
                                    .frame(maxWidth: .infinity)
                                    .padding(.top, Theme.spacingXL)
                                    .accessibilityLabel("Loading chat")
                            } else if vm.hasNoChats {
                                noChatsState
                            } else if vm.chatsEnabled && vm.messages.isEmpty && !vm.isThinking {
                                newChatEmptyState
                                    .transition(.opacity)
                            }
                            ForEach(vm.messages) { msg in
                                AgentMessageBubble(message: msg, agentName: agent.displayLabel, userInitial: userInitial)
                                    .id(msg.id)
                            }

                            if vm.isThinking {
                                TypingIndicator()
                                    .id("thinking")
                            }
                            Color.clear.frame(height: 1).id(Self.bottomSentinelId)
                        }
                        .padding(.horizontal, 20)
                        .padding(.vertical, Theme.spacingSM)
                    }
                    .environment(\.askAiScrollTo, { id in
                        withMotionAwareAnimation(.easeInOut(duration: 0.2), reduceMotion: reduceMotion) { proxy.scrollTo(id, anchor: .center) }
                    })
                    .onScrollPhaseChange { _, phase in
                        userScrolling = (phase == .tracking || phase == .interacting || phase == .decelerating)
                    }
                    .onScrollGeometryChange(for: ChatScrollMetrics.self) { geo in
                        ChatScrollMetrics(
                            contentHeight: geo.contentSize.height + geo.contentInsets.bottom,
                            containerHeight: geo.containerSize.height,
                            distanceFromBottom: geo.contentSize.height + geo.contentInsets.bottom
                                - geo.contentOffset.y - geo.containerSize.height)
                    } action: { old, new in
                        lastMetrics = new
                        let action = pin.scrollGeometryChanged(old: old, new: new, userDriven: userScrolling)
                        if action == .repin, !repinSuppressed { pinToBottom(proxy) }
                    }
                    .motionAwareAnimation(.easeInOut(duration: 0.2), value: vm.activeChatId, reduceMotion: reduceMotion)
                    .onChange(of: vm.messages.count) { _ in
                        if let last = vm.messages.last {
                            // Still loading: snap; the pin owns the final position.
                            guard pin.loadFinished else { pinToBottom(proxy); return }
                            // Task 20261206-chat-scrollback-jumps: do not pull a
                            // reader who scrolled back down to the bottom.
                            guard pin.shouldFollowNewTail(tailIsMine: last.mine) else { return }
                            repinSuppressed = true
                            withMotionAwareAnimation(.default, reduceMotion: reduceMotion) { proxy.scrollTo(last.id, anchor: .bottom) }
                            Task { @MainActor in
                                try? await Task.sleep(nanoseconds: 400_000_000)
                                repinSuppressed = false
                                if pin.isPinned, lastMetrics.distanceFromBottom > ChatBottomPin.settledTolerance {
                                    pinToBottom(proxy)
                                }
                            }
                        }
                    }
                    .onChange(of: vm.isThinking) { t in
                        if t { withMotionAwareAnimation(.default, reduceMotion: reduceMotion) { proxy.scrollTo("thinking", anchor: .bottom) } }
                    }
                    // Initial-open scroll -- see `readyForInitialScroll`'s
                    // declaration above. Snapped, not animated, same
                    // reasoning as ChatThreadView.swift's matching handler.
                    .onChange(of: readyForInitialScroll) { ready in
                        guard ready else { return }
                        pin.loadDidFinish()
                        pinToBottom(proxy)
                        settleBottomPin(proxy: proxy)
                    }
                }
            }
            // Shared keyboard-dismiss convention (task
            // 20260831-interaction-polish-conventions) — covers header/
            // reconnecting-banner/message list. Same "no pull-to-refresh"
            // reasoning as ChatThreadView.swift: a live WebSocket thread
            // with no existing older-message pagination for an
            // overscroll gesture to drive.
            //
            // Applied HERE — to this VStack, before `.safeAreaInset` adds
            // the composer below — rather than to the outer ZStack as
            // before (task 20260903-message-composer-keyboard-dismiss).
            // `.safeAreaInset`'s content is laid out as a sibling to the
            // view it's chained onto, not a descendant of it, so a
            // `.simultaneousGesture` attached before `.safeAreaInset` never
            // receives touches that land inside the composer — fixing the
            // reported bug where tapping inside the composer's TextField to
            // reposition the cursor mid-text (rather than tapping outside
            // it) immediately dismissed the keyboard instead of just moving
            // the cursor. See ChatThreadView.swift for the identical fix
            // applied to the same latent pattern there.
            .dismissesKeyboardOnScrollAndTap()
            .safeAreaInset(edge: .bottom, spacing: 0) {
                // No chat, no composer: "Start a chat" is the way in.
                if !vm.hasNoChats { VStack(spacing: 8) { noticeBanner; composer } }
            }
        }
        .preferredColorScheme(.dark)
        .onAppear { OnboardingEngine.shared.report(.agentChatOpened) }
        .task {
            let uid = appState.currentUser?.user_id ?? ""
            await vm.load(service: appState.service, agentId: agent.id, userId: uid,
                          chatsEnabled: agent.isAskAi || appState.capabilities.isEnabled("agent_chats"))
            // Task 20260908-chat-scroll-to-bottom-on-open: unconditional
            // initial scroll -- same root cause as ChatThreadView.swift
            // (`.onChange(of: vm.messages.count)` above never fires when
            // the disk/fresh-fetch counts happen to match on reopen). Just
            // flips the flag; see its declaration above for why the actual
            // `scrollTo` isn't called imperatively right here.
            readyForInitialScroll = true
            if appState.sessionEnded { vm.noteSessionEnded() }
        }
        .onDisappear { vm.disconnect() }
        .alert("Message Not Sent", isPresented: Binding(
            get: { vm.sendError != nil },
            set: { if !$0 { vm.sendError = nil } }
        )) {
            Button("OK", role: .cancel) { vm.sendError = nil }
        } message: {
            Text(vm.sendError ?? "")
        }
        .alert("Couldn't Start Chat", isPresented: Binding(
            get: { vm.createChatError != nil },
            set: { if !$0 { vm.createChatError = nil } }
        )) {
            Button("OK", role: .cancel) { vm.createChatError = nil }
        } message: {
            Text(vm.createChatError ?? "")
        }
        .sheet(isPresented: $showChatsSheet) {
            AgentChatsSheet(
                agentName: agent.isAskAi ? "Your AI chats" : agent.displayLabel,
                chats: vm.chats,
                activeChatId: vm.activeChatId,
                isLoading: vm.isLoadingChats,
                loadError: vm.chatsError,
                onSelect: { id in
                    showChatsSheet = false
                    Task { await vm.selectChat(id) }
                },
                onNewChat: {
                    showChatsSheet = false
                    Task { await vm.createChat() }
                },
                onRetry: { Task { await vm.loadChats() } },
                actions: agent.isAskAi ? chatActions : nil,
                onRename: { id, title in try await vm.renameChat(id, title: title) },
                onDelete: { id in try await vm.deleteChat(id) },
                unavailableNotice: $vm.chatUnavailableNotice
            )
            .presentationDetents([.medium, .large])
            .presentationDragIndicator(.visible)
            .presentationBackground(Ember.panel)
            .presentationCornerRadius(32)
        }
    }

    // ── Header: back · avatar/name — no "Schedule" pill (agent chats have no
    // scheduling concept), so this reads as an intentional two-element
    // header rather than the regular chat's three-element one. Mirrors
    // ChatThreadView.header's exact visual language otherwise. ──────────────
    private var header: some View {
        HStack(spacing: 12) {
            if let onBack {
                // iPad workspace: hosted inline, so back returns to the agent picker.
                EmberRingButton(systemIcon: "chevron.left") { onBack() }
                    .accessibilityLabel("Go back")
            } else {
                EmberRingButton(systemIcon: "chevron.left") { dismiss() }
                    .accessibilityLabel("Go back")
            }

            HStack(spacing: 12) {
                AskAiAvatar(size: 44)

                Text(agent.displayLabel)
                    .font(.inter(22, weight: .semibold))
                    .foregroundColor(Ember.parchment)
                    .lineLimit(1)
                    .layoutPriority(-1)
            }
            .accessibilityElement(children: .combine)
            .accessibilityLabel(agent.displayLabel)

            Spacer(minLength: 8)

            // Multi-chat controls (flag `agent_chats`): Chats list, then New chat.
            if vm.chatsEnabled {
                HStack(spacing: 8) {
                    EmberRingButton(systemIcon: "bubble.left.and.bubble.right") {
                        if embedded, let onShowChats { onShowChats(); return }
                        showChatsSheet = true
                        if vm.chatsError != nil { Task { await vm.loadChats() } }
                    }
                    .accessibilityLabel(agent.isAskAi ? "Your AI chats" : "Chats with \(agent.displayLabel)")
                    .accessibilityHint("Opens list of your chats")

                    EmberRingButton(systemIcon: "square.and.pencil") {
                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                        Task { await vm.createChat() }
                    }
                    .opacity(vm.isCreatingChat ? 0.45 : 1)
                    .disabled(vm.isCreatingChat)
                    .accessibilityLabel(agent.isAskAi ? "New AI chat" : "New chat with \(agent.displayLabel)")
                }
            }
        }
        .padding(.horizontal, 20)
        .padding(.top, Theme.spacingSM)
        .padding(.bottom, Theme.spacingSM)
        .overlay(alignment: .bottom) {
            Rectangle().fill(Ember.border).frame(height: 1)
        }
    }

    /// One banner component for every notice, directly above the composer.
    @ViewBuilder
    private var noticeBanner: some View {
        if vm.sessionEnded {
            EmberBanner(text: "Your session ended. Sign in again to keep chatting.", kind: .error,
                        actionTitle: "Sign in", action: { appState.signOut() })
                .padding(.horizontal, 20)
        } else if vm.isSendBlocked && vm.chatsError != nil {
            EmberBanner(text: "Couldn\u{2019}t refresh this chat. Showing the saved copy.", kind: .error,
                        actionTitle: "Retry", action: { Task { await vm.loadChats() } })
                .padding(.horizontal, 20)
        } else if !vm.isConnected {
            EmberBanner(text: "Reconnecting\u{2026}", showsSpinner: true)
                .padding(.horizontal, 20)
                .accessibilityLabel("Reconnecting to agent")
        }
    }

    // Ask AI with no chats at all (new user, or the last one deleted).
    private var noChatsState: some View {
        VStack(spacing: 12) {
            emberHero(size: 96)
            Text("No chats yet")
                .font(.inter(26, weight: .semibold))
                .foregroundColor(Ember.parchment)
            Text("Start one and it will show up here.")
                .font(.inter(16))
                .foregroundColor(Ember.secondary)
                .multilineTextAlignment(.center)
            Button("Start a chat") { Task { await vm.createChat() } }
                .buttonStyle(EmberPrimaryButtonStyle())
                .padding(.top, 8)
                .disabled(vm.isCreatingChat)
        }
        .frame(maxWidth: .infinity)
        .padding(.top, Theme.spacingXL)
    }

    /// Avatar with a soft ember glow behind it.
    private func emberHero(size: CGFloat) -> some View {
        ZStack {
            RadialGradient(colors: [Ember.amberLight.opacity(0.28), .clear],
                           center: .center, startRadius: 0, endRadius: 85)
                .frame(width: 170, height: 170)
            AskAiAvatar(size: size)
        }
        .frame(height: 170)
        .accessibilityHidden(true)
    }

    // Quiet empty state for a brand-new chat; disappears on the first message.
    private var newChatEmptyState: some View {
        VStack(spacing: 8) {
            emberHero(size: 96)
            Text(agent.isAskAi ? "Ask about Scripture" : "Ask \(agent.displayLabel) anything")
                .font(.inter(26, weight: .semibold))
                .foregroundColor(Ember.parchment)
            Text(agent.isAskAi ? "Questions, passages, or something you are working through." : "")
                .font(.inter(16))
                .foregroundColor(Ember.secondary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.top, Theme.spacingLG)
    }

    // ── Composer: 52 pt capsule field and 52 pt send circle ────────────────
    private var composer: some View {
        HStack(spacing: 10) {
            TextField("", text: $inputText,
                      prompt: Text("Ask about Scripture\u{2026}").foregroundColor(Ember.secondary), axis: .vertical)
                .font(.inter(17))
                .foregroundColor(Ember.parchment)
                .tint(Ember.amberLight)
                .lineLimit(1...4)
                .padding(.horizontal, 20)
                .frame(minHeight: 52)
                .background(Ember.card)
                .overlay(Capsule().stroke(Ember.borderStrong, lineWidth: 1))
                .clipShape(Capsule())
                .submitLabel(.send)
                .onSubmit(sendMessage)
                .disabled(vm.isThinking)
                .accessibilityLabel("Message to agent")

            Button(action: sendMessage) {
                let empty = inputText.isEmpty || vm.isThinking
                ZStack {
                    Circle().fill(empty ? AnyShapeStyle(Ember.card2) : AnyShapeStyle(Ember.primaryGradient))
                    Image(systemName: vm.isThinking ? "circle.dotted" : "arrow.up")
                        .font(.system(size: 20, weight: .bold))
                        .foregroundColor(empty ? Ember.secondary : Ember.ink)
                        .rotationEffect(vm.isThinking ? .degrees(360) : .zero)
                        .motionAwareAnimation(vm.isThinking ? .linear(duration: 1).repeatForever(autoreverses: false) : .default, value: vm.isThinking, reduceMotion: reduceMotion)
                }
                .frame(width: 52, height: 52)
                .overlay(Circle().stroke(empty ? Ember.borderStrong : .clear, lineWidth: 1))
            }
            .disabled(inputText.isEmpty || vm.isThinking)
            .accessibilityLabel(vm.isThinking ? "Waiting for agent response" : "Send message")
        }
        .padding(.horizontal, 20)
        .padding(.top, Theme.spacingSM)
        .padding(.bottom, Theme.spacingMD)
    }

    private func sendMessage() {
        let trimmed = inputText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        // Nothing can be sent: keep what was typed.
        guard !vm.isSendBlocked, !vm.hasNoChats else { return }
        vm.sendMessage(text: trimmed)
        inputText = ""
    }
}

// Deleted-chat wiring, kept out of the already-long `content` chain: hands a
// rejected send back to the composer and shows the "Chat Unavailable" alert
// when the thread is the visible surface (the Chats sheet shows its own).
private struct AgentChatDeletedWiring: ViewModifier {
    @ObservedObject var vm: AgentChatViewModel
    @Binding var inputText: String
    let sheetShown: Bool

    func body(content: Content) -> some View {
        content
            .onChange(of: vm.restoredDraft) { _, draft in
                guard let draft else { return }
                if inputText.isEmpty { inputText = draft }
                vm.restoredDraft = nil
            }
            .background(
                Color.clear.alert("Chat Unavailable", isPresented: Binding(
                    get: { !sheetShown && vm.chatUnavailableNotice != nil },
                    set: { if !$0 && !sheetShown { vm.chatUnavailableNotice = nil } }
                )) {
                    Button("OK", role: .cancel) {}
                } message: {
                    Text(vm.chatUnavailableNotice ?? "")
                }
            )
    }
}

// ── Agent message bubble ──────────────────────────────────────────────────────
// Single-message equivalent of MessageGroupRow (FSAgentMessage's shape is
// already ungrouped/one-bubble-per-message, so MessageDisplayGroup's
// multi-message grouping machinery doesn't apply). Unlike MessageGroupRow,
// this view has no per-message avatar badge or sender-name/time-label row
// (task 20260831-agent-chat-header-removal removed both, reclaiming that
// column's width for the message text) — sender identity is exposed only
// via the accessibility label, not visually. The bubble fill/stroke/
// corner-radius/topEdgeHighlight chrome is intentionally asymmetric here
// (task 20260830-agent-chat-bubble-removal): only the user's own ("mine")
// message keeps the gold-tinted bubble container. Agent responses render
// bare against the screen's ambient bgPage + radial-gradient wash
// background — no fill/border/corner/edge-highlight — per the user's
// "content sitting on the root background" request. This intentionally
// diverges from MessageGroupRow's fully-symmetric, avatar+name-labeled
// treatment (per-screen component divergence is an accepted preference
// here — see Q12 in the header-removal task's preference profile).
struct AgentMessageBubble: View {
    let message: FSAgentMessage
    let agentName: String
    let userInitial: String
    /// The reply has finished arriving (always true today: replies arrive as one
    /// finished frame). Markers are dimmed and inert until then.
    var isFinal: Bool = true

    @State private var sourcesOpen = false
    @State private var highlighted: Int?

    private var senderName: String { message.mine ? "You" : agentName }

    var body: some View {
        // Redesign 20261221-askai-chat-redesign: the user's message is a right-aligned
        // card2 bubble (max 78%); the reply has no bubble: a label row (star avatar +
        // name), the answer with inline verse chips and [n] markers, scripture cards,
        // then the Sources button 12 pt below the last text.
        HStack(alignment: .top, spacing: 0) {
            if message.mine { Spacer(minLength: Theme.spacingLG) }

            Group {
                if message.mine {
                    MarkdownBodyView(text: message.text, isMine: true, baseFontSize: 17)
                        .messageLinkOpener()
                        .padding(.horizontal, 16)
                        .padding(.vertical, 12)
                        .background(Ember.card2)
                        .overlay(
                            RoundedRectangle(cornerRadius: 22)
                                .stroke(Ember.borderStrong, lineWidth: 1)
                        )
                        .clipShape(RoundedRectangle(cornerRadius: 22))
                        .frame(maxWidth: UIScreen.main.bounds.width * 0.78, alignment: .trailing)
                } else {
                    VStack(alignment: .leading, spacing: 6) {
                        AskAiLabelRow(name: agentName)
                        replyBody
                        AgentSourcesDisclosure(sources: message.sources, expanded: $sourcesOpen,
                                               highlighted: $highlighted, idPrefix: "src-\(message.id)")
                            .padding(.top, message.sources.isEmpty ? 0 : 4)   // 12 pt below the text (6 stack + 2 + 4)
                    }
                }
            }
            .frame(maxWidth: UIScreen.main.bounds.width * 0.95, alignment: message.mine ? .trailing : .leading)

            if !message.mine { Spacer(minLength: 0) }   // replies, scripture cards and Sources use the full column
        }
        // A reply with sources keeps its Sources button separately reachable.
        .accessibilityElement(children: message.sources.isEmpty ? .combine : .contain)
        .accessibilityLabel("\(senderName): \(message.text)")
    }

    /// Plain replies keep the selectable Markdown renderer; a reply with markers,
    /// verse references or scripture quotes uses the flow renderer.
    @ViewBuilder
    private var replyBody: some View {
        if AskAiReplyBody.needsFlow(text: message.text, sources: message.sources) {
            AskAiReplyBody(text: message.text, sources: message.sources, isFinal: isFinal,
                           selected: highlighted, onMarker: tapMarker)
                .messageLinkOpener()
        } else {
            MarkdownBodyView(text: AskAiReply.stripUnknownMarkers(message.text, valid: AskAiReply.validNumbers(message.sources)), isMine: false, baseFontSize: 17)
                .messageLinkOpener()
        }
    }

    private func tapMarker(_ n: Int) {
        let next = AskAiReply.nextHighlight(current: highlighted, tapped: n)
        highlighted = next
        if next != nil { withAnimation(.easeInOut(duration: 0.2)) { sourcesOpen = true } }
    }
}

/// 28 pt star avatar plus the agent name, 13/600 secondary.
struct AskAiLabelRow: View {
    let name: String
    var body: some View {
        HStack(spacing: 8) {
            AskAiAvatar(size: 28)
            Text(name).font(.inter(13, weight: .semibold)).foregroundColor(Ember.secondary)
        }
        .accessibilityHidden(true)
    }
}

// ── Sources dropdown under a grounded Ask AI reply ────────────────────────────
/// Spec: a 30 pt "Sources (N)" capsule with a 44 pt tap area under a finished
/// reply; tapping opens an opaque card of whole-row links (Safari View
/// Controller). A web source has a link; a library or Scripture source is plain.
/// `highlighted` is the source number a tapped [n] marker points at.
struct AgentSourcesDisclosure: View {
    let sources: [FSAgentSource]
    @Binding var expanded: Bool
    @Binding var highlighted: Int?
    @State private var destination: ExploreDestination?
    @State private var shown = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.askAiScrollTo) private var scrollTo
    /// Unique per message so row ids never collide in the thread.
    var idPrefix: String = "src"

    init(sources: [FSAgentSource], expanded: Binding<Bool>? = nil, highlighted: Binding<Int?>? = nil,
         idPrefix: String = "src") {
        self.sources = sources
        self.idPrefix = idPrefix
        self._expanded = expanded ?? .constant(false)
        self._highlighted = highlighted ?? .constant(nil)
    }

    private static let ink     = Ember.parchment
    private static let muted   = Ember.secondary
    private static let icon    = Ember.amberLight
    private static let amber   = Ember.amber
    private static let card    = Ember.card

    var body: some View {
        if !sources.isEmpty {
            Group {
                VStack(alignment: .leading, spacing: 8) {
                    Button {
                        withAnimation(.easeInOut(duration: 0.2)) { expanded.toggle() }
                        if !expanded { highlighted = nil }
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "link").font(.system(size: 14, weight: .semibold)).foregroundColor(Self.icon)
                            Text("Sources (\(sources.count))")
                                .font(.inter(14, weight: .semibold)).foregroundColor(Self.ink)
                            Image(systemName: "chevron.down")
                                .font(.system(size: 12, weight: .semibold)).foregroundColor(Self.icon)
                                .rotationEffect(.degrees(expanded ? 180 : 0))
                        }
                        .padding(.leading, 11).padding(.trailing, 10)
                        .frame(height: 30)
                        .background(Capsule().fill(Self.amber.opacity(0.08)))
                        .overlay(Capsule().stroke(Ember.borderStrong, lineWidth: 1))
                        // The visible capsule is 30 pt; the tap area is 44 pt tall.
                        .padding(.vertical, 7)
                        .padding(.horizontal, 4)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(SourcesButtonStyle())
                    .padding(.vertical, -7)       // the 7 pt extension must not add layout height
                    .padding(.horizontal, -4)
                    .accessibilityIdentifier("agent-sources-toggle")
                    .accessibilityLabel("Sources, \(sources.count)")
                    .accessibilityValue(expanded ? "expanded" : "collapsed")
                    .accessibilityAddTraits(.isButton)

                    if expanded {
                        VStack(spacing: 0) {
                            ForEach(Array(sources.enumerated()), id: \.offset) { idx, s in
                                if idx > 0 { Rectangle().fill(Ember.divider).frame(height: 1) }
                                row(s, idx: idx).id("\(idPrefix)-\(idx)")
                            }
                        }
                        .background(Self.card)
                        .clipShape(RoundedRectangle(cornerRadius: 20))
                        .overlay(RoundedRectangle(cornerRadius: 20).stroke(Ember.border, lineWidth: 1))
                        .accessibilityIdentifier("agent-sources-list")
                    }
                }
                // Fades in (150 ms, opacity only) when the reply finishes; Reduce Motion swaps instantly.
                .opacity(shown || reduceMotion ? 1 : 0)
                .onAppear { withAnimation(.easeIn(duration: 0.15)) { shown = true } }
                .onChange(of: highlighted) { _, n in
                    guard let n, let idx = AskAiReply.rowIndex(forMarker: n, in: sources) else { return }
                    // After the list has expanded and laid out.
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { scrollTo("\(idPrefix)-\(idx)") }
                }
            }
            .fullScreenCover(item: $destination) { dest in
                SafariSheet(url: dest.url).ignoresSafeArea()
            }
        }
    }

    private func isHighlighted(_ s: FSAgentSource, _ idx: Int) -> Bool {
        guard let h = highlighted else { return false }
        return AskAiReply.rowIndex(forMarker: h, in: sources) == idx
    }

    @ViewBuilder
    private func row(_ s: FSAgentSource, idx: Int) -> some View {
        let on = isHighlighted(s, idx)
        let content = HStack(alignment: .top, spacing: 12) {
            Text("\(s.n ?? idx + 1)")
                .font(.inter(12, weight: .semibold)).foregroundColor(on ? Ember.ink : Self.icon)
                .frame(width: 24, height: 24)
                .background(Circle().fill(on ? Self.amber : Self.amber.opacity(0.2)))
                .overlay(Circle().stroke(Self.icon.opacity(0.55), lineWidth: on ? 0 : 1))
            VStack(alignment: .leading, spacing: 4) {
                Text(s.title)
                    .font(.inter(15, weight: .semibold)).foregroundColor(Self.ink)
                    .lineLimit(2).multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
                let domain = s.safeURL != nil ? s.cleanDomain : ""
                if !domain.isEmpty || !s.traditionLabel.isEmpty {
                    HStack(spacing: 8) {
                        if !domain.isEmpty {
                            Text(domain).font(.inter(14)).foregroundColor(Self.muted).lineLimit(1)
                                .frame(maxWidth: 170, alignment: .leading)
                        }
                        if !s.traditionLabel.isEmpty {
                            Text(s.traditionLabel)
                                .font(.inter(12, weight: .semibold)).foregroundColor(Self.muted)
                                .padding(.horizontal, 9).frame(height: 22)
                                .background(Capsule().fill(Ember.parchment.opacity(0.05)))
                                .overlay(Capsule().stroke(Self.muted.opacity(0.35), lineWidth: 1))
                        }
                    }
                }
            }
            Spacer(minLength: 0)
            if s.safeURL != nil {
                Image(systemName: "arrow.up.right.square").font(.system(size: 18)).foregroundColor(Self.icon)
            }
        }
        .padding(.horizontal, 16).padding(.vertical, 14)
        .frame(minHeight: 64)
        .background(on ? Self.amber.opacity(0.12) : .clear)
        .overlay(alignment: .leading) { if on { Rectangle().fill(Self.amber).frame(width: 3) } }
        .contentShape(Rectangle())

        if let url = s.safeURL {
            Button { destination = ExploreDestination(url: url) } label: { content }
                .buttonStyle(.plain)
                .accessibilityLabel("\(s.title), \(s.cleanDomain)")
                .accessibilityHint("Opens the source")
        } else {
            content.accessibilityElement(children: .combine)
        }
    }
}

/// Pressed state: fill rgba(212,146,42,.22) over the capsule.
private struct SourcesButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.overlay(
            Capsule().fill(Ember.amber.opacity(configuration.isPressed ? 0.22 : 0)).frame(height: 30).padding(.horizontal, 4)
        )
    }
}

// ── Thinking: 56 pt capsule, avatar, "Thinking", three goldLight dots ─────────
struct TypingIndicator: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var phase = 0

    var body: some View {
        HStack(spacing: 12) {
            AskAiAvatar(size: 30)
            Text("Thinking").font(.inter(16)).foregroundColor(Ember.secondary)
            HStack(spacing: 5) {
                ForEach(0..<3) { i in
                    Circle()
                        .fill(Ember.amberLight)
                        .frame(width: 7, height: 7)
                        // Reduce Motion: three static dots, no repeating pulse.
                        .scaleEffect(!reduceMotion && phase == i ? 1.4 : 1.0)
                        .animation(reduceMotion ? nil : .easeInOut(duration: 0.4).repeatForever().delay(Double(i) * 0.13), value: phase)
                }
            }
        }
        .padding(.horizontal, 16)
        .frame(height: 56)
        .background(Ember.card)
        .clipShape(Capsule())
        .overlay(Capsule().stroke(Ember.border, lineWidth: 1))
        .onAppear {
            guard !reduceMotion else { return }
            phase = 0; withAnimation { phase = 2 }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Agent is typing")
    }
}
