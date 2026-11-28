// AppStateAuthAccountTests.swift — regression coverage for
// task: 20260808-ios-backend-integration-audit, step 3 (frontend) auth/account
// domain fixes, driven by backend step 2's route/error-handling audit.
//
// Three findings were fixed in that step and are proven here:
//
// 1. HIGH — AppState.signOut() never called POST /logout, so a device
//    "sign out" only cleared local UserDefaults while the server-side session
//    cookie stayed valid for up to 30 days. Fixed by having signOut() fire
//    NetworkService.logout() (via the injected DataServiceProtocol) as a
//    best-effort side effect alongside the existing unconditional local clear.
//
// 2. MEDIUM — AppState.acceptTerms() did `try? await service.acceptTerms(...)`
//    then unconditionally cleared `termsReacceptRequired` regardless of
//    outcome — the same try?-plus-unconditional-success shape as the already
//    fixed AccountView.saveProfile() bug (task 20260808-timezone-not-persisting).
//    Fixed by making acceptTerms() `async throws` and only clearing the gate
//    on confirmed success.
//
// 3. HIGH, broadly-impactful — NetworkService.get() (the shared helper behind
//    nearly every fetch* method, including fetchUser — the exact call path
//    incident #2, 20260808-timezone-display-stale-utc, lives in) never called
//    throwIfError, so any HTTP error silently became a blank/empty default
//    instead of a thrown error. Covered in NetworkServiceGetErrorHandlingTests
//    below using a stubbed URLProtocol, since this lives in the real
//    NetworkService (not the Mock), which is the layer that actually talks to
//    URLSession.

import XCTest
@testable import FellowScript

// MARK: - Configurable test double

/// A DataServiceProtocol conformer that forwards everything to
/// `MockDataService.shared` (so it has full, realistic behavior for methods
/// this test suite doesn't care about) except `logout`, `acceptTerms`, and
/// `fetchUser`, which are made independently controllable (return a
/// configured error, or succeed) and independently observable (was it
/// called, and with what argument), so tests can assert on AppState's
/// reaction to each outcome without depending on real network I/O.
final class ThrowingTestDataService: DataServiceProtocol {
    var apiBase: String { MockDataService.shared.apiBase }
    // Overridable (task 20260808-ios-backend-integration-audit, step 10) so
    // ChatWebSocketReconnectRegressionTests can point ChatThreadViewModel's
    // WebSocket connection at a local test listener instead of the real
    // wss://fellowscript.com/api — needed to exercise the reconnect/backoff
    // path from backend step 8 / frontend step 9 without live network access.
    var wsBaseOverride: String?
    var wsBase: String { wsBaseOverride ?? MockDataService.shared.wsBase }

    // ── Controllable / observable seams for this test suite ────────────────

    var logoutError: Error?
    private(set) var logoutCallCount = 0

    var acceptTermsError: Error?
    private(set) var acceptTermsCallCount = 0
    private(set) var lastAcceptTermsUserId: String?

    // Task 20261002-shared-foundation step 9: capabilities seam. nil result
    // plus no error = fall through to the protocol default (throws).
    var fetchCapabilitiesResult: FSCapabilities?
    var fetchCapabilitiesError: Error?
    private(set) var fetchCapabilitiesCallCount = 0
    func fetchCapabilities() async throws -> FSCapabilities {
        fetchCapabilitiesCallCount += 1
        if let fetchCapabilitiesError { throw fetchCapabilitiesError }
        if let fetchCapabilitiesResult { return fetchCapabilitiesResult }
        throw AppError.networkError("Capabilities unavailable.")
    }

    func logout() async throws {
        logoutCallCount += 1
        if let logoutError { throw logoutError }
    }

    func acceptTerms(userId: String) async throws {
        acceptTermsCallCount += 1
        lastAcceptTermsUserId = userId
        if let acceptTermsError { throw acceptTermsError }
    }

    // Overridable (task 20260905-profile-photo-avatar-gaps, testing step 3) so
    // the restoreSession()-refresh regression test below can hand back a
    // specific FSUser (e.g. one carrying profile_photo_url) instead of
    // MockDataService's fixed mockUser, and observe how many times / with
    // which userId restoreSession() actually called this.
    var fetchUserResult: FSUser?
    var fetchUserError: Error?
    private(set) var fetchUserCallCount = 0
    private(set) var lastFetchUserId: String?
    // Controllable / observable (task 20260908-chat-userid-exposure, testing
    // step 3) -- keyed by userId, so a single test can give DIFFERENT group
    // members different resolved usernames. Needed because the single
    // `fetchUserResult` above (and MockDataService.shared.fetchUser's own
    // fixture) both return the exact same FSUser regardless of which id was
    // passed in, which would make ChatThreadViewModel.resolveGroupMemberPhotos'
    // per-member id->username map collapse every member onto one identical
    // username -- silently masking the very sender-resolution bug this task's
    // regression coverage needs to prove is fixed. Checked before the single
    // fetchUserResult (which still wins for every OTHER existing test in this
    // file that only cares about one fixed id, e.g. restoreSession()).
    var fetchUserResultsById: [String: FSUser] = [:]
    // Per-id failure seam (same task) -- lets a test make exactly one group
    // member's lookup fail while the others succeed, to prove a partial
    // resolution failure falls back to that one member's raw id rather than
    // failing the whole group resolution.
    var fetchUserErrorsById: [String: Error] = [:]

    func fetchUser(userId: String) async throws -> FSUser {
        fetchUserCallCount += 1
        lastFetchUserId = userId
        if let idError = fetchUserErrorsById[userId] { throw idError }
        if let fetchUserError { throw fetchUserError }
        if let idResult = fetchUserResultsById[userId] { return idResult }
        if let fetchUserResult { return fetchUserResult }
        return try await MockDataService.shared.fetchUser(userId: userId)
    }

    // ── Everything else: forward to MockDataService.shared unchanged ───────

    func signIn(username: String, password: String) async throws -> FSUser {
        return try await MockDataService.shared.signIn(username: username, password: password)
    }

    func signUp(username: String, email: String, password: String, termsAccepted: Bool) async throws -> FSUser {
        return try await MockDataService.shared.signUp(username: username, email: email, password: password, termsAccepted: termsAccepted)
    }

    func signInWithGoogle(credential: String, termsAccepted: Bool) async throws -> FSUser {
        return try await MockDataService.shared.signInWithGoogle(credential: credential, termsAccepted: termsAccepted)
    }

    func signInWithApple(identityToken: String, fullName: String?, email: String?, termsAccepted: Bool) async throws -> FSUser {
        return try await MockDataService.shared.signInWithApple(identityToken: identityToken, fullName: fullName, email: email, termsAccepted: termsAccepted)
    }

    func verifyMfaLogin(userId: String, code: String) async throws -> FSUser {
        return try await MockDataService.shared.verifyMfaLogin(userId: userId, code: code)
    }

    func mfaEnable() async throws {
        try await MockDataService.shared.mfaEnable()
    }

    func mfaConfirm(code: String) async throws {
        try await MockDataService.shared.mfaConfirm(code: code)
    }

    func mfaDisable(password: String) async throws {
        try await MockDataService.shared.mfaDisable(password: password)
    }

    func requestPasswordReset(email: String) async throws {
        try await MockDataService.shared.requestPasswordReset(email: email)
    }

    func updateUser(userId: String, body: [String: String]) async throws -> FSUser {
        return try await MockDataService.shared.updateUser(userId: userId, body: body)
    }

    // Controllable / observable (task 20260830-compliance-remediation, C4) --
    // used by DeleteAccountAndActionRevertRegressionTests to prove the
    // delete-account flow only signs out on confirmed success and surfaces
    // an alert (never a silent sign-out) on failure.
    var deleteUserError: Error?
    private(set) var deleteUserCallCount = 0

    func deleteUser(userId: String) async throws {
        deleteUserCallCount += 1
        if let deleteUserError { throw deleteUserError }
        try await MockDataService.shared.deleteUser(userId: userId)
    }

    // Overridable (task 20260916-call-ring-members) -- added when
    // DataServiceProtocol gained ringMembers so this shared conformer keeps
    // compiling. Mirrors deleteUser's error/call-count seam above: forwards
    // to MockDataService.shared.ringMembers by default so every other test
    // using this double is unaffected, with an overridable error for a
    // future test that needs to drive a thrown-ringMembers path.
    //
    // Extended (testing gate, same task, re-entry pass after the frontend
    // compile-fix) with a settable `ringMembersResult` -- mirroring
    // sendNudgeResult's exact shape below -- so RingMembersSheetUIStateTests
    // can drive apply(results:to:) through every distinct per-target
    // RingResult reason (sent, rate_limited, unreachable, send_failed,
    // not_a_member, no_active_call, invalid_target) and confirm each maps to
    // the correct rendered row state, plus call-observability
    // (lastRingMembers*) so a test can confirm exactly which session/targets
    // a real "Ring" tap actually submitted.
    var ringMembersError: Error?
    var ringMembersResult: [String: RingResult]?
    var ringMembersDelayNanoseconds: UInt64?
    private(set) var ringMembersCallCount = 0
    private(set) var lastRingMembersUserId: String?
    private(set) var lastRingMembersSessionId: String?
    private(set) var lastRingMembersTargetIds: [String]?

    func ringMembers(userId: String, sessionId: String, targetIds: [String]) async throws -> [String: RingResult] {
        ringMembersCallCount += 1
        lastRingMembersUserId = userId
        lastRingMembersSessionId = sessionId
        lastRingMembersTargetIds = targetIds
        if let ringMembersDelayNanoseconds {
            try? await Task.sleep(nanoseconds: ringMembersDelayNanoseconds)
        }
        if let ringMembersError { throw ringMembersError }
        if let ringMembersResult { return ringMembersResult }
        return try await MockDataService.shared.ringMembers(userId: userId, sessionId: sessionId, targetIds: targetIds)
    }

    // task 20260817-notes-pagination-backend: DataServiceProtocol's notes
    // read methods now take an explicit cursor and return a NotesPage
    // (notes + next cursor + has_more) instead of a bare [String: FSNote],
    // matching the backend's keyset-paginated response contract.
    //
    // Controllable/observable (used by NotesPaginationRegressionTests to
    // drive NotesViewModel.loadMoreIfNeeded through a specific sequence of
    // backend pages without touching the network): when a queue is
    // populated, each call pops and returns the next queued page instead of
    // forwarding to MockDataService; an empty queue falls back to the mock's
    // real (single-page, hasMore: false) behavior so every OTHER test suite
    // using this double is unaffected.
    var fetchNotesPageQueue: [NotesPage] = []
    private(set) var fetchNotesCallCount = 0
    private(set) var fetchNotesCursors: [(created: String?, id: String?)] = []
    // Controllable (task 20260901-dashboard-stale-reload-ui, testing step 2) --
    // lets DashboardStaleReloadRegressionTests prove DashboardViewModel.load()
    // no longer wipes already-good notes to empty on a thrown fetchNotes
    // error, mirroring the existing fetchContactsError/fetchFriendActivityError
    // seams on this same double.
    var fetchNotesError: Error?
    var fetchNotesDelayNanoseconds: UInt64?

    var fetchGroupNotesPageQueue: [NotesPage] = []
    private(set) var fetchGroupNotesCallCount = 0
    private(set) var fetchGroupNotesCursors: [(created: String?, id: String?)] = []
    // Controllable / observable (task 20260904-notes-group-refresh-null-data,
    // testing coverage) -- keyed by groupId so a test can make exactly one
    // group's fetchGroupNotes call fail while another group's (or the
    // personal fetchNotes call's) succeeds, mirroring the existing
    // fetchHeartbeatsErrorsByAgent per-id seam on this same double.
    var fetchGroupNotesErrorsByGroup: [String: Error] = [:]

    var fetchNotesCountResult: Int?
    // Controllable / observable (task 20260903-account-stats-not-loading,
    // testing step) -- lets AccountStatsLoadRegressionTests drive
    // AccountViewModel.load()'s notes-count/highlights/agents fetch path
    // through a genuine throw (to prove statsMsg surfaces instead of
    // silently collapsing to 0/empty) and through an artificial delay (to
    // simulate a slower, superseded load() call racing a faster, fresher
    // one -- proving the loadGeneration guard, not finish order, decides
    // which call's results actually get committed).
    var fetchNotesCountError: Error?
    var fetchNotesCountDelayNanoseconds: UInt64?
    private(set) var fetchNotesCountCallCount = 0

    var fetchHighlightsResult: [String: String]?
    var fetchHighlightsError: Error?
    var fetchHighlightsDelayNanoseconds: UInt64?
    private(set) var fetchHighlightsCallCount = 0

    var fetchAgentsResult: [FSAgent]?
    var fetchAgentsError: Error?
    var fetchAgentsDelayNanoseconds: UInt64?
    private(set) var fetchAgentsCallCount = 0
    // Task 20260910-account-events-refresh-regression, testing step: routes
    // this call through the REAL NetworkService.fetchAgents (which itself
    // talks to URLSession, interceptable via StubURLProtocol) instead of the
    // fetchAgentsResult/Error seams above, which only ever exercise
    // AccountViewModel.load()'s own reaction to an already-thrown error --
    // never the actual decode() call site the frontend gate's fix touched
    // (NetworkService+Agents.swift). Needed to prove the fix end to end:
    // AccountViewModel.load(), backed by the real fetchAgents, no longer
    // wipes agents/events (in memory or on disk) when the real decode call
    // genuinely fails. Every other one of load()'s 6 concurrent fetches
    // still goes through this double's own MockDataService-backed paths, so
    // only fetchAgents' HTTP call reaches StubURLProtocol.
    var fetchAgentsCallsRealNetworkService = false

    // Controllable / observable (task 20260903-account-events-not-loading,
    // testing step) -- lets AccountEventsDecodeFailureRegressionTests drive
    // AccountViewModel.load()'s per-agent fetchHeartbeats fetch (inside its
    // withTaskGroup) through a genuine throw, proving a real per-agent
    // failure now feeds `statsFailed`/`statsMsg` (this task's fix to the one
    // fetch 20260903-account-stats-not-loading's own fix missed) instead of
    // silently collapsing to "no events configured". Keyed by agentId so a
    // multi-agent test can make exactly one agent's heartbeats fail while
    // another's still succeed. An unset/empty-for-that-agent result falls
    // back to MockDataService's own real behavior, same convention as every
    // other seam on this double.
    var fetchHeartbeatsResultsByAgent: [String: [FSHeartbeat]] = [:]
    var fetchHeartbeatsErrorsByAgent: [String: Error] = [:]
    var fetchHeartbeatsDelayNanoseconds: UInt64?
    private(set) var fetchHeartbeatsCallCount = 0
    private(set) var fetchHeartbeatsCalledAgentIds: [String] = []

    func fetchNotes(userId: String, cursorCreatedAt: String?, cursorId: String?) async throws -> NotesPage {
        fetchNotesCallCount += 1
        fetchNotesCursors.append((cursorCreatedAt, cursorId))
        if let fetchNotesDelayNanoseconds {
            try await Task.sleep(nanoseconds: fetchNotesDelayNanoseconds)
        }
        if let fetchNotesError { throw fetchNotesError }
        if !fetchNotesPageQueue.isEmpty { return fetchNotesPageQueue.removeFirst() }
        return try await MockDataService.shared.fetchNotes(userId: userId, cursorCreatedAt: cursorCreatedAt, cursorId: cursorId)
    }

    func fetchGroupNotes(userId: String, groupId: String, cursorCreatedAt: String?, cursorId: String?) async throws -> NotesPage {
        fetchGroupNotesCallCount += 1
        fetchGroupNotesCursors.append((cursorCreatedAt, cursorId))
        if let error = fetchGroupNotesErrorsByGroup[groupId] { throw error }
        if !fetchGroupNotesPageQueue.isEmpty { return fetchGroupNotesPageQueue.removeFirst() }
        return try await MockDataService.shared.fetchGroupNotes(userId: userId, groupId: groupId, cursorCreatedAt: cursorCreatedAt, cursorId: cursorId)
    }

    func fetchNotesCount(userId: String) async throws -> Int {
        fetchNotesCountCallCount += 1
        if let fetchNotesCountDelayNanoseconds {
            try await Task.sleep(nanoseconds: fetchNotesCountDelayNanoseconds)
        }
        if let fetchNotesCountError { throw fetchNotesCountError }
        if let fetchNotesCountResult { return fetchNotesCountResult }
        return try await MockDataService.shared.fetchNotesCount(userId: userId)
    }

    func saveNote(_ note: FSNote, editingId: String?, userId: String) async throws -> String {
        return try await MockDataService.shared.saveNote(note, editingId: editingId, userId: userId)
    }

    // Controllable / observable (task 20260903-notes-keyword-search, testing
    // step 3) -- used by NotesSearchRegressionTests to drive
    // NotesViewModel's search debounce/segment-routing through exact
    // results (including results NOT present in any already-loaded page,
    // proving search isn't capped to `notes`) without touching the network.
    // An unset result falls back to MockDataService's own real (small,
    // fixture-backed) search behavior so every other suite using this
    // double is unaffected.
    var searchNotesResult: [String: FSNote]?
    private(set) var searchNotesCallCount = 0
    private(set) var lastSearchNotesQuery: String?
    private(set) var lastSearchNotesUserId: String?
    // Lets a test simulate a slow response landing after a newer keystroke
    // has already superseded it, to prove NotesViewModel.runSearch's
    // `query == searchText` staleness guard actually discards it.
    var searchNotesDelayNanoseconds: UInt64?

    var searchGroupNotesResult: [String: FSNote]?
    private(set) var searchGroupNotesCallCount = 0
    private(set) var lastSearchGroupNotesQuery: String?
    private(set) var lastSearchGroupNotesGroupId: String?

    func searchNotes(userId: String, query: String) async throws -> [String: FSNote] {
        searchNotesCallCount += 1
        lastSearchNotesQuery = query
        lastSearchNotesUserId = userId
        if let searchNotesDelayNanoseconds {
            try await Task.sleep(nanoseconds: searchNotesDelayNanoseconds)
        }
        if let searchNotesResult { return searchNotesResult }
        return try await MockDataService.shared.searchNotes(userId: userId, query: query)
    }

    func searchGroupNotes(userId: String, groupId: String, query: String) async throws -> [String: FSNote] {
        searchGroupNotesCallCount += 1
        lastSearchGroupNotesQuery = query
        lastSearchGroupNotesGroupId = groupId
        if let searchGroupNotesResult { return searchGroupNotesResult }
        return try await MockDataService.shared.searchGroupNotes(userId: userId, groupId: groupId, query: query)
    }

    // Task 20260903-friend-activity-note-navigation: not independently
    // controllable/observable, unlike the seams above -- no test in this
    // suite exercises the new tap-to-open-note flow, this conformer just
    // needs to keep satisfying DataServiceProtocol.
    func fetchNote(userId: String, noteId: String) async throws -> FSNote {
        return try await MockDataService.shared.fetchNote(userId: userId, noteId: noteId)
    }

    // Controllable / observable (task 20260830-compliance-remediation, H6/H7)
    // -- used by DeleteAccountAndActionRevertRegressionTests to prove
    // NotesViewModel.deleteNote reverts its optimistic removal and surfaces
    // saveError on failure, matching the sibling saveHighlight/clearHighlight
    // pattern above.
    var deleteNoteError: Error?
    private(set) var deleteNoteCallCount = 0

    func deleteNote(noteId: String, userId: String) async throws {
        deleteNoteCallCount += 1
        if let deleteNoteError { throw deleteNoteError }
        try await MockDataService.shared.deleteNote(noteId: noteId, userId: userId)
    }

    // Stub conformance only (task 20260828-note-reply-continuation-ios) --
    // no test in this file exercises replies; delegates like the other
    // pass-through stubs above.
    func fetchReplies(userId: String, noteId: String, groupId: String) async throws -> [FSNote] {
        try await MockDataService.shared.fetchReplies(userId: userId, noteId: noteId, groupId: groupId)
    }

    func postReply(_ reply: FSNote, noteId: String) async throws -> String {
        try await MockDataService.shared.postReply(reply, noteId: noteId)
    }

    func fetchHighlights(userId: String) async throws -> [String: String] {
        fetchHighlightsCallCount += 1
        if let fetchHighlightsDelayNanoseconds {
            try await Task.sleep(nanoseconds: fetchHighlightsDelayNanoseconds)
        }
        if let fetchHighlightsError { throw fetchHighlightsError }
        if let fetchHighlightsResult { return fetchHighlightsResult }
        return try await MockDataService.shared.fetchHighlights(userId: userId)
    }

    // Controllable / observable — used by NotesHighlightsViewModelTests (step 7,
    // 20260808-ios-backend-integration-audit) to prove NotesViewModel /
    // BibleViewModel revert their optimistic mutation and surface saveError
    // when the write actually fails, now that saveHighlight/saveBookmark use
    // checkedRequestRaw (throws) instead of the unchecked requestRaw.
    var saveHighlightError: Error?
    private(set) var saveHighlightCallCount = 0
    var clearHighlightError: Error?
    private(set) var clearHighlightCallCount = 0
    var saveBookmarkError: Error?
    private(set) var saveBookmarkCallCount = 0
    var removeBookmarkError: Error?
    private(set) var removeBookmarkCallCount = 0

    func saveHighlight(userId: String, book: String, chapter: Int, verse: Int, color: String) async throws {
        saveHighlightCallCount += 1
        if let saveHighlightError { throw saveHighlightError }
        try await MockDataService.shared.saveHighlight(userId: userId, book: book, chapter: chapter, verse: verse, color: color)
    }

    func clearHighlight(userId: String, key: String) async throws {
        clearHighlightCallCount += 1
        if let clearHighlightError { throw clearHighlightError }
        try await MockDataService.shared.clearHighlight(userId: userId, key: key)
    }

    func fetchBookmarks(userId: String) async throws -> [String: String] {
        return try await MockDataService.shared.fetchBookmarks(userId: userId)
    }

    func saveBookmark(userId: String, book: String, chapter: Int, label: String) async throws {
        saveBookmarkCallCount += 1
        if let saveBookmarkError { throw saveBookmarkError }
        try await MockDataService.shared.saveBookmark(userId: userId, book: book, chapter: chapter, label: label)
    }

    func removeBookmark(userId: String, key: String) async throws {
        removeBookmarkCallCount += 1
        if let removeBookmarkError { throw removeBookmarkError }
        try await MockDataService.shared.removeBookmark(userId: userId, key: key)
    }

    func fetchAgents(userId: String) async throws -> [FSAgent] {
        fetchAgentsCallCount += 1
        if let fetchAgentsDelayNanoseconds {
            try await Task.sleep(nanoseconds: fetchAgentsDelayNanoseconds)
        }
        if fetchAgentsCallsRealNetworkService {
            return try await NetworkService.shared.fetchAgents(userId: userId)
        }
        if let fetchAgentsError { throw fetchAgentsError }
        if let fetchAgentsResult { return fetchAgentsResult }
        return try await MockDataService.shared.fetchAgents(userId: userId)
    }

    func fetchAgentMessages(userId: String, agentId: String) async throws -> [FSAgentMessage] {
        return try await MockDataService.shared.fetchAgentMessages(userId: userId, agentId: agentId)
    }

    // Agent multi-chat seams (task 20261006-agent-multi-chat).
    var agentChatsResult: [FSAgentChat] = []
    var agentChatsError: Error?
    var createAgentChatResult: FSAgentChat?
    var createAgentChatError: Error?
    var agentChatMessages: [String: [FSAgentMessage]] = [:]
    var agentChatMessagesError: Error?
    private(set) var fetchAgentMessagesChatIds: [String] = []

    // Rename/delete seams (task 20261127-ask-ai-chat-crud).
    var renameAgentChatError: Error?
    var deleteAgentChatError: Error?
    private(set) var renamedAgentChats: [(id: String, title: String)] = []
    private(set) var deletedAgentChatIds: [String] = []

    func renameAgentChat(userId: String, chatId: String, title: String) async throws -> FSAgentChat {
        if let renameAgentChatError { throw renameAgentChatError }
        renamedAgentChats.append((chatId, title))
        return FSAgentChat(id: chatId, title: title)
    }

    func deleteAgentChat(userId: String, chatId: String) async throws {
        if let deleteAgentChatError { throw deleteAgentChatError }
        deletedAgentChatIds.append(chatId)
        agentChatsResult.removeAll { $0.id == chatId }
    }

    func fetchAgentChats(userId: String, agentId: String) async throws -> [FSAgentChat] {
        if let agentChatsError { throw agentChatsError }
        return agentChatsResult
    }

    func createAgentChat(userId: String, agentId: String) async throws -> FSAgentChat {
        if let createAgentChatError { throw createAgentChatError }
        return createAgentChatResult ?? FSAgentChat(id: UUID().uuidString)
    }

    func fetchAgentMessages(userId: String, agentId: String, chatId: String) async throws -> [FSAgentMessage] {
        fetchAgentMessagesChatIds.append(chatId)
        if let agentChatMessagesError { throw agentChatMessagesError }
        return agentChatMessages[chatId] ?? []
    }

    func fetchHeartbeats(userId: String, agentId: String) async throws -> [FSHeartbeat] {
        fetchHeartbeatsCallCount += 1
        fetchHeartbeatsCalledAgentIds.append(agentId)
        if let fetchHeartbeatsDelayNanoseconds {
            try await Task.sleep(nanoseconds: fetchHeartbeatsDelayNanoseconds)
        }
        if let error = fetchHeartbeatsErrorsByAgent[agentId] { throw error }
        if let result = fetchHeartbeatsResultsByAgent[agentId] { return result }
        return try await MockDataService.shared.fetchHeartbeats(userId: userId, agentId: agentId)
    }

    // Controllable / observable (task 20260907-session-summary-wireup,
    // testing step) -- lets CallControllerSummarizeRegressionTests drive
    // CallController.resolveAgentId's zero-agents auto-create branch through
    // a specific returned FSAgent or a genuine throw, and confirm it was
    // actually invoked (vs. e.g. a stale cached agent id).
    var createAgentResult: FSAgent?
    var createAgentError: Error?
    private(set) var createAgentCallCount = 0
    private(set) var lastCreateAgentRole: String?

    func createAgent(userId: String, role: String) async throws -> FSAgent {
        createAgentCallCount += 1
        lastCreateAgentRole = role
        if let createAgentError { throw createAgentError }
        if let createAgentResult { return createAgentResult }
        return try await MockDataService.shared.createAgent(userId: userId, role: role)
    }

    func updateAgent(userId: String, agentId: String, enabled: Bool) async throws {
        try await MockDataService.shared.updateAgent(userId: userId, agentId: agentId, enabled: enabled)
    }

    func renameAgent(userId: String, agentId: String, name: String) async throws {
        try await MockDataService.shared.renameAgent(userId: userId, agentId: agentId, name: name)
    }

    func deleteAgent(userId: String, agentId: String) async throws {
        try await MockDataService.shared.deleteAgent(userId: userId, agentId: agentId)
    }

    // Controllable / observable seams for the heartbeat CRUD calls
    // (task 20260901-heartbeat-backend-scheduling, testing step: replacement
    // regression coverage for the deleted HeartbeatSchedulerRegressionTests.swift
    // — those three call sites used to also call the now-removed
    // HeartbeatScheduler.scheduleAll(events:); HeartbeatCRUDRegressionTests.swift
    // uses these seams to prove AccountViewModel's create/delete/update event
    // flows still behave correctly (optimistic update/revert, error surfacing)
    // now that call is gone.)
    var addHeartbeatError: Error?
    var deleteHeartbeatError: Error?
    var updateHeartbeatError: Error?

    // idempotencyKey param added alongside the protocol requirement (task
    // 20260905-heartbeat-timezone-duplicate-bugs, step 4) -- forwarded
    // as-is, not asserted on here; recorded coverage for it is the testing
    // gate's own scope.
    var lastAddHeartbeatIdempotencyKey: String?

    func addHeartbeat(userId: String, agentId: String, heartbeat: FSHeartbeat, idempotencyKey: String?) async throws {
        lastAddHeartbeatIdempotencyKey = idempotencyKey
        if let addHeartbeatError { throw addHeartbeatError }
        try await MockDataService.shared.addHeartbeat(userId: userId, agentId: agentId, heartbeat: heartbeat, idempotencyKey: idempotencyKey)
    }

    func deleteHeartbeat(userId: String, agentId: String, heartbeatId: String) async throws {
        if let deleteHeartbeatError { throw deleteHeartbeatError }
        try await MockDataService.shared.deleteHeartbeat(userId: userId, agentId: agentId, heartbeatId: heartbeatId)
    }

    func updateHeartbeat(userId: String, heartbeatId: String, heartbeat: FSHeartbeat) async throws {
        if let updateHeartbeatError { throw updateHeartbeatError }
        try await MockDataService.shared.updateHeartbeat(userId: userId, heartbeatId: heartbeatId, heartbeat: heartbeat)
    }

    // Controllable / observable seam for `commitHeartbeat`. Originally added
    // (task 20260808-ios-backend-integration-audit, step 13; extended by
    // 20260825-scheduled-event-duplicate-fire) to drive the now-removed
    // HeartbeatScheduler.checkAndFire (client-side heartbeat firing was moved
    // to the backend in 20260901-heartbeat-backend-scheduling, along with
    // HeartbeatSchedulerRegressionTests.swift, which exercised this seam).
    // Left in place — still valid DataServiceProtocol conformance and a
    // reusable seam for `commitHeartbeat`, though nothing in the app calls
    // it client-side anymore (firing is server-only now; see
    // scheduler.py::_fire_due_heartbeats). Testing gate's replacement
    // coverage decision: since no client-side firing logic survives to
    // regression-test, HeartbeatSchedulerRegressionTests.swift's actual
    // replacement is HeartbeatCRUDRegressionTests.swift, which proves the
    // create/delete/update event flows above (the real surviving call sites
    // that used to also call the removed HeartbeatScheduler.scheduleAll)
    // still behave correctly with that call gone.
    var commitHeartbeatResult: [String: String] = ["success": "saved note"]
    var commitHeartbeatError: Error?
    private(set) var commitHeartbeatCallCount = 0
    var commitHeartbeatResultForId: [String: [String: String]] = [:]
    private(set) var commitHeartbeatCallCountForId: [String: Int] = [:]
    var onCommitHeartbeat: ((String) -> Void)?
    // Controllable (task 20260901-heartbeat-manual-trigger-button, testing
    // step) -- forces a real suspension point (Task.sleep, same technique as
    // the existing fetchNotesDelayNanoseconds seam above) inside the mocked
    // network round-trip so a concurrent second call for the same heartbeat
    // has an actual window to run its own guard check while the first call
    // is still in flight. Without this, this fully-synchronous mock's async
    // call never truly yields the MainActor mid-flight, so two racing calls
    // just serialize end-to-end instead of overlapping -- which would make
    // AccountViewModel.fireHeartbeatNow's firingHeartbeatIds guard untestable
    // (it would "pass" even if the guard were deleted entirely).
    var commitHeartbeatDelayNanoseconds: UInt64?

    func commitHeartbeat(userId: String, agentId: String, heartbeatId: String, prompt: String) async throws -> [String: String] {
        commitHeartbeatCallCount += 1
        commitHeartbeatCallCountForId[heartbeatId, default: 0] += 1
        onCommitHeartbeat?(heartbeatId)
        if let commitHeartbeatDelayNanoseconds {
            try await Task.sleep(nanoseconds: commitHeartbeatDelayNanoseconds)
        }
        if let commitHeartbeatError { throw commitHeartbeatError }
        return commitHeartbeatResultForId[heartbeatId] ?? commitHeartbeatResult
    }

    // Controllable / observable (task 20260907-session-summary-wireup,
    // testing step) -- lets CallControllerSummarizeRegressionTests prove
    // CallController.end()'s fire-and-forget maybeSummarize call actually
    // reaches the service with the right userId/agentId/session/groupId
    // exactly once for a summarize:true session ended by its creator, and
    // that a genuine throw here surfaces via summarizeNotice instead of
    // blocking/crashing call teardown.
    struct SummarizeSessionArgs { let userId: String; let agentId: String; let session: FSSession; let groupId: String }
    var summarizeSessionError: Error?
    private(set) var summarizeSessionCallCount = 0
    private(set) var lastSummarizeSessionArgs: SummarizeSessionArgs?

    func summarizeSession(userId: String, agentId: String, session: FSSession, groupId: String) async throws {
        summarizeSessionCallCount += 1
        lastSummarizeSessionArgs = SummarizeSessionArgs(userId: userId, agentId: agentId, session: session, groupId: groupId)
        // Task 20261015-call-transcription-start-and-diagnostics: per-call scripted
        // outcomes (nil = succeed) consumed before the blanket error, so a test can
        // make the first request succeed (deferred) and the retry throw.
        if !summarizeSessionErrorScript.isEmpty, let scripted = summarizeSessionErrorScript.removeFirst() { throw scripted }
        if let summarizeSessionError { throw summarizeSessionError }
        try await MockDataService.shared.summarizeSession(userId: userId, agentId: agentId, session: session, groupId: groupId)
    }

    // Task 20261013-session-call-live-transcript-summary: scripted "deferred"
    // answers for summarizeSessionReportingDeferral (consumed in order; when
    // empty the answer is false = generated). Each call also counts as a
    // summarize request via summarizeSession.
    var summarizeDeferralScript: [Bool] = []
    var summarizeSessionErrorScript: [Error?] = []
    private(set) var summarizeDeferralCallTimes: [Date] = []

    func summarizeSessionReportingDeferral(userId: String, agentId: String, session: FSSession, groupId: String) async throws -> Bool {
        summarizeDeferralCallTimes.append(Date())
        try await summarizeSession(userId: userId, agentId: agentId, session: session, groupId: groupId)
        return summarizeDeferralScript.isEmpty ? false : summarizeDeferralScript.removeFirst()
    }

    // Controllable / observable (task 20260823-app-loading-screen, testing
    // step) — used by StartupCoordinatorTests to prove the startup-readiness
    // gate (a) doesn't hang when one data source's fetch throws (NotesViewModel
    // and ChatViewModel both call fetchContacts and already swallow its error
    // via `try?`, so this should resolve to an empty/default result, not
    // propagate) and (b) really does wait on real in-flight work — a delayed
    // fetchContacts call is a shared dependency of BOTH NotesViewModel.load
    // and ChatViewModel.load, so delaying it stalls StartupCoordinator's
    // `await (notes, bible, chat)` race until either it resolves or the
    // coordinator's own timeout fires, whichever comes first.
    var fetchContactsError: Error?
    var fetchContactsDelayNanoseconds: UInt64?
    private(set) var fetchContactsCallCount = 0

    func fetchContacts(userId: String) async throws -> ([FSContact], [String: FSGroup]) {
        fetchContactsCallCount += 1
        if let fetchContactsDelayNanoseconds {
            try await Task.sleep(nanoseconds: fetchContactsDelayNanoseconds)
        }
        if let fetchContactsError { throw fetchContactsError }
        if let fetchContactsResult { return (fetchContactsResult, [:]) }
        return try await MockDataService.shared.fetchContacts(userId: userId)
    }

    // Task 20261016-notification-badges-logic (testing step 4): exact contacts
    // fixture, plus seams for the two badge-summary reads BadgeCountsStore uses.
    var fetchContactsResult: [FSContact]?

    var pendingFriendRequestCountResult: Int = 0
    var pendingFriendRequestCountError: Error?
    var pendingJoinSummaryResult: [FSJoinRequestSummaryRow] = []
    var pendingJoinSummaryError: Error?
    var pendingSummaryDelayNanoseconds: UInt64?
    private(set) var pendingFriendRequestCountCallCount = 0
    private(set) var pendingJoinSummaryCallCount = 0

    func fetchPendingFriendRequestCount(userId: String) async throws -> Int {
        pendingFriendRequestCountCallCount += 1
        if let pendingSummaryDelayNanoseconds { try await Task.sleep(nanoseconds: pendingSummaryDelayNanoseconds) }
        if let pendingFriendRequestCountError { throw pendingFriendRequestCountError }
        return pendingFriendRequestCountResult
    }

    /// BadgeCountsStore reads requester ids now; this fixture derives stable
    /// ids from the count seam so count-based tests keep working.
    func fetchPendingFriendRequestIds(userId: String) async throws -> [String] {
        let n = try await fetchPendingFriendRequestCount(userId: userId)
        return (0..<max(0, n)).map { "test-requester-\($0)" }
    }

    func fetchPendingJoinSummary(userId: String) async throws -> [FSJoinRequestSummaryRow] {
        pendingJoinSummaryCallCount += 1
        if let pendingSummaryDelayNanoseconds { try await Task.sleep(nanoseconds: pendingSummaryDelayNanoseconds) }
        if let pendingJoinSummaryError { throw pendingJoinSummaryError }
        return pendingJoinSummaryResult
    }

    // Controllable (task 20260904-compliance-security-fixes testing gate):
    // lets a test force the network fetch in ChatThreadViewModel.load() to
    // fail via `try?`, so `messages` is left exactly as the cache-first read
    // set it -- used by ChatThreadCacheIsolationRegressionTests to observe
    // the cache-first value alone, undisturbed by MockDataService's
    // userId-agnostic fixture overwriting it a moment later.
    var fetchFriendMessagesError: Error?
    // Controllable (task 20260908-chat-userid-exposure, testing step 3) --
    // lets a test hand ChatThreadViewModel.load() an exact fixture (e.g. an
    // incoming FSMessage whose `sender` is a specific raw from_user id) to
    // prove resolvedMessage(_:senderName:) stamps the right resolved name
    // onto it, instead of depending on MockDataService's fixed, userId-
    // agnostic mockMessages fixture.
    var fetchFriendMessagesResult: [FSMessage]?
    var fetchGroupMessagesResult: [FSMessage]?

    func fetchFriendMessages(userId: String, friendId: String) async throws -> [FSMessage] {
        if let fetchFriendMessagesError { throw fetchFriendMessagesError }
        if let fetchFriendMessagesResult { return fetchFriendMessagesResult }
        return try await MockDataService.shared.fetchFriendMessages(userId: userId, friendId: friendId)
    }

    // Task 20261001-chat-pagination testing: paging seams. `historyResult`
    // nil = fall through to the legacy fetch*Messages path (the protocol
    // default's behavior); `historyLimits` records the limit each load asked
    // for; `olderResults` is consumed FIFO by fetchOlderMessages (empty =
    // throws, matching the protocol default).
    var historyResult: FSMessageHistory?
    private(set) var historyLimits: [Int?] = []
    var olderResults: [Result<FSMessagePage, Error>] = []
    private(set) var olderCursors: [FSMessageCursor] = []

    func fetchMessageHistory(userId: String, contactId: String, isGroup: Bool, limit: Int?) async throws -> FSMessageHistory {
        historyLimits.append(limit)
        if limit != nil, let historyResult { return historyResult }
        return .legacy(isGroup
            ? try await fetchGroupMessages(userId: userId, groupId: contactId)
            : try await fetchFriendMessages(userId: userId, friendId: contactId))
    }

    func fetchOlderMessages(userId: String, contactId: String, isGroup: Bool, limit: Int, cursor: FSMessageCursor) async throws -> FSMessagePage {
        olderCursors.append(cursor)
        guard !olderResults.isEmpty else { throw AppError.networkError("Earlier messages unavailable.") }
        return try olderResults.removeFirst().get()
    }

    func fetchGroupMessages(userId: String, groupId: String) async throws -> [FSMessage] {
        if let fetchGroupMessagesResult { return fetchGroupMessagesResult }
        return try await MockDataService.shared.fetchGroupMessages(userId: userId, groupId: groupId)
    }

    // Stub conformance only (task 20260904-messaging-attachments) -- no test
    // in this file exercises attachment upload/GIF-search; delegates like the
    // other pass-through stubs above (e.g. fetchReplies/postReply) so this
    // double keeps satisfying DataServiceProtocol.
    func requestAttachmentUploadURL(userId: String, attachmentKind: String, contentType: String, sizeBytes: Int?) async throws -> FSUploadURLInfo {
        return try await MockDataService.shared.requestAttachmentUploadURL(userId: userId, attachmentKind: attachmentKind, contentType: contentType, sizeBytes: sizeBytes)
    }

    func uploadAttachment(fileData: Data, contentType: String, uploadInfo: FSUploadURLInfo) async throws {
        try await MockDataService.shared.uploadAttachment(fileData: fileData, contentType: contentType, uploadInfo: uploadInfo)
    }

    func searchGifs(query: String) async throws -> [FSGifResult] {
        return try await MockDataService.shared.searchGifs(query: query)
    }

    // Controllable/observable (task 20260905-gif-picker-default-browse,
    // testing step 4) -- GifPickerDefaultBrowseViewModelTests drives
    // GifSearchViewModel.fetchBrowse/loadMoreBrowse against a queue of
    // canned pages/errors (consumed in call order, falling back to
    // MockDataService.shared's own controllable-but-fixed pagination once
    // the queue is empty) so it can assert the ViewModel's own state
    // transitions (loading/error/append-not-replace/hasMore) independent of
    // any specific backend response.
    enum BrowseGifsOutcome {
        case success(results: [FSGifResult], nextPageToken: String?, hasMore: Bool)
        case failure(Error)
    }
    var browseGifsQueue: [BrowseGifsOutcome] = []
    private(set) var browseGifsPageTokens: [String?] = []

    func browseGifs(pageToken: String?) async throws -> (results: [FSGifResult], nextPageToken: String?, hasMore: Bool) {
        browseGifsPageTokens.append(pageToken)
        if !browseGifsQueue.isEmpty {
            switch browseGifsQueue.removeFirst() {
            case .success(let results, let nextPageToken, let hasMore):
                return (results, nextPageToken, hasMore)
            case .failure(let error):
                throw error
            }
        }
        return try await MockDataService.shared.browseGifs(pageToken: pageToken)
    }

    // Controllable / observable (task 20260905-pull-to-refresh-cache-clobber,
    // testing step) -- lets a test drive AccountViewModel.load()'s
    // fetchFriendRequests call through a genuine throw independently of the
    // other 6 concurrent fetches in the same load() call, and/or seed a
    // specific non-default result, mirroring the existing per-fetch seams
    // above (fetchAgentsResult/Error, fetchNotesCountResult/Error, etc.). An
    // unset result falls back to MockDataService's own (empty) fixture.
    var fetchFriendRequestsResult: [(id: String, username: String, profile_photo_url: String?)]?
    var fetchFriendRequestsError: Error?
    private(set) var fetchFriendRequestsCallCount = 0
    // Controllable (task 20260909-notes-account-refresh-data-loss, testing
    // step) -- proves AccountViewModel.load()'s fetchFriendRequests fix
    // (promoted to a real `async let` alongside its 6 siblings) actually
    // runs CONCURRENTLY with them rather than only starting once they've all
    // resolved. Forces a real suspension point (Task.sleep), same technique
    // as the sibling fetchAgentsDelayNanoseconds/fetchNotesCountDelayNanoseconds
    // seams above.
    var fetchFriendRequestsDelayNanoseconds: UInt64?

    func fetchFriendRequests(userId: String) async throws -> [(id: String, username: String, profile_photo_url: String?)] {
        fetchFriendRequestsCallCount += 1
        if let fetchFriendRequestsDelayNanoseconds {
            try await Task.sleep(nanoseconds: fetchFriendRequestsDelayNanoseconds)
        }
        if let fetchFriendRequestsError { throw fetchFriendRequestsError }
        if let fetchFriendRequestsResult { return fetchFriendRequestsResult }
        return try await MockDataService.shared.fetchFriendRequests(userId: userId)
    }

    // Stub conformance only (pre-existing gap from task 20260905-profile-photo,
    // which added these three to DataServiceProtocol without updating this
    // test double) -- no test in this file exercises the profile-photo
    // upload/confirm/remove flow; delegates like every other pass-through
    // stub above so this double keeps satisfying DataServiceProtocol.
    func requestProfilePhotoUploadURL(userId: String, contentType: String, sizeBytes: Int?) async throws -> FSUploadURLInfo {
        return try await MockDataService.shared.requestProfilePhotoUploadURL(userId: userId, contentType: contentType, sizeBytes: sizeBytes)
    }

    func confirmProfilePhoto(userId: String, objectKey: String) async throws -> String? {
        return try await MockDataService.shared.confirmProfilePhoto(userId: userId, objectKey: objectKey)
    }

    func removeProfilePhoto(userId: String) async throws {
        try await MockDataService.shared.removeProfilePhoto(userId: userId)
    }

    // Controllable/observable — used by DashboardViewModel.load() tests
    // (Dashboard's Editorial Hero Friend Activity card + check-in nudge).
    // `fetchFriendActivityResult` overrides the return value (e.g. `.empty`
    // for the "no friends"/"no recent activity" empty states); nil falls
    // back to MockDataService's populated fixture, matching every other
    // simple override seam in this double.
    var fetchFriendActivityResult: FSFriendActivityFeed?
    var fetchFriendActivityError: Error?
    var fetchFriendActivityDelayNanoseconds: UInt64?
    private(set) var fetchFriendActivityCallCount = 0

    func fetchFriendActivity(userId: String) async throws -> FSFriendActivityFeed {
        fetchFriendActivityCallCount += 1
        if let fetchFriendActivityDelayNanoseconds {
            try await Task.sleep(nanoseconds: fetchFriendActivityDelayNanoseconds)
        }
        if let fetchFriendActivityError { throw fetchFriendActivityError }
        if let fetchFriendActivityResult { return fetchFriendActivityResult }
        return try await MockDataService.shared.fetchFriendActivity(userId: userId)
    }

    func sendFriendRequest(userId: String, username: String) async throws {
        try await MockDataService.shared.sendFriendRequest(userId: userId, username: username)
    }

    func acceptFriendRequest(userId: String, username: String) async throws {
        try await MockDataService.shared.acceptFriendRequest(userId: userId, username: username)
    }

    // Controllable / observable (task 20260830-compliance-remediation, H6/H7)
    // -- used by DeleteAccountAndActionRevertRegressionTests to prove
    // ChatViewModel.removeFriend/leaveGroup and ChatRootView's
    // reportUser/blockUser revert their optimistic mutation and surface an
    // error instead of a bare `try?` no-op.
    var removeFriendError: Error?
    private(set) var removeFriendCallCount = 0
    var reportUserError: Error?
    private(set) var reportUserCallCount = 0
    var blockUserError: Error?
    private(set) var blockUserCallCount = 0

    func removeFriend(userId: String, friendId: String) async throws {
        removeFriendCallCount += 1
        if let removeFriendError { throw removeFriendError }
        try await MockDataService.shared.removeFriend(userId: userId, friendId: friendId)
    }

    func reportUser(reportedUserId: String, reason: String, detail: String) async throws {
        reportUserCallCount += 1
        if let reportUserError { throw reportUserError }
        try await MockDataService.shared.reportUser(reportedUserId: reportedUserId, reason: reason, detail: detail)
    }

    func blockUser(userId: String, blockedId: String) async throws {
        blockUserCallCount += 1
        if let blockUserError { throw blockUserError }
        try await MockDataService.shared.blockUser(userId: userId, blockedId: blockedId)
    }

    func unblockUser(userId: String, blockedId: String) async throws {
        try await MockDataService.shared.unblockUser(userId: userId, blockedId: blockedId)
    }

    // Controllable / observable (task 20260905-pull-to-refresh-cache-clobber,
    // testing step) -- lets a test drive BlockedUsersView.load()'s
    // fetchBlockedUsers call through a genuine throw, and/or seed a specific
    // (including genuinely-empty) result, mirroring every other simple
    // override seam on this double. An unset result falls back to
    // MockDataService's own (empty) fixture.
    var fetchBlockedUsersResult: [FSBlockedUser]?
    var fetchBlockedUsersError: Error?
    private(set) var fetchBlockedUsersCallCount = 0

    func fetchBlockedUsers(userId: String) async throws -> [FSBlockedUser] {
        fetchBlockedUsersCallCount += 1
        if let fetchBlockedUsersError { throw fetchBlockedUsersError }
        if let fetchBlockedUsersResult { return fetchBlockedUsersResult }
        return try await MockDataService.shared.fetchBlockedUsers(userId: userId)
    }

    // Controllable / observable (task 20260906-friend-nudges, testing gate
    // re-entry pass) -- lets DashboardCheckInNudgeTests drive
    // DashboardViewModel.sendCheckInNudge through each of NudgeResult's three
    // outcomes and observe exactly which (userId, friendId) pair was sent,
    // mirroring every other simple override seam on this double
    // (fetchFriendActivityResult, fetchBlockedUsersResult, ...). An unset
    // result falls back to MockDataService's fixed `.sent` stub, so every
    // OTHER suite using this double (which doesn't care about nudge outcomes)
    // is unaffected.
    var sendNudgeResult: NudgeResult?
    var sendNudgeDelayNanoseconds: UInt64?
    private(set) var sendNudgeCallCount = 0
    private(set) var lastSendNudgeUserId: String?
    private(set) var lastSendNudgeFriendId: String?

    func sendNudge(userId: String, friendId: String) async -> NudgeResult {
        sendNudgeCallCount += 1
        lastSendNudgeUserId = userId
        lastSendNudgeFriendId = friendId
        if let sendNudgeDelayNanoseconds {
            try? await Task.sleep(nanoseconds: sendNudgeDelayNanoseconds)
        }
        if let sendNudgeResult { return sendNudgeResult }
        return await MockDataService.shared.sendNudge(userId: userId, friendId: friendId)
    }

    func createGroup(userId: String, groupId: String, title: String, users: [String]) async throws {
        try await MockDataService.shared.createGroup(userId: userId, groupId: groupId, title: title, users: users)
    }

    func updateGroup(userId: String, groupId: String, title: String, users: [String]) async throws {
        try await MockDataService.shared.updateGroup(userId: userId, groupId: groupId, title: title, users: users)
    }

    var leaveGroupError: Error?
    private(set) var leaveGroupCallCount = 0

    func leaveGroup(userId: String, groupId: String) async throws {
        leaveGroupCallCount += 1
        if let leaveGroupError { throw leaveGroupError }
        try await MockDataService.shared.leaveGroup(userId: userId, groupId: groupId)
    }

    // Task 20260916-group-leave-deletes-group
    var deleteGroupError: Error?
    private(set) var deleteGroupCallCount = 0

    func deleteGroup(userId: String, groupId: String) async throws {
        deleteGroupCallCount += 1
        if let deleteGroupError { throw deleteGroupError }
        try await MockDataService.shared.deleteGroup(userId: userId, groupId: groupId)
    }

    func fetchSessionsForContact(contactId: String) async throws -> [FSSession] {
        return try await MockDataService.shared.fetchSessionsForContact(contactId: contactId)
    }

    func createSession(userId: String, devotion: FSSession, contactId: String) async throws -> String {
        return try await MockDataService.shared.createSession(userId: userId, devotion: devotion, contactId: contactId)
    }

    func updateSession(userId: String, sessionId: String, devotion: FSSession) async throws {
        try await MockDataService.shared.updateSession(userId: userId, sessionId: sessionId, devotion: devotion)
    }

    func deleteSession(userId: String, sessionId: String, devotion: FSSession) async throws {
        try await MockDataService.shared.deleteSession(userId: userId, sessionId: sessionId, devotion: devotion)
    }

    func joinSession(userId: String, sessionId: String) async throws {
        try await MockDataService.shared.joinSession(userId: userId, sessionId: sessionId)
    }

    func leaveSession(userId: String, sessionId: String) async throws {
        try await MockDataService.shared.leaveSession(userId: userId, sessionId: sessionId)
    }

    // Controllable seam (task 20260808-ios-backend-integration-audit, step 19)
    // for AppStateRegisterDeviceTokenErrorHandlingTests — proves the frontend
    // step 18 fix: NetworkService.registerDeviceToken now uses
    // checkedRequestRaw and AppState.registerDeviceToken replaced `try?` with
    // do/catch (logging on failure), so a rejected/failed registration is no
    // longer silently discarded outright.
    var registerDeviceTokenError: Error?
    private(set) var registerDeviceTokenCallCount = 0
    private(set) var lastRegisterDeviceTokenArgs: (userId: String, token: String)?

    func registerDeviceToken(userId: String, token: String) async throws {
        registerDeviceTokenCallCount += 1
        lastRegisterDeviceTokenArgs = (userId, token)
        if let registerDeviceTokenError { throw registerDeviceTokenError }
        try await MockDataService.shared.registerDeviceToken(userId: userId, token: token)
    }

    // DataServiceProtocol gained registerVoipDeviceToken (task
    // 20260916-callkit-voip-ring). Testing step (step 4) upgraded this from a
    // plain compile-fix forward into the same controllable seam
    // registerDeviceToken above already has -- VoipCallManagerAppStateTests
    // uses this to prove AppState.registerVoipDeviceToken(_:) actually calls
    // through with the right (userId, token) and that a rejected/failed
    // registration doesn't crash/hang the fire-and-forget Task, exactly
    // mirroring AppStateRegisterDeviceTokenErrorHandlingTests' coverage of
    // the plain-APNs sibling.
    var registerVoipDeviceTokenError: Error?
    private(set) var registerVoipDeviceTokenCallCount = 0
    private(set) var lastRegisterVoipDeviceTokenArgs: (userId: String, token: String)?

    func registerVoipDeviceToken(userId: String, token: String) async throws {
        registerVoipDeviceTokenCallCount += 1
        lastRegisterVoipDeviceTokenArgs = (userId, token)
        if let registerVoipDeviceTokenError { throw registerVoipDeviceTokenError }
        try await MockDataService.shared.registerVoipDeviceToken(userId: userId, token: token)
    }

    // Task 20261009-discussion-rooms testing: scripted main join-call result
    // (nil = forward to the mock as before) and the rooms API script used by
    // the SessionRoomsServiceProtocol conformance in CallRoomStateTests.swift.
    var joinCallResult: Result<ChimeJoinResponse, Error>?
    var joinCallCount = 0
    var roomsScript = RoomsScript()

    func joinCall(userId: String, sessionId: String) async throws -> ChimeJoinResponse {
        joinCallCount += 1
        if let r = joinCallResult { return try r.get() }
        return try await MockDataService.shared.joinCall(userId: userId, sessionId: sessionId)
    }

    // Observable (task 20260901-heartbeat-manual-trigger-button, testing step)
    // -- proves fireHeartbeatNow's success path really calls refreshUsage()
    // (which calls this), rather than merely assuming it from reading the
    // implementation. Behavior is unchanged (still forwards to
    // MockDataService.shared) for every pre-existing caller of this seam.
    private(set) var fetchUsageCallCount = 0

    /// Task 20261105-onboarding-redo (testing): lets a test pin the usage lookup
    /// (subscribed / free / thrown) for the walkthrough's entitlement gate.
    var fetchUsageOverride: Result<FSUsage?, Error>?

    func fetchUsage(userId: String) async throws -> FSUsage? {
        fetchUsageCallCount += 1
        if let o = fetchUsageOverride { return try o.get() }
        return try await MockDataService.shared.fetchUsage(userId: userId)
    }

    // Controllable / observable (task 20260905-pull-to-refresh-cache-clobber,
    // testing step) -- lets a test drive AccountViewModel.loadSubscription()'s
    // fetchUserSubscription call through a genuine throw, distinct from
    // MockDataService's own always-nil ("no active subscription") success
    // default -- the exact distinction loadSubscription()'s fix needs to get
    // right (a thrown failure must leave the previously-shown subscription
    // untouched; a proven nil success must still overwrite it).
    var fetchUserSubscriptionError: Error?
    private(set) var fetchUserSubscriptionCallCount = 0
    // Controllable (task 20260910-refresh-clobber-live-rootcause, testing
    // step) -- mirrors fetchAgentsDelayNanoseconds/fetchHeartbeatsDelayNanoseconds
    // above: lets a test hold this call in flight long enough for a SECOND,
    // genuinely-concurrent loadSubscription() call to land while the first is
    // still running, proving AccountViewModel.loadSubscription()'s in-flight
    // de-duplication guard (subscriptionLoadInFlight) collapses the two into
    // one real network call via actual wall-clock overlap, not just by
    // inspecting the guard flag directly.
    var fetchUserSubscriptionDelayNanoseconds: UInt64?

    func fetchUserSubscription(userId: String) async throws -> FSSubscription? {
        fetchUserSubscriptionCallCount += 1
        if let fetchUserSubscriptionDelayNanoseconds {
            try await Task.sleep(nanoseconds: fetchUserSubscriptionDelayNanoseconds)
        }
        if let fetchUserSubscriptionError { throw fetchUserSubscriptionError }
        return try await MockDataService.shared.fetchUserSubscription(userId: userId)
    }

    func startSubscription(userId: String, memberCount: Int, billing: FSBillingInfo?) async throws -> String {
        return try await MockDataService.shared.startSubscription(userId: userId, memberCount: memberCount, billing: billing)
    }

    // Controllable seam (task 20260808-ios-backend-integration-audit, step 16)
    // for AccountViewModelUpdateSeatsErrorHandlingTests — proves the frontend
    // step 15 fix (updateSubscriptionSeats now uses checkedRequestRaw, so a
    // 403/404 rejection actually throws instead of being silently discarded).
    var updateSubscriptionSeatsError: Error?
    private(set) var updateSubscriptionSeatsCallCount = 0
    private(set) var lastUpdateSubscriptionSeatsArgs: (subscriptionId: String, memberCount: Int)?

    func updateSubscriptionSeats(subscriptionId: String, memberCount: Int) async throws {
        updateSubscriptionSeatsCallCount += 1
        lastUpdateSubscriptionSeatsArgs = (subscriptionId, memberCount)
        if let updateSubscriptionSeatsError { throw updateSubscriptionSeatsError }
        try await MockDataService.shared.updateSubscriptionSeats(subscriptionId: subscriptionId, memberCount: memberCount)
    }

    func cancelSubscription(subscriptionId: String) async throws {
        try await MockDataService.shared.cancelSubscription(subscriptionId: subscriptionId)
    }

    func fetchSubMembers(subscriptionId: String) async throws -> [FSSubMember] {
        return try await MockDataService.shared.fetchSubMembers(subscriptionId: subscriptionId)
    }

    func removeSubMember(subscriptionId: String, userId: String) async throws {
        try await MockDataService.shared.removeSubMember(subscriptionId: subscriptionId, userId: userId)
    }

    func fetchSubRequests(subscriptionId: String) async throws -> [FSSubMember] {
        return try await MockDataService.shared.fetchSubRequests(subscriptionId: subscriptionId)
    }

    func fetchMySubRequests(userId: String) async throws -> [FSSubRequest] {
        return try await MockDataService.shared.fetchMySubRequests(userId: userId)
    }

    func requestJoinSubscription(subscriptionId: String, fromUserId: String) async throws {
        try await MockDataService.shared.requestJoinSubscription(subscriptionId: subscriptionId, fromUserId: fromUserId)
    }

    func acceptSubRequest(subscriptionId: String, fromUserId: String) async throws {
        try await MockDataService.shared.acceptSubRequest(subscriptionId: subscriptionId, fromUserId: fromUserId)
    }

    func declineSubRequest(subscriptionId: String, fromUserId: String) async throws {
        try await MockDataService.shared.declineSubRequest(subscriptionId: subscriptionId, fromUserId: fromUserId)
    }

    // Controllable seam (task 20260808-ios-backend-integration-audit, step 16)
    // for StoreKitManagerPurchaseSyncFailureTests — proves the frontend step 15
    // fix to the CRITICAL false-success purchase bug: StoreKitManager.purchase()
    // must NOT finish()/report success when this call throws.
    var syncAppleSubscriptionError:  Error?
    var syncAppleSubscriptionResult: FSSubscription?
    private(set) var syncAppleSubscriptionCallCount = 0
    private(set) var lastSyncAppleSubscriptionJWS: String?

    func syncAppleSubscription(userId: String, jws: String) async throws -> FSSubscription? {
        syncAppleSubscriptionCallCount += 1
        lastSyncAppleSubscriptionJWS = jws
        if let syncAppleSubscriptionError { throw syncAppleSubscriptionError }
        if let syncAppleSubscriptionResult { return syncAppleSubscriptionResult }
        return try await MockDataService.shared.syncAppleSubscription(userId: userId, jws: jws)
    }

    // Owner rewards seams (task 20261001-promo-owner-rewards testing).
    var rewardSummaryError:  Error?
    var rewardSummaryResult: FSRewardSummary?
    private(set) var rewardSummaryCallCount = 0
    var claimRewardError:  Error?
    var claimRewardResult: FSApplePromoSignature?
    private(set) var claimRewardCallCount = 0

    func fetchRewardSummary(userId: String) async throws -> FSRewardSummary? {
        rewardSummaryCallCount += 1
        if let rewardSummaryError { throw rewardSummaryError }
        return rewardSummaryResult
    }

    func claimAppleReward(userId: String) async throws -> FSApplePromoSignature {
        claimRewardCallCount += 1
        if let claimRewardError { throw claimRewardError }
        if let claimRewardResult { return claimRewardResult }
        throw AppError.networkError("no claim result configured")
    }
}

// MARK: - Tests

@MainActor
final class AppStateAuthAccountTests: XCTestCase {

    private func makeSignedInAppState(service: ThrowingTestDataService) -> AppState {
        let appState = AppState(service: service)
        // Simulate a signed-in session the way restoreSession()/persist() would.
        appState.currentUser = FSUser(user_id: "user-123", username: "alice", email: "alice@example.com")
        appState.isAuthenticated = true
        return appState
    }

    // MARK: Finding 1 — signOut() must invalidate the server-side session

    /// Before the fix, AppState.signOut() never called any network method at
    /// all, so the backend's session row/cookie stayed valid for up to 30
    /// days after an on-device "sign out". This proves the server-side
    /// logout is now actually invoked as part of signing out.
    func test_signOut_invokesServerSideLogout() async throws {
        let service = ThrowingTestDataService()
        let appState = makeSignedInAppState(service: service)

        appState.signOut()
        // signOut() fires the network call as a detached best-effort Task;
        // give it a beat to run before asserting it happened.
        try await Task.sleep(nanoseconds: 200_000_000)

        XCTAssertEqual(service.logoutCallCount, 1,
                        "signOut() must call the backend's POST /logout (service.logout()) exactly once, not zero times")
    }

    /// Local sign-out must remain unconditional even if the server-side
    /// logout call fails (e.g. the device is offline) — a user must never be
    /// stuck "signed in" locally just because a network call failed. This is
    /// the flip side of finding 1: adding the server call must not regress
    /// the pre-existing (correct) local-clear behavior.
    func test_signOut_clearsLocalSessionSynchronously_evenWhenServerLogoutFails() async throws {
        let service = ThrowingTestDataService()
        service.logoutError = AppError.networkError("offline")
        let appState = makeSignedInAppState(service: service)

        appState.signOut()

        // Local state must already be cleared by the time signOut() returns,
        // i.e. it does not wait on (or depend on the outcome of) the
        // fire-and-forget server call.
        XCTAssertNil(appState.currentUser)
        XCTAssertFalse(appState.isAuthenticated)

        // The failing server call must still have been attempted (not skipped).
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(service.logoutCallCount, 1)
    }

    // MARK: Finding 2 — acceptTerms() must not clear the gate on failure

    /// Before the fix: `try? await service.acceptTerms(...)` followed by an
    /// unconditional `termsReacceptRequired = false` — a failed acceptance
    /// still cleared the blocking re-consent gate, letting a user past a
    /// required ToS acceptance without the backend ever recording it.
    func test_acceptTerms_doesNotClearGate_whenServerCallFails() async {
        let service = ThrowingTestDataService()
        service.acceptTermsError = AppError.networkError("server error")
        let appState = makeSignedInAppState(service: service)
        appState.termsReacceptRequired = true

        do {
            try await appState.acceptTerms()
            XCTFail("acceptTerms() must propagate the underlying failure, not swallow it")
        } catch {
            // expected
        }

        XCTAssertTrue(appState.termsReacceptRequired,
                       "the re-consent gate must stay up when the server call failed — clearing it would let the user past required ToS acceptance without it being recorded")
        XCTAssertEqual(service.acceptTermsCallCount, 1)
    }

    /// Happy path: a successful call still clears the gate exactly as before.
    func test_acceptTerms_clearsGate_onSuccess() async throws {
        let service = ThrowingTestDataService()
        let appState = makeSignedInAppState(service: service)
        appState.termsReacceptRequired = true

        try await appState.acceptTerms()

        XCTAssertFalse(appState.termsReacceptRequired)
        XCTAssertEqual(service.acceptTermsCallCount, 1)
        XCTAssertEqual(service.lastAcceptTermsUserId, "user-123")
    }
}

// MARK: - Addendum, task 20260905-profile-photo-avatar-gaps — restoreSession()
// must refresh currentUser from the server so a photo uploaded in a PRIOR
// session shows up on cold launch, not just initials.
//
// Root cause: restoreSession() rebuilds a bare FSUser straight from
// @AppStorage (user_id/username/email only) with no profile_photo_url (or
// any other server-only field), and nothing used to ever refresh it back
// into currentUser afterward — so every currentUser-sourced avatar (e.g.
// this chat thread's own-sent-message bubble via
// MessageDisplayGroup.grouped's `me:` param) stayed initials-only for a
// photo that genuinely existed server-side, until the next explicit
// upload/save. Fixed by having restoreSession() kick off a best-effort
// background fetchUser()+updateUser() refresh, guarded against a racing
// sign-out.
//
// These tests drive the real restoreSession() (unlike makeSignedInAppState
// above, which deliberately bypasses it) by seeding UserDefaults.standard
// with the same "fs_user_id"/"fs_username"/"fs_email" keys AppState's own
// @AppStorage properties read — carefully saved and restored around each
// test so no state leaks into other tests or this machine's simulator.
final class RestoreSessionPhotoBackfillTests: XCTestCase {
    private var savedUserId: String?
    private var savedUsername: String?
    private var savedEmail: String?

    override func setUp() {
        super.setUp()
        let d = UserDefaults.standard
        savedUserId = d.string(forKey: "fs_user_id")
        savedUsername = d.string(forKey: "fs_username")
        savedEmail = d.string(forKey: "fs_email")
    }

    override func tearDown() {
        let d = UserDefaults.standard
        restoreOrRemove(d, "fs_user_id", savedUserId)
        restoreOrRemove(d, "fs_username", savedUsername)
        restoreOrRemove(d, "fs_email", savedEmail)
        super.tearDown()
    }

    private func restoreOrRemove(_ d: UserDefaults, _ key: String, _ value: String?) {
        if let value { d.set(value, forKey: key) } else { d.removeObject(forKey: key) }
    }

    private func seedPriorSession(userId: String = "user-restore-1", username: String = "restoreUser", email: String = "restore@example.com") {
        let d = UserDefaults.standard
        d.set(userId, forKey: "fs_user_id")
        d.set(username, forKey: "fs_username")
        d.set(email, forKey: "fs_email")
    }

    @MainActor
    func test_restoreSession_backfillsProfilePhotoUrl_fromAFreshServerFetch() async throws {
        seedPriorSession(userId: "user-restore-1")
        let service = ThrowingTestDataService()
        service.fetchUserResult = FSUser(
            user_id: "user-restore-1", username: "restoreUser", email: "restore@example.com",
            profile_photo_url: "https://example.com/photo.jpg"
        )

        let appState = AppState(service: service)

        // Immediately after init, restoreSession()'s synchronous half has
        // already rebuilt a bare (photo-less) user from @AppStorage.
        XCTAssertEqual(appState.currentUser?.user_id, "user-restore-1")
        XCTAssertNil(appState.currentUser?.profile_photo_url,
                     "the synchronously-rebuilt bare user must not already carry a photo — proves the fix's refresh, not this fixture, supplies it")

        // The background refresh Task needs a beat to complete.
        try await Task.sleep(nanoseconds: 200_000_000)

        XCTAssertEqual(service.fetchUserCallCount, 1)
        XCTAssertEqual(service.lastFetchUserId, "user-restore-1")
        XCTAssertEqual(appState.currentUser?.profile_photo_url, "https://example.com/photo.jpg",
                       "restoreSession() must backfill profile_photo_url (and any other server-only field) from a fresh fetchUser() call, so a photo uploaded in a prior session shows up on cold launch")
    }

    @MainActor
    func test_restoreSession_leavesBareCachedUserInPlace_whenTheBackgroundFetchFails() async throws {
        seedPriorSession(userId: "user-restore-2")
        let service = ThrowingTestDataService()
        service.fetchUserError = AppError.networkError("offline")

        let appState = AppState(service: service)
        try await Task.sleep(nanoseconds: 200_000_000)

        XCTAssertEqual(service.fetchUserCallCount, 1)
        XCTAssertEqual(appState.currentUser?.user_id, "user-restore-2",
                       "a failed best-effort refresh must leave the bare cached user in place — same as before this fix — not clear the session or crash")
        XCTAssertTrue(appState.isAuthenticated)
    }

    @MainActor
    func test_restoreSession_refreshDoesNotClobberANewerSignIn_whenSignOutRacesAhead() async throws {
        seedPriorSession(userId: "user-restore-3")
        let service = ThrowingTestDataService()
        service.fetchUserResult = FSUser(
            user_id: "user-restore-3", username: "restoreUser", email: "restore@example.com",
            profile_photo_url: "https://example.com/photo.jpg"
        )

        let appState = AppState(service: service)
        // Sign out before the background refresh Task has had a chance to
        // run — the guard (storedUserId == uid at completion time) must
        // stop the now-stale fetch result from resurrecting a cleared
        // session's currentUser.
        appState.signOut()
        try await Task.sleep(nanoseconds: 200_000_000)

        XCTAssertNil(appState.currentUser,
                     "a racing sign-out must win — the stale background refresh must not repopulate currentUser after signOut() already cleared it")
        XCTAssertFalse(appState.isAuthenticated)
    }
}
