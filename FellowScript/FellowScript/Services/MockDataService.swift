// SOURCE: frontend/src/context/AuthContext.jsx, all hooks
// DEPENDENCY: Models.swift
// Provides realistic stub data so the UI renders without a live backend.
// Conforms to DataServiceProtocol so NetworkService can replace it transparently.

import Foundation

// ── Notes pagination ─────────────────────────────────────────────────────────

/// One backend-capped (15-per-request) keyset-paginated page of notes, as
/// returned by GET /notes/{userId} and GET /{userId}/{groupId}/notes.
/// `nextCursorCreatedAt`/`nextCursorId` anchor the following page to this
/// page's last row's own (created_at, _id) rather than a row *position* --
/// pass them straight back as the next call's cursor params. `hasMore` is
/// true iff this page came back full (== NOTES_PAGE_SIZE rows); false means
/// the true end of the list, so the caller should stop paging even though a
/// cursor may still be present.
struct NotesPage {
    var notes:               [String: FSNote]
    var nextCursorCreatedAt: String?
    var nextCursorId:        String?
    var hasMore:             Bool
}

// ── Nudge (task 20260906-friend-nudges) ────────────────────────────────────────

/// The three UI-relevant outcomes of a `sendNudge` call, already collapsed
/// from the backend's more granular rejection reasons (not-friend/blocked,
/// feature disabled, no device token, delivery failure -- all of those are
/// `.failed`) so every nudge-trigger surface switches over the exact same
/// three cases rather than re-deriving them from an `AppError`.
enum NudgeResult: Equatable {
    case sent
    case rateLimited
    case failed
}

// ── Protocol ─────────────────────────────────────────────────────────────────

protocol DataServiceProtocol {
    var apiBase: String { get }
    var wsBase:  String { get }

    // Auth
    func signIn(username: String, password: String) async throws -> FSUser
    func signUp(username: String, email: String, password: String, termsAccepted: Bool) async throws -> FSUser
    func signInWithGoogle(credential: String, termsAccepted: Bool) async throws -> FSUser
    func signInWithApple(identityToken: String, fullName: String?, email: String?, termsAccepted: Bool) async throws -> FSUser
    func acceptTerms(userId: String) async throws
    func logout() async throws
    /// Task 20261002-shared-foundation: GET /app/capabilities. Throws on any failure.
    func fetchCapabilities() async throws -> FSCapabilities
    /// Task 20270102-collab-testflight-gate: proves a TestFlight install for this session.
    func sendTestFlightProof() async
    // Task 20261010-reaction-highlight-push: GET/PUT /notification/{id}/push-preferences.
    func fetchFriendHighlightPush(userId: String) async throws -> Bool
    func setFriendHighlightPush(userId: String, enabled: Bool) async throws
    // Task 20261012-notification-settings: full per-type map.
    func fetchPushPreferences(userId: String) async throws -> [String: Bool]
    func setPushPreference(userId: String, key: String, enabled: Bool) async throws -> [String: Bool]
    // Task 20261016-push-notifications-and-ui: toggles plus reminder times.
    func fetchPushPreferenceSnapshot(userId: String) async throws -> PushPreferenceSnapshot
    func setPushPreferenceValue(userId: String, key: String, value: Any) async throws -> PushPreferenceSnapshot

    // Two-factor authentication
    func verifyMfaLogin(userId: String, code: String) async throws -> FSUser
    func mfaEnable() async throws
    func mfaConfirm(code: String) async throws
    func mfaDisable(password: String) async throws

    // Password reset
    func requestPasswordReset(email: String) async throws

    // User
    func fetchUser(userId: String) async throws -> FSUser
    func updateUser(userId: String, body: [String: String]) async throws -> FSUser
    func deleteUser(userId: String) async throws

    // Notes (read) -- every GET-notes call is capped server-side (SQL LIMIT,
    // not client-side slicing) at NOTES_PAGE_SIZE (15) and keyset-paginated;
    // pass a previous page's nextCursorCreatedAt/nextCursorId back to fetch
    // the following page, or nil/nil for the first page. There is no
    // unpaginated full-fetch mode -- fetchNotesCount below is the dedicated
    // path for callers that only need a total.
    func fetchNotes(userId: String, cursorCreatedAt: String?, cursorId: String?) async throws -> NotesPage
    func fetchGroupNotes(userId: String, groupId: String, cursorCreatedAt: String?, cursorId: String?) async throws -> NotesPage
    func fetchNotesCount(userId: String) async throws -> Int

    // Notes (keyword search) -- task 20260903-notes-keyword-search. Segment-
    // scoped exactly like fetchNotes/fetchGroupNotes above (Personal vs a
    // specific group), matching title/text. Unlike those, this is bounded
    // by the query itself rather than a keyset page, so it returns every
    // match in one flat dict -- no cursor, no hasMore.
    func searchNotes(userId: String, query: String) async throws -> [String: FSNote]
    func searchGroupNotes(userId: String, groupId: String, query: String) async throws -> [String: FSNote]

    // Notes (single fetch by id) -- task 20260903-friend-activity-note-navigation.
    // Backs the Friend Activity hero card's note-preview tap target: fetches
    // one note the caller may not own (a friend's shared group note), so
    // unlike the segment-scoped reads above this is permission-checked
    // server-side per-call (GET /notes/{user_id}/note/{note_id}, `user_id`
    // is the *viewer*) rather than merely scoped to the caller's own notes.
    // Throws AppError.networkError with the identical user-facing message
    // for both a missing note and one the viewer can no longer see -- the
    // server returns the identical response for both, so the client can't
    // and shouldn't try to distinguish them either.
    func fetchNote(userId: String, noteId: String) async throws -> FSNote

    // Notes (write)
    func saveNote(_ note: FSNote, editingId: String?, userId: String) async throws -> String
    func deleteNote(noteId: String, userId: String) async throws

    // Notes (replies) -- NoteDetailView's Option A reply section. Route to
    // the group or personal replies endpoint depending on whether groupId
    // is empty (pass note.group_id straight through). reply.user in
    // postReply must be the authenticated caller (the backend 403s
    // otherwise); callers append the returned id locally rather than
    // refetching, mirroring saveNote's optimistic id-swap pattern above.
    func fetchReplies(userId: String, noteId: String, groupId: String) async throws -> [FSNote]
    func postReply(_ reply: FSNote, noteId: String) async throws -> String

    // Highlights
    func fetchHighlights(userId: String) async throws -> [String: String]
    func saveHighlight(userId: String, book: String, chapter: Int, verse: Int, color: String) async throws
    func clearHighlight(userId: String, key: String) async throws
    // Verse reactions (task 20261009-verse-reactions) -- NetworkService+Highlights.swift.
    // Default implementations live there.
    func fetchHighlightsWithReactions(userId: String) async throws -> [String: FSVerseHighlight]
    func saveVerseReaction(userId: String, book: String, chapter: Int, verse: Int, color: String?, emoji: String) async throws
    // Task 20261227-joined-highlights-fellowship.
    func fetchHighlightSharing(userId: String) async throws -> FSHighlightSharing?
    func setHighlightSharing(userId: String, share: Bool) async throws
    func fetchFriendChapterHighlights(userId: String, book: String, chapter: Int) async throws -> [FSFriendHighlights]
    func saveHighlightPassage(userId: String, book: String, chapter: Int, verseStart: Int, verseEnd: Int, color: String) async throws -> String
    func removeHighlightPassage(userId: String, book: String, chapter: Int, verseStart: Int, verseEnd: Int) async throws
    func searchHighlightPassages(userId: String, query: String, limit: Int?, cursorTimestamp: String?, cursorId: String?, cursorKey: String?) async throws -> FSHighlightSearchPage
    func searchHighlights(userId: String, query: String, limit: Int?, cursorTimestamp: String?, cursorId: String?, cursorKey: String?) async throws -> FSHighlightSearchPage

    // Bookmarks
    func fetchBookmarks(userId: String) async throws -> [String: String]
    func saveBookmark(userId: String, book: String, chapter: Int, label: String) async throws
    func removeBookmark(userId: String, key: String) async throws

    // Agents (read)
    func fetchAgents(userId: String) async throws -> [FSAgent]
    func fetchAgentMessages(userId: String, agentId: String) async throws -> [FSAgentMessage]
    // Multi-chat (flag `agent_chats`): list/create chats, and chat-scoped history.
    func fetchAgentChats(userId: String, agentId: String) async throws -> [FSAgentChat]
    func createAgentChat(userId: String, agentId: String) async throws -> FSAgentChat
    func fetchAgentMessages(userId: String, agentId: String, chatId: String) async throws -> [FSAgentMessage]
    // Ask AI chats only (/ask-ai surface). Both throw AgentChatMutationError
    // for 404 (notFound) and 422 (invalidTitle).
    func renameAgentChat(userId: String, chatId: String, title: String) async throws -> FSAgentChat
    func deleteAgentChat(userId: String, chatId: String) async throws
    func fetchHeartbeats(userId: String, agentId: String) async throws -> [FSHeartbeat]

    // Agents (write)
    func createAgent(userId: String, role: String) async throws -> FSAgent
    func updateAgent(userId: String, agentId: String, enabled: Bool) async throws
    func renameAgent(userId: String, agentId: String, name: String) async throws
    func deleteAgent(userId: String, agentId: String) async throws
    // idempotencyKey (task 20260905-heartbeat-timezone-duplicate-bugs, step
    // 2/4): a client-generated per-save-attempt token threaded through to
    // the server's `idempotency_key` body field so a rapid double-tap or
    // client retry that lands two requests still yields exactly one
    // persisted row (server enforces a UNIQUE index on
    // (user_id, agent_id, idempotency_key), see api/db.py). nil is
    // accepted for callers that predate this token (the server mints its
    // own in that case, with no dedup protection).
    func addHeartbeat(userId: String, agentId: String, heartbeat: FSHeartbeat, idempotencyKey: String?) async throws
    func deleteHeartbeat(userId: String, agentId: String, heartbeatId: String) async throws
    func updateHeartbeat(userId: String, heartbeatId: String, heartbeat: FSHeartbeat) async throws
    // Always a forced/manual fire server-side (see NetworkService's
    // implementation) — the only caller is the "execute now" trigger, which
    // per task 20260901-heartbeat-manual-force-fire must succeed regardless
    // of any earlier fire today. A successful call returns {"success": ...};
    // a skip now only means the narrower same-instant concurrent-forced-fire
    // race, e.g. {"skipped": "a forced fire for this event is already in
    // progress"} — it can no longer mean "already fired today".
    func commitHeartbeat(userId: String, agentId: String, heartbeatId: String, prompt: String) async throws -> [String: String]
    func summarizeSession(userId: String, agentId: String, session: FSSession, groupId: String) async throws
    /// Same request, but reports whether the server answered `deferred: true`
    /// (another paid attendee still counted present, so no note yet). The
    /// default implementation (below) calls `summarizeSession` and reports
    /// false, so mocks need no change.
    func summarizeSessionReportingDeferral(userId: String, agentId: String, session: FSSession, groupId: String) async throws -> Bool

    // Contacts + messages
    func fetchContacts(userId: String) async throws -> ([FSContact], [String: FSGroup])
    func fetchFriendMessages(userId: String, friendId: String) async throws -> [FSMessage]
    func fetchGroupMessages(userId: String, groupId: String) async throws -> [FSMessage]

    // Task 20261001-chat-pagination. Optional-by-default requirements (see the
    // extension below): a conformer that does not implement them keeps the
    // legacy full-history behaviour, so paging is opt-in per service.
    /// Same as fetchContacts(userId:), but previews use limit=1 where the
    /// capability for that conversation kind is on.
    func fetchContacts(userId: String, capabilities: FSCapabilities) async throws -> ([FSContact], [String: FSGroup])
    /// `limit` nil = legacy full history; non-nil = ask for the newest page.
    func fetchMessageHistory(userId: String, contactId: String, isGroup: Bool, limit: Int?) async throws -> FSMessageHistory
    func fetchOlderMessages(userId: String, contactId: String, isGroup: Bool, limit: Int, cursor: FSMessageCursor) async throws -> FSMessagePage

    // Threads + message delete (task 20261001-message-threads) --
    // NetworkService+Threads.swift. Default implementations throw there.
    func fetchThreads(userId: String, groupId: String, limit: Int, cursorTimestamp: String?, cursorId: String?) async throws -> FSThreadsPage
    func createThread(userId: String, groupId: String, messageId: String) async throws -> FSThreadSummary
    func fetchThreadMessages(userId: String, groupId: String, threadId: String, limit: Int, cursor: FSMessageCursor?) async throws -> FSMessagePage
    func renameThread(userId: String, groupId: String, threadId: String, title: String) async throws -> FSThreadSummary
    func deleteThread(userId: String, groupId: String, threadId: String) async throws
    func markThreadRead(userId: String, groupId: String, threadId: String) async throws
    func addThreadMessageReaction(userId: String, groupId: String, threadId: String, messageId: String, emoji: String) async throws -> ReactionSummary
    func removeThreadMessageReaction(userId: String, groupId: String, threadId: String, messageId: String, emoji: String) async throws -> ReactionSummary
    func pinThreadMessage(userId: String, groupId: String, threadId: String, messageId: String) async throws
    func unpinThreadMessage(userId: String, groupId: String, threadId: String, messageId: String) async throws
    func deleteGroupMessage(userId: String, groupId: String, messageId: String) async throws -> FSMessageDeleteResult
    func restoreGroupMessage(userId: String, groupId: String, messageId: String) async throws

    // Group join requests, owner side (task 20261011-join-requests-ios-email) --
    // NetworkService+JoinRequests.swift. Default implementations throw there.
    func fetchJoinRequests(userId: String, groupId: String) async throws -> FSJoinRequestsList
    func approveJoinRequest(userId: String, groupId: String, requestId: String) async throws
    func denyJoinRequest(userId: String, groupId: String, requestId: String, blockReapply: Bool) async throws -> Int
    func undoDenyJoinRequest(userId: String, groupId: String, requestId: String) async throws
    func setAcceptingJoinRequests(userId: String, groupId: String, accepting: Bool) async throws

    // Badge summaries (task 20261016-notification-badges-logic) -- NetworkService+BadgeSummaries.swift.
    func fetchPendingFriendRequestCount(userId: String) async throws -> Int
    func fetchPendingFriendRequestIds(userId: String) async throws -> [String]
    func fetchPendingJoinSummary(userId: String) async throws -> [FSJoinRequestSummaryRow]

    // Message reactions (task 20261010-chat-reactions) -- NetworkService+Reactions.swift.
    // Default implementations throw there.
    func addMessageReaction(userId: String, messageId: String, emoji: String) async throws -> ReactionSummary
    func removeMessageReaction(userId: String, messageId: String, emoji: String) async throws -> ReactionSummary

    // Message pins (task 20261012-message-pins) -- NetworkService+Pins.swift.
    // Default implementations throw there.
    func pinMessage(userId: String, messageId: String) async throws
    func unpinMessage(userId: String, messageId: String) async throws
    func fetchPins(userId: String, contactId: String, isGroup: Bool, limit: Int, offset: Int) async throws -> FSPinPage

    // Attachments (task 20260904-messaging-attachments): request a presigned
    // S3 POST policy, then upload the raw bytes directly to S3 with it — the
    // server never receives them. GIF search is a thin authenticated proxy
    // so the provider API key never reaches the client.
    func requestAttachmentUploadURL(userId: String, attachmentKind: String, contentType: String, sizeBytes: Int?) async throws -> FSUploadURLInfo
    func uploadAttachment(fileData: Data, contentType: String, uploadInfo: FSUploadURLInfo) async throws
    func searchGifs(query: String) async throws -> [FSGifResult]
    // Task 20260905-gif-picker-default-browse: default/trending browse page
    // shown before any query is typed, paginated via an opaque page token
    // the caller passes back unmodified (design gate §7).
    func browseGifs(pageToken: String?) async throws -> (results: [FSGifResult], nextPageToken: String?, hasMore: Bool)

    // Profile photo (task 20260905-profile-photo): same presigned-S3-POST
    // wire contract as the attachment upload above (uploadAttachment is
    // reused verbatim for the raw-bytes step) -- only the URL-request/
    // confirm/remove endpoints differ, since a profile photo is always the
    // "image" kind and lives under its own S3 prefix + `users` column.
    func requestProfilePhotoUploadURL(userId: String, contentType: String, sizeBytes: Int?) async throws -> FSUploadURLInfo
    func confirmProfilePhoto(userId: String, objectKey: String) async throws -> String?
    func removeProfilePhoto(userId: String) async throws

    // Friends
    // Task 20260905-profile-photo-avatar-gaps: widened to carry
    // `profile_photo_url` (the backend, friends.py's get_requests(), already
    // resolves a fresh presigned GET here -- this client tuple simply
    // discarded it before this fix) so AccountView+Profile.swift's
    // friendRequestsSection can render the requester's real photo.
    func fetchFriendRequests(userId: String) async throws -> [(id: String, username: String, profile_photo_url: String?)]
    func sendFriendRequest(userId: String, username: String) async throws
    func acceptFriendRequest(userId: String, username: String) async throws
    func removeFriend(userId: String, friendId: String) async throws
    // Task 20261030-user-profiles: profile read / own-bio edit / id-keyed friend
    // request+accept. Defaults (throwing) live in NetworkService+Profile.swift so
    // existing conformers need no stubs.
    func fetchProfile(targetId: String) async throws -> FSProfile
    func updateBio(userId: String, bio: String?) async throws -> String?
    func sendProfileFriendRequest(targetId: String) async throws
    func acceptProfileFriendRequest(targetId: String) async throws
    // Task 20261030-profile-everywhere: recipient declines an incoming request (204 always).
    func declineFriendRequest(userId: String, senderId: String) async throws
    // Dashboard's Friend Activity hero card -- friend-only, block-respecting
    // read of each friend's most recent public note + a "check in" nudge
    // candidate. See FSFriendActivityFeed for the response shape.
    func fetchFriendActivity(userId: String) async throws -> FSFriendActivityFeed
    // Task 20260906-friend-nudges: sends a fixed, non-user-authored "come
    // back and study" push to a friend (POST
    // /friends/{userId}/{friendId}/nudge). Shared by every nudge-trigger
    // surface -- today, CheckInRow's send action; eventually, the avatar-tile
    // nudge control specced in the sibling /design task
    // 20260906-friend-activity-avatar-row once its tile restyle lands -- so
    // success/rate-limited/failed classification lives in exactly one place.
    // Deliberately non-throwing: the backend's specific rejection reasons
    // (not-friend/blocked, disabled, rate-limited, delivery failure) already
    // collapse to one of NudgeResult's three UI-relevant outcomes inside the
    // NetworkService implementation, so callers never sniff AppError cases.
    func sendNudge(userId: String, friendId: String) async -> NudgeResult

    // Reports / Blocks (Guideline 1.2)
    func reportUser(reportedUserId: String, reason: String, detail: String) async throws
    // Task 20261128-chat-voice-messages (defaults in NetworkService+Voice.swift).
    func fetchVoiceURL(userId: String, messageId: String) async throws -> FSVoiceURLResult
    func reportMessage(contentType: String, contentId: String, reportedUserId: String,
                       reason: String, detail: String) async throws
    func blockUser(userId: String, blockedId: String) async throws
    func unblockUser(userId: String, blockedId: String) async throws
    func fetchBlockedUsers(userId: String) async throws -> [FSBlockedUser]

    // Groups
    func createGroup(userId: String, groupId: String, title: String, users: [String]) async throws
    func updateGroup(userId: String, groupId: String, title: String, users: [String]) async throws
    // Leaving removes only the caller from the group's roster (task
    // 20260916-group-leave-deletes-group) -- POST /groups/{userId}/{groupId}/leave,
    // distinct from deleteGroup below, which is the deliberate, owner-gated
    // full-group deletion (DELETE /groups/{userId}/{groupId}).
    func leaveGroup(userId: String, groupId: String) async throws
    func deleteGroup(userId: String, groupId: String) async throws

    // Group info panel (task 20260929-group-info-panel) -- member-only
    // endpoints in api/routes/group_info.py. Default implementations below
    // throw (never fabricate); NetworkService supplies the real ones.
    func fetchGroupInfo(userId: String, groupId: String) async throws -> FSGroupInfo
    func renameGroup(userId: String, groupId: String, title: String) async throws -> String
    func setGroupMuted(userId: String, groupId: String, muted: Bool) async throws -> Bool
    func setGroupMaxMembers(userId: String, groupId: String, maxMembers: Int?) async throws -> Int?
    func requestGroupPhotoUploadURL(userId: String, groupId: String, contentType: String, sizeBytes: Int?) async throws -> FSUploadURLInfo
    func confirmGroupPhoto(userId: String, groupId: String, objectKey: String) async throws -> String?
    func removeGroupPhoto(userId: String, groupId: String) async throws -> String?
    func fetchGroupGallery(userId: String, groupId: String, kind: String?, cursorTimestamp: String?, cursorId: String?) async throws -> FSGalleryPage
    // Task 20261017-chat-mentions: GET /groups/{u}/{g}/mention-members. The
    // default implementation (extension below) throws; NetworkService has the real one.
    func fetchMentionMembers(userId: String, groupId: String) async throws -> [FSMentionCandidate]

    // Group invite links (task 20260929-group-invite-links) -- api/routes/invites.py.
    // Default implementations throw (never fabricate); NetworkService supplies the real ones.
    func previewInvite(token: String) async throws -> FSInvitePreview
    func redeemInvite(userId: String, token: String) async throws -> FSInviteRedeemResult
    func listGroupInvites(userId: String, groupId: String) async throws -> FSInviteList
    func createGroupInvite(userId: String, groupId: String, expiresInDays: Int?, maxUses: Int) async throws -> FSInviteCreated
    func revealGroupInvite(userId: String, inviteId: String) async throws -> String
    func revokeInvite(userId: String, inviteId: String) async throws
    func resetGroupInvites(userId: String, groupId: String) async throws -> Int
    // Subscription-seat invite links (task 20260930-subscription-seat-invites): plan owner only.
    func listSubscriptionInvites(userId: String, subscriptionId: String) async throws -> FSInviteList
    func createSubscriptionInvite(userId: String, subscriptionId: String, expiresInDays: Int, maxUses: Int) async throws -> FSInviteCreated
    func resetSubscriptionInvites(userId: String, subscriptionId: String) async throws -> Int

    // Sessions / Devotions
    func fetchSessionsForContact(contactId: String) async throws -> [FSSession]
    func createSession(userId: String, devotion: FSSession, contactId: String) async throws -> String
    func updateSession(userId: String, sessionId: String, devotion: FSSession) async throws
    func deleteSession(userId: String, sessionId: String, devotion: FSSession) async throws
    func joinSession(userId: String, sessionId: String) async throws
    func leaveSession(userId: String, sessionId: String) async throws

    // Notifications (device-token registration + push delivery only — the
    // user-authored notification CRUD/trigger surface was removed in
    // 20260826-ios-notification-ui-removal, matching the backend removal in
    // 20260826-activity-based-notifications)
    func registerDeviceToken(userId: String, token: String) async throws
    // Task 20260916-callkit-voip-ring: distinct from registerDeviceToken
    // above -- a PushKit VoIP token is a different token type/table
    // (voip_device_tokens) from the plain APNs remote-notification token,
    // registered separately so ring delivery can tell "no VoIP token" apart
    // from "no plain push token" (see DevotionManager.voip_device_tokens_bulk).
    func registerVoipDeviceToken(userId: String, token: String) async throws

    // Chime calls
    func joinCall(userId: String, sessionId: String) async throws -> ChimeJoinResponse

    // Ring group members from an active call (task 20260916-call-ring-members)
    // -- POST /devotions/ring. Each requested target is authorized/rate-limited
    // independently server-side and reported back the same way, so this stays
    // throwing (a transport/decode failure or a 403/404 from the endpoint
    // itself being disabled/misauthorized) rather than collapsing into a
    // single UI-relevant enum the way sendNudge's single-target NudgeResult
    // does -- RingMembersSheet needs the full per-target map to drive N
    // independent row states from one response.
    func ringMembers(userId: String, sessionId: String, targetIds: [String]) async throws -> [String: RingResult]

    // Subscriptions
    func fetchUsage(userId: String) async throws -> FSUsage?
    func fetchUserSubscription(userId: String) async throws -> FSSubscription?
    func startSubscription(userId: String, memberCount: Int, billing: FSBillingInfo?) async throws -> String
    func updateSubscriptionSeats(subscriptionId: String, memberCount: Int) async throws
    func cancelSubscription(subscriptionId: String) async throws
    func fetchSubMembers(subscriptionId: String) async throws -> [FSSubMember]
    func removeSubMember(subscriptionId: String, userId: String) async throws
    func fetchSubRequests(subscriptionId: String) async throws -> [FSSubMember]
    func fetchMySubRequests(userId: String) async throws -> [FSSubRequest]
    func requestJoinSubscription(subscriptionId: String, fromUserId: String) async throws
    func acceptSubRequest(subscriptionId: String, fromUserId: String) async throws
    func declineSubRequest(subscriptionId: String, fromUserId: String) async throws
    func syncAppleSubscription(userId: String, jws: String) async throws -> FSSubscription?
    /// Server price quote for the US web checkout (task 20261117-web-only-payments).
    func fetchSeatQuote(seats: Int) async throws -> FSSeatQuote
    // Owner rewards (task 20261001-promo-owner-rewards). Default implementations
    // (extension below) report "unavailable"; NetworkService supplies the real ones.
    func fetchRewardSummary(userId: String) async throws -> FSRewardSummary?
    func claimAppleReward(userId: String) async throws -> FSApplePromoSignature
    // Friend invite codes + iOS offer-code redemption (task 20261003-ios-friend-offer-code-redeem).
    // Default implementations (extension below) report "unavailable"; NetworkService supplies the real ones.
    func fetchFriendCode(userId: String) async throws -> FSFriendCode?
    func requestIosOfferCode(userId: String, code: String) async throws -> FSIosOfferCode
    func signUp(username: String, email: String, password: String, termsAccepted: Bool, inviteCode: String?) async throws -> FSUser
}

extension DataServiceProtocol {
    func fetchContacts(userId: String, capabilities: FSCapabilities) async throws -> ([FSContact], [String: FSGroup]) {
        try await fetchContacts(userId: userId)
    }

    func fetchMessageHistory(userId: String, contactId: String, isGroup: Bool, limit: Int?) async throws -> FSMessageHistory {
        .legacy(isGroup
            ? try await fetchGroupMessages(userId: userId, groupId: contactId)
            : try await fetchFriendMessages(userId: userId, friendId: contactId))
    }

    func fetchOlderMessages(userId: String, contactId: String, isGroup: Bool, limit: Int, cursor: FSMessageCursor) async throws -> FSMessagePage {
        throw AppError.networkError("Earlier messages unavailable.")
    }
}

// Task 20260929-group-info-panel: default implementations so existing
// conformers (MockDataService, test doubles) keep compiling. They throw
// rather than return invented values (throw-not-fabricate); only
// NetworkService talks to the real endpoints.
// Task 20261117-web-only-payments: default so existing conformers keep compiling;
// throws rather than inventing a price (callers show "See price on the website").
extension DataServiceProtocol {
    func fetchSeatQuote(seats: Int) async throws -> FSSeatQuote {
        throw AppError.networkError("Price unavailable.")
    }
}

extension DataServiceProtocol {
    private var groupInfoUnsupported: AppError { AppError.networkError("Group info isn't available right now.") }
    func fetchGroupInfo(userId: String, groupId: String) async throws -> FSGroupInfo { throw groupInfoUnsupported }
    func fetchMentionMembers(userId: String, groupId: String) async throws -> [FSMentionCandidate] { throw groupInfoUnsupported }
    func renameGroup(userId: String, groupId: String, title: String) async throws -> String { throw groupInfoUnsupported }
    func setGroupMuted(userId: String, groupId: String, muted: Bool) async throws -> Bool { throw groupInfoUnsupported }
    func setGroupMaxMembers(userId: String, groupId: String, maxMembers: Int?) async throws -> Int? { throw groupInfoUnsupported }
    func requestGroupPhotoUploadURL(userId: String, groupId: String, contentType: String, sizeBytes: Int?) async throws -> FSUploadURLInfo { throw groupInfoUnsupported }
    func confirmGroupPhoto(userId: String, groupId: String, objectKey: String) async throws -> String? { throw groupInfoUnsupported }
    func removeGroupPhoto(userId: String, groupId: String) async throws -> String? { throw groupInfoUnsupported }
    func fetchGroupGallery(userId: String, groupId: String, kind: String?, cursorTimestamp: String?, cursorId: String?) async throws -> FSGalleryPage { throw groupInfoUnsupported }
}

// Task 20261002-shared-foundation: default so existing conformers keep
// compiling; throws (callers map to FSCapabilities.allOff), never invents "on".
extension DataServiceProtocol {
    func sendTestFlightProof() async {}
    func fetchCapabilities() async throws -> FSCapabilities {
        throw AppError.networkError("Capabilities unavailable.")
    }
    func fetchFriendHighlightPush(userId: String) async throws -> Bool {
        throw AppError.networkError("Notification settings unavailable.")
    }
    func setFriendHighlightPush(userId: String, enabled: Bool) async throws {
        throw AppError.networkError("Notification settings unavailable.")
    }
    func fetchPushPreferences(userId: String) async throws -> [String: Bool] {
        throw AppError.networkError("Notification settings unavailable.")
    }
    func setPushPreference(userId: String, key: String, enabled: Bool) async throws -> [String: Bool] {
        throw AppError.networkError("Notification settings unavailable.")
    }
    func fetchPushPreferenceSnapshot(userId: String) async throws -> PushPreferenceSnapshot {
        throw AppError.networkError("Notification settings unavailable.")
    }
    func setPushPreferenceValue(userId: String, key: String, value: Any) async throws -> PushPreferenceSnapshot {
        throw AppError.networkError("Notification settings unavailable.")
    }
}

extension DataServiceProtocol {
    func fetchRewardSummary(userId: String) async throws -> FSRewardSummary? { nil }
    func claimAppleReward(userId: String) async throws -> FSApplePromoSignature {
        throw AppError.networkError("Rewards aren't available right now.")
    }
    func fetchFriendCode(userId: String) async throws -> FSFriendCode? { nil }
    func requestIosOfferCode(userId: String, code: String) async throws -> FSIosOfferCode {
        throw InviteCodeError.disabled
    }
    func signUp(username: String, email: String, password: String, termsAccepted: Bool, inviteCode: String?) async throws -> FSUser {
        try await signUp(username: username, email: email, password: password, termsAccepted: termsAccepted)
    }
}

extension DataServiceProtocol {
    private var invitesUnsupported: InviteAPIError { InviteAPIError(status: 0, code: nil, message: "Invite links aren't available right now.") }
    func previewInvite(token: String) async throws -> FSInvitePreview { throw invitesUnsupported }
    func redeemInvite(userId: String, token: String) async throws -> FSInviteRedeemResult { throw invitesUnsupported }
    func listGroupInvites(userId: String, groupId: String) async throws -> FSInviteList { throw invitesUnsupported }
    func createGroupInvite(userId: String, groupId: String, expiresInDays: Int?, maxUses: Int) async throws -> FSInviteCreated { throw invitesUnsupported }
    func revealGroupInvite(userId: String, inviteId: String) async throws -> String { throw invitesUnsupported }
    func revokeInvite(userId: String, inviteId: String) async throws { throw invitesUnsupported }
    func resetGroupInvites(userId: String, groupId: String) async throws -> Int { throw invitesUnsupported }
    func listSubscriptionInvites(userId: String, subscriptionId: String) async throws -> FSInviteList { throw invitesUnsupported }
    func createSubscriptionInvite(userId: String, subscriptionId: String, expiresInDays: Int, maxUses: Int) async throws -> FSInviteCreated { throw invitesUnsupported }
    func resetSubscriptionInvites(userId: String, subscriptionId: String) async throws -> Int { throw invitesUnsupported }
}

// ── Mock data ─────────────────────────────────────────────────────────────────

final class MockDataService: DataServiceProtocol {
    static let shared = MockDataService()
    private init() {}

    let apiBase = "https://fellowscript.com/api"
    let wsBase  = "wss://fellowscript.com/api"

    // ── Static stubs ──────────────────────────────────────────────────────────

    static let mockUser = FSUser(
        user_id:  "60aa9553-b147-4e09-9a6e-b3e3abcf57f0",
        username: "jacob",
        email:    "jacob@example.com",
        friends:  ["friend-001", "friend-002"],
        groups:   ["group-abc"],
        notes:    [:],
        highlights: [:]
    )

    // The timezone `fetchUser` returns — deliberately different from
    // `mockUser.timezone` (Codable default "UTC"), which is what `signIn`
    // returns and what a cold-launch `appState.currentUser` snapshot is seeded
    // with. This mirrors a real account that has previously saved a non-UTC
    // timezone: the backend/fetch path has that real value, while a pre-fetch
    // snapshot only ever has the placeholder default. Lets tests distinguish
    // "the stale pre-fetch snapshot" from "the freshly-fetched profile" — the
    // exact distinction at the heart of the 20260808-timezone-display-stale-utc
    // regression (AccountView's `.task` used to seed its Timezone row from the
    // former instead of the latter).
    static let mockFetchedTimezone = "America/Los_Angeles"

    static let mockNotes: [String: FSNote] = {
        let n1 = FSNote(
            id: "note-001", user: mockUser.user_id,
            title: "Sunday Service 06/28",
            text: "Pastor Ed spoke on the courage of faith — David's inquiry before battle showed complete dependence on God.",
            public: false, group_id: "", is_reply: false,
            timestamp: "2026-06-28 20:10:22",
            verses: [[.string("1 Samuel"), .int(23), .int(2)]], replies: []
        )
        let n2 = FSNote(
            id: "note-002", user: mockUser.user_id,
            title: "Psalm 23 Reflection",
            text: "<b>The Lord is my shepherd</b> — what does it mean to lack nothing?",
            public: false, group_id: "", is_reply: false,
            timestamp: "2026-06-22 09:30:00",
            verses: [[.string("Psalms"), .int(23), .int(1)]], replies: []
        )
        let n3 = FSNote(
            id: "note-003", user: mockUser.user_id,
            title: "Grace and Truth",
            text: "John opens with the Word becoming flesh. Grace and truth came through Jesus Christ.",
            public: false, group_id: "", is_reply: false,
            timestamp: "2026-06-15 18:45:00",
            verses: [[.string("John"), .int(1), .int(14)]], replies: []
        )
        // Group note — visible in the Community Activity widget
        let n4 = FSNote(
            id: "note-grp-001", user: mockUser.user_id,
            title: "Romans 8 Study Notes",
            text: "<p>Walking by the Spirit — what does it mean to set the mind on the Spirit?</p>",
            public: true, group_id: "group-abc", is_reply: false,
            timestamp: "2026-07-08T10:15:00Z",
            verses: [[.string("Romans"), .int(8), .int(1)]], replies: []
        )
        // Long personal note (task 20260829-note-detail-toolbar-edge-blur,
        // testing gate): a dedicated long-body fixture, newest timestamp so
        // it sorts to the top of the Notes list, purely so
        // NoteDetailToolbarEdgeBlurUITests has a body tall enough to actually
        // reach the top of the ScrollView underneath NoteDetailView's
        // feathered toolbar scrim -- none of the four notes above are long
        // enough to exercise the anti-scroll-collision guard this task's
        // acceptance criteria requires confirming live. Additive only: no
        // existing test asserts on MockDataService.mockNotes' count or this
        // note's absence (checked: the "Pastor Ed"/"Sunday Service" fixtures
        // referenced by DashboardEmptyStateTests/NoteResumeCardContinueIslandTests
        // construct their own independent FSNote literals, not this dictionary).
        let n5 = FSNote(
            id: "note-long-001", user: mockUser.user_id,
            title: "Long-Form Study Notes",
            text: Array(repeating:
                "Pastor Ed continued the study on the courage of faith, walking verse by verse through the passage and drawing out how complete dependence on God shaped every decision David made before the battle. ",
                count: 40).joined(),
            public: false, group_id: "", is_reply: false,
            timestamp: "2026-08-29 08:00:00",
            verses: [[.string("1 Samuel"), .int(23), .int(2)]], replies: []
        )
        // Group note authored by someone else (screenshot pass for tasks
        // 20260829-notes-edit-author-gate and 20260829-notes-first-reply-
        // empty-state -- neither task ever got a retained on-device
        // screenshot). The only pre-existing group note (note-grp-001) is
        // authored by the current mock user with `username` left unset
        // entirely, which only ever exercises NotesListView.isAuthor /
        // NoteDetailView.canEdit's deny-by-default "undecoded author"
        // fallback -- never the genuine "someone else's note" comparison
        // branch those gates exist for. This fixture is explicitly authored
        // by a different mock user (Sarah) so both gates render their real,
        // intended state live: no Edit/Delete affordance in NotesListView's
        // swipe/context-menu or NoteDetailView's toolbar. It also has zero
        // replies (absent from mockReplies below), covering the first-reply
        // empty-state fixture need with the same note. Additive only, same
        // reasoning as note-long-001 above -- no existing test asserts on
        // MockDataService.mockNotes' count or this note's absence.
        let n6 = FSNote(
            id: "note-grp-002", user: "friend-001", username: "Sarah",
            title: "Wednesday Group Reflections",
            text: "<p>What stood out to everyone from this week's passage?</p>",
            public: true, group_id: "group-abc", is_reply: false,
            timestamp: "2026-08-20T09:00:00Z",
            verses: [[.string("Romans"), .int(8), .int(6)]], replies: []
        )
        return ["note-001": n1, "note-002": n2, "note-003": n3, "note-grp-001": n4, "note-long-001": n5, "note-grp-002": n6]
    }()

    // Keyed by parent note id. Exercises NoteDetailView's Option A reply
    // section in previews/UI tests: two authored replies plus one
    // author-less reply (empty username -- a real backend state, not
    // hypothetical, per FSNote.username's doc comment) so the card's
    // omit-monogram-and-name fallback gets covered without a live backend.
    static let mockReplies: [String: [FSNote]] = [
        "note-grp-001": [
            FSNote(id: "reply-001", user: "friend-001", username: "Sarah",
                   title: "", text: "This really convicted me this week — I keep defaulting to a flesh mindset without even noticing it.",
                   public: true, group_id: "group-abc", is_reply: true,
                   timestamp: "2026-07-08T11:02:00Z"),
            FSNote(id: "reply-002", user: "friend-002", username: "Marcus",
                   title: "", text: "Good breakdown. I think verse 6 ties right back into this too.",
                   public: true, group_id: "group-abc", is_reply: true,
                   timestamp: "2026-07-08T13:40:00Z"),
            FSNote(id: "reply-003", user: "", username: "",
                   title: "", text: "Amen to this.",
                   public: true, group_id: "group-abc", is_reply: true,
                   timestamp: "2026-07-08T15:00:00Z"),
        ],
    ]

    static let mockHighlights: [String: String] = [
        "John-1-1": "#F5E642",
        "John-1-14": "#7EB8E0",
        "Psalms-23-1": "#6DBF7E",
        "1 Samuel-23-2": "#B07EE0",
        "Genesis-1-1": "#F5E642",
    ]

    static let mockBookmarks: [String: String] = [
        "John-1": "Gospel of John",
        "Psalms-23": "The Shepherd's Psalm",
        "Genesis-1": "",
    ]

    static let mockAgents: [FSAgent] = [
        FSAgent(
            id: "agent-001", user_id: mockUser.user_id,
            role: "You are a spiritual mentor focused on New Testament theology.",
            enabled: true, chats: []
        )
    ]

    static let mockContacts: [FSContact] = [
        // lastMessageSenderId (task 20260920-chat-self-sent-unread-badge):
        // both fixtures' preview text reads as the *other* person's message
        // (Sarah's/Marcus's), so their sender ids are the friends' own ids,
        // not mockUser -- keeps these previews representative of the real
        // fetchContacts shape now that it threads a sender id. lastMessageAt
        // stays "" here as before (these are the "no message yet" preview
        // fixtures, not exercising hasUnread's timestamp path), so this has
        // no behavioral effect on its own -- it's purely so a preview/test
        // relying on this fixture's shape isn't silently missing the field.
        FSContact(id: "friend-001", name: "Sarah",  type: .friend, preview: "See you at Bible study!",
                  lastMessageSenderId: "friend-001"),
        FSContact(id: "friend-002", name: "Marcus", type: .friend, preview: "Romans 8 is incredible",
                  lastMessageSenderId: "friend-002"),
        // creatorId: mockUser.user_id — mirrors create_group() always stamping
        // the real creator (task 20260916-group-leave-deletes-group), and lets
        // the mock/UI-testing target exercise the owner-authorized "Delete
        // Group" affordance (ChatRootView.groupsList) without a live backend.
        FSContact(id: "group-abc",  name: "Wednesday Night Study", type: .group,
                  preview: "Session tomorrow at 7pm",
                  toUsers: [mockUser.user_id, "friend-001", "friend-002"],
                  memberNames: ["Sarah", "Marcus"],
                  creatorId: mockUser.user_id,
                  lastMessageSenderId: "friend-001"),
    ]

    // Mirrors the mockup's placeholder copy ("Sarah wrote a note today" /
    // "Check in with Sarah · It's been 6 days"), sourced from mock friends
    // "friend-001"/"friend-002" (Sarah/Marcus) so the Dashboard preview reads
    // identically to the finalized Editorial Hero design.
    static let mockFriendActivity = FSFriendActivityFeed(
        friends_active: [
            FSFriendActivityEntry(
                friend_id: "friend-001", username: "Sarah",
                last_active_at: "2026-08-26T09:14:00Z",
                activity_type: "note_created",
                note_preview: FSFriendNotePreview(
                    note_id: "note-sarah-001", title: "Morning reflection",
                    text: "Started reading Psalm 23 again this morning. Reminded me how much I need to slow down and actually listen instead of just reading…",
                    timestamp: "2026-08-26T09:14:00Z"
                ),
                highlight_preview: nil
            ),
            // Task 20260904-friend-activity-push-triggers: demonstrates the
            // new verse_highlighted entry shape (real verse content via
            // highlight_preview, Round 2's friendship-alone visibility
            // widening) in previews/mock-mode rather than only note-backed
            // entries.
            FSFriendActivityEntry(
                friend_id: "friend-002", username: "Marcus",
                last_active_at: "2026-08-24T18:40:00Z",
                activity_type: "verse_highlighted",
                note_preview: nil,
                highlight_preview: FSFriendHighlightPreview(
                    book: "Romans", chapter: 8, verse: 28,
                    color: "#5B9BD5",
                    verse_text: "And we know that in all things God works for the good of those who love him, who have been called according to his purpose.",
                    timestamp: "2026-08-24T18:40:00Z"
                )
            ),
        ],
        check_in_candidates: [
            FSCheckInCandidate(friend_id: "friend-001", username: "Sarah", days_since_contact: 6),
            FSCheckInCandidate(friend_id: "friend-002", username: "Marcus", days_since_contact: 12),
        ]
    )

    static let mockMessages: [FSMessage] = [
        FSMessage(id: "m1", text: "Did everyone finish the Psalm 23 reading?",          mine: false, sender: "Sarah",  timestamp: "2026-06-28T09:00:00"),
        FSMessage(id: "m2", text: "Yes! Verse 4 really stood out to me this time.",     mine: true,  sender: "",       timestamp: "2026-06-28T09:05:00"),
        FSMessage(id: "m3", text: "The valley of the shadow of death — walking through, not camping there.", mine: false, sender: "Marcus", timestamp: "2026-06-28T09:08:00"),
        FSMessage(id: "m4", text: "That's such a good point Marcus. See everyone Wednesday.", mine: true, sender: "", timestamp: "2026-06-28T09:12:00"),
    ]

    static let mockAgentMessages: [FSAgentMessage] = [
        FSAgentMessage(id: "am1", text: "Welcome! I'm here to help you explore Scripture. What are you studying today?", mine: false, timestamp: "2026-06-27T08:00:00"),
        FSAgentMessage(id: "am2", text: "I'm going through John chapter 1 and want to understand the concept of the Logos.", mine: true, timestamp: "2026-06-27T08:01:00"),
        FSAgentMessage(id: "am3", text: "The Logos in John 1 draws on both Jewish Wisdom tradition and Greek philosophical thought. John brilliantly redeems this concept by declaring that this eternal Word became flesh (v.14).", mine: false, timestamp: "2026-06-27T08:02:00", sources: [FSAgentSource(n: 1, title: "The Logos in John 1", domain: "ligonier.org", url: "https://www.ligonier.org/learn/articles/logos", tradition: "protestant"), FSAgentSource(n: 2, title: "Catholic Encyclopedia: Logos", domain: "newadvent.org", url: "https://www.newadvent.org/cathen/09328a.htm", tradition: "catholic"), FSAgentSource(n: 3, title: "John Calvin, Commentary on John, chapter 1")]),
    ]

    // Task 20260920-session-join-window-gating (testing step 4 fixup):
    // time_start/time_end used to be a hardcoded past literal
    // ("2026-07-02T19:00:00"/"...20:30:00"). That was harmless before this
    // task, but this same task's new FSSession.isJoinWindowOpen gating
    // evaluates any date before "today" as permanently closed -- so the
    // fixed-past fixture silently disabled every Join affordance backed by
    // it (SessionBanner, SessionDetailSheet, and the UI tests that reach
    // them, e.g. CallBarNavOverlapUITests) regardless of which UI path
    // reaches Join, independent of the sibling chat-sessions-submenu work.
    // Compute the window relative to `Date()` instead so the fixture is
    // always in-window (already open, generous end bound) whenever a test
    // actually runs, using the same bare/no-timezone ISO shape
    // ("yyyy-MM-dd'T'HH:mm:ss") the original literal used --
    // parseFlexibleISO8601's no-timezone fallback branch already covers it.
    private static func bareISOString(_ date: Date) -> String {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd'T'HH:mm:ss"
        f.timeZone = .current
        f.locale = Locale(identifier: "en_US_POSIX")
        return f.string(from: date)
    }

    static let mockSession = FSSession(
        id: "sess-001", title: "Wednesday Night Study",
        time_start: bareISOString(Date().addingTimeInterval(-5 * 60)),
        time_end: bareISOString(Date().addingTimeInterval(60 * 60)),
        verses: ["John-1-1", "John-1-14"],
        prompts: ["What does it mean that the Word became flesh?"],
        recurring: true, summarize: true, group_id: "group-abc",
        creator_id: mockUser.user_id, participants: [mockUser.user_id]
    )

    // Demo Events (heartbeat) fixture — task 20260902-onboarding-tour-real-
    // screenshots. AccountView's Events section (vm.events, populated from
    // fetchHeartbeats) previously always rendered empty ("No events yet.")
    // under MockDataService, which is a real gap for the onboarding tour's
    // EVENTS step: its screenshot must show populated, representative
    // content, not an empty state. One-off seeding only, per the intake
    // spec's explicitly in-scope allowance ("Any one-off seeding of a demo/
    // sample account's content ... a scheduled event ... purely so the
    // screenshots look populated") — not a durable feature change. All 31
    // timestamps slots filled so `scheduleSummary` reads "Every day",
    // matching the daily-devotional framing already used by the tour's
    // (now-deleted) hand-drawn MockHeartbeat mock.
    static let mockHeartbeat = FSHeartbeat(
        id: "heartbeat-001", agent_id: mockAgents[0].id, user_id: mockUser.user_id,
        timestamps: Array(repeating: "13:00", count: 31),
        prompt: "Reflect on a Psalm and how God's faithfulness applies to my day.",
        group_id: nil
    )

    // ── Protocol conformance ──────────────────────────────────────────────────

    // Auth
    func signIn(username: String, password: String) async throws -> FSUser {
        try await Task.sleep(nanoseconds: 600_000_000)
        guard username == "jacob" && password == "password" else {
            throw AppError.authFailed("Invalid username or password.")
        }
        return Self.mockUser
    }

    func signUp(username: String, email: String, password: String, termsAccepted: Bool) async throws -> FSUser {
        try await Task.sleep(nanoseconds: 600_000_000)
        guard termsAccepted else { throw AppError.authFailed("You must accept the Terms of Service to create an account.") }
        return FSUser(user_id: UUID().uuidString, username: username, email: email)
    }

    func signInWithGoogle(credential: String, termsAccepted: Bool) async throws -> FSUser {
        try await Task.sleep(nanoseconds: 600_000_000)
        return FSUser(user_id: UUID().uuidString, username: "google_user", email: "google@example.com")
    }

    func signInWithApple(identityToken: String, fullName: String?, email: String?, termsAccepted: Bool) async throws -> FSUser {
        try await Task.sleep(nanoseconds: 600_000_000)
        return FSUser(user_id: UUID().uuidString,
                      username: fullName ?? "apple_user",
                      email: email ?? "apple@example.com")
    }

    func acceptTerms(userId: String) async throws {}
    func logout() async throws {}

    func verifyMfaLogin(userId: String, code: String) async throws -> FSUser {
        try await Task.sleep(nanoseconds: 600_000_000)
        guard code == "123456" else { throw AppError.authFailed("Invalid or expired code.") }
        return Self.mockUser
    }
    func mfaEnable() async throws {}
    func mfaConfirm(code: String) async throws {}
    func mfaDisable(password: String) async throws {}

    func requestPasswordReset(email: String) async throws {}

    // User
    func fetchUser(userId: String) async throws -> FSUser {
        var freshUser = Self.mockUser
        freshUser.timezone = Self.mockFetchedTimezone
        return freshUser
    }
    func updateUser(userId: String, body: [String: String]) async throws -> FSUser { Self.mockUser }
    func deleteUser(userId: String) async throws {}

    // Notes -- the mock fixture set is well under one page, so every mock
    // "page" is the whole (small) collection with hasMore false, regardless
    // of the cursor passed in.
    func fetchNotes(userId: String, cursorCreatedAt: String?, cursorId: String?) async throws -> NotesPage {
        NotesPage(notes: Self.mockNotes, nextCursorCreatedAt: nil, nextCursorId: nil, hasMore: false)
    }
    func fetchGroupNotes(userId: String, groupId: String, cursorCreatedAt: String?, cursorId: String?) async throws -> NotesPage {
        NotesPage(notes: [:], nextCursorCreatedAt: nil, nextCursorId: nil, hasMore: false)
    }
    func fetchNotesCount(userId: String) async throws -> Int { Self.mockNotes.count }

    // Keyword search over the same small mock fixture set -- case-insensitive
    // substring match against title/text, mirroring the backend's ILIKE
    // behavior closely enough for previews/tests that run against this mock.
    func searchNotes(userId: String, query: String) async throws -> [String: FSNote] {
        let q = query.lowercased()
        guard !q.isEmpty else { return [:] }
        return Self.mockNotes.filter { _, note in
            note.title.lowercased().contains(q) || note.text.lowercased().contains(q)
        }
    }
    func searchGroupNotes(userId: String, groupId: String, query: String) async throws -> [String: FSNote] { [:] }

    // Mirrors the real endpoint's IDOR-safe contract: a missing/unknown id
    // throws the same AppError.notFound a not-visible-to-this-viewer note
    // would, so previews/tests exercising the tap-to-open flow's error path
    // don't need a second mock fixture set to simulate "denied" separately
    // from "doesn't exist" -- the server never lets the client tell them
    // apart either.
    func fetchNote(userId: String, noteId: String) async throws -> FSNote {
        guard let note = Self.mockNotes[noteId] else {
            throw AppError.networkError("That note is no longer available.")
        }
        return note
    }

    func saveNote(_ note: FSNote, editingId: String?, userId: String) async throws -> String {
        editingId ?? note.id
    }

    func deleteNote(noteId: String, userId: String) async throws {}

    func fetchReplies(userId: String, noteId: String, groupId: String) async throws -> [FSNote] {
        Self.mockReplies[noteId] ?? []
    }

    func postReply(_ reply: FSNote, noteId: String) async throws -> String {
        UUID().uuidString
    }

    // Highlights
    func fetchHighlights(userId: String) async throws -> [String: String] {
        Self.isUITestingHighlights ? Self.fellowshipOwnHighlights.mapValues(\.color) : Self.mockHighlights
    }
    func saveHighlight(userId: String, book: String, chapter: Int, verse: Int, color: String) async throws {}
    func clearHighlight(userId: String, key: String) async throws {}

    // Bookmarks
    func fetchBookmarks(userId: String) async throws -> [String: String] { Self.mockBookmarks }
    func saveBookmark(userId: String, book: String, chapter: Int, label: String) async throws {}
    func removeBookmark(userId: String, key: String) async throws {}

    // Agents
    func fetchAgents(userId: String) async throws -> [FSAgent] { Self.mockAgents }

    func fetchAgentMessages(userId: String, agentId: String) async throws -> [FSAgentMessage] {
        Self.mockAgentMessages
    }

    /// UI-TESTING-ASKAI (test-only, task 20261221-askai-chat-redesign): the Ask AI
    /// segment is on, with the three rows and the cited reply used by the screenshots.
    static var isUITestingAskAi: Bool { ProcessInfo.processInfo.arguments.contains("UI-TESTING-ASKAI") }

    static var mockAgentChats: [FSAgentChat] {
        if isUITestingAskAi {
            let now = ISO8601DateFormatter().string(from: Date())
            return [
                FSAgentChat(id: "chat-001", title: "Patience in James 1", createdAt: now, lastMessageAt: now),
                FSAgentChat(id: "chat-002", title: "Who was Melchizedek?", createdAt: "2026-12-19T08:00:00", lastMessageAt: "2026-12-19T08:02:00"),
                FSAgentChat(id: "chat-003", title: "New chat", createdAt: "2026-12-14T08:00:00", lastMessageAt: "2026-12-14T08:02:00"),
            ]
        }
        return [FSAgentChat(id: "chat-001", title: "John chapter 1", createdAt: "2026-06-27T08:00:00", lastMessageAt: "2026-06-27T08:02:00")]
    }

    static let askAiRedesignMessages: [FSAgentMessage] = [
        FSAgentMessage(id: "ra1", text: "What does James mean by letting patience have its perfect work?", mine: true, timestamp: "2026-12-22T08:00:00"),
        FSAgentMessage(id: "ra2", text: "James 1:4 describes endurance as **still being built** in you while the trial lasts. [1][2]\n\n> Let steadfastness have its full effect, that you may be perfect and complete, lacking in nothing. \u{2014} James 1:4\n\nRomans 5:3 follows the same line: suffering produces endurance. [3]\n\nWhere are you being asked to stay put right now?", mine: false, timestamp: "2026-12-22T08:00:30", sources: [
            FSAgentSource(n: 1, title: "What does \u{201C}perfect\u{201D} mean in James 1:4?", domain: "biblestudytools.com", url: "https://www.biblestudytools.com/james-1-4", tradition: "protestant"),
            FSAgentSource(n: 2, title: "Catechism of the Catholic Church: Hope and endurance", domain: "vatican.va", url: "https://www.vatican.va/archive/ccc", tradition: "catholic"),
            FSAgentSource(n: 3, title: "On Patience, Homily Series", domain: "oca.org", url: "https://www.oca.org/patience", tradition: "orthodox"),
        ]),
    ]

    func fetchAgentChats(userId: String, agentId: String) async throws -> [FSAgentChat] { Self.mockAgentChats }

    func createAgentChat(userId: String, agentId: String) async throws -> FSAgentChat {
        FSAgentChat(id: UUID().uuidString)
    }

    func renameAgentChat(userId: String, chatId: String, title: String) async throws -> FSAgentChat {
        FSAgentChat(id: chatId, title: title)
    }

    func deleteAgentChat(userId: String, chatId: String) async throws {}

    func fetchAgentMessages(userId: String, agentId: String, chatId: String) async throws -> [FSAgentMessage] {
        if Self.isUITestingAskAi { return chatId == "chat-001" ? Self.askAiRedesignMessages : [] }
        return chatId == Self.mockAgentChats[0].id ? Self.mockAgentMessages : []
    }

    func fetchHeartbeats(userId: String, agentId: String) async throws -> [FSHeartbeat] {
        (agentId == Self.mockHeartbeat.agent_id || agentId == FSAgent.askAiId) ? [Self.mockHeartbeat] : []
    }

    func createAgent(userId: String, role: String) async throws -> FSAgent {
        FSAgent(id: UUID().uuidString, user_id: userId, role: role, enabled: true, chats: [])
    }

    func updateAgent(userId: String, agentId: String, enabled: Bool) async throws {}
    func renameAgent(userId: String, agentId: String, name: String) async throws {}
    func deleteAgent(userId: String, agentId: String) async throws {}

    func addHeartbeat(userId: String, agentId: String, heartbeat: FSHeartbeat, idempotencyKey: String?) async throws {}
    func deleteHeartbeat(userId: String, agentId: String, heartbeatId: String) async throws {}
    func updateHeartbeat(userId: String, heartbeatId: String, heartbeat: FSHeartbeat) async throws {}

    func commitHeartbeat(userId: String, agentId: String, heartbeatId: String, prompt: String) async throws -> [String: String] {
        ["success": "saved note"]
    }

    func summarizeSession(userId: String, agentId: String, session: FSSession, groupId: String) async throws {}

    // Contacts + messages
    func fetchContacts(userId: String) async throws -> ([FSContact], [String: FSGroup]) {
        // UI-TESTING-NO-FRIENDS (additive, task 20261106-chat-tour): the chat
        // tour's zero-friend path. Without the argument behaviour is unchanged.
        if ProcessInfo.processInfo.arguments.contains("UI-TESTING-NO-FRIENDS") { return ([], [:]) }
        // UI-TESTING-THREAD-BADGE (test-only, task 20261208-chat-thread-badge-spacing).
        if Self.isUITestingThreadBadge { return Self.threadBadgeContacts(userId: userId) }
        let group = FSGroup(id: "group-abc", title: "Wednesday Night Study",
                           users: [userId, "friend-001", "friend-002"],
                           creatorId: userId)
        return (Self.mockContacts, ["group-abc": group])
    }

    func fetchFriendMessages(userId: String, friendId: String) async throws -> [FSMessage] {
        Self.mockMessages
    }

    func fetchGroupMessages(userId: String, groupId: String) async throws -> [FSMessage] {
        // UI-TESTING-LONG-GROUP (test-only, task 20261208-chat-thread-badge-spacing).
        Self.isUITestingLongGroup ? Self.longGroupMessages : Self.mockMessages
    }

    func requestAttachmentUploadURL(userId: String, attachmentKind: String, contentType: String, sizeBytes: Int?) async throws -> FSUploadURLInfo {
        FSUploadURLInfo(url: "https://mock-bucket.s3.amazonaws.com", fields: [:], object_key: "attachments/\(userId)/mock", expires_in: 300)
    }

    func uploadAttachment(fileData: Data, contentType: String, uploadInfo: FSUploadURLInfo) async throws {}

    func searchGifs(query: String) async throws -> [FSGifResult] {
        guard !query.isEmpty else { return [] }
        return [FSGifResult(id: "mock-gif-1", url: "https://example.com/mock.gif", preview_url: "https://example.com/mock-preview.gif", width: 220, height: 180)]
    }

    func browseGifs(pageToken: String?) async throws -> (results: [FSGifResult], nextPageToken: String?, hasMore: Bool) {
        let page = Int(pageToken ?? "0") ?? 0
        let result = FSGifResult(id: "mock-browse-gif-\(page)", url: "https://example.com/mock.gif", preview_url: "https://example.com/mock-preview.gif", width: 220, height: 180)
        let hasMore = page < 1
        return ([result], hasMore ? String(page + 1) : nil, hasMore)
    }

    func requestProfilePhotoUploadURL(userId: String, contentType: String, sizeBytes: Int?) async throws -> FSUploadURLInfo {
        FSUploadURLInfo(url: "https://mock-bucket.s3.amazonaws.com", fields: [:], object_key: "profile-photos/\(userId)/mock", expires_in: 300)
    }

    func confirmProfilePhoto(userId: String, objectKey: String) async throws -> String? {
        "https://example.com/mock-profile-photo.jpg"
    }

    func removeProfilePhoto(userId: String) async throws {}

    // Friends
    // UI-TESTING-BADGES (additive test-only launch argument, task
    // 20261016-ipad-parity-and-persistent-badges): serves 3 pending friend
    // requests and 2 pending join requests for the mock group so the Account /
    // Chat badges can be screenshotted on the iPad rail and header with no
    // network. Without the argument the pre-existing behaviour is unchanged
    // (no friend requests; the join summary throws -> badges preserve state).
    private static var isUITestingBadges: Bool {
        ProcessInfo.processInfo.arguments.contains("UI-TESTING-BADGES")
    }
    func fetchFriendRequests(userId: String) async throws -> [(id: String, username: String, profile_photo_url: String?)] {
        guard Self.isUITestingBadges else { return [] }
        return [("mock-requester-1", "ruth", nil), ("mock-requester-2", "caleb", nil), ("mock-requester-3", "naomi", nil)]
    }
    func fetchPendingJoinSummary(userId: String) async throws -> [FSJoinRequestSummaryRow] {
        guard Self.isUITestingBadges else { throw FSJoinRequestsError.failed("Join requests aren't available right now.") }
        return [FSJoinRequestSummaryRow(groupId: "group-abc", pendingCount: 2, newestRequestAt: "2026-10-16T22:41:07.123456Z")]
    }
    func sendFriendRequest(userId: String, username: String) async throws {}
    func acceptFriendRequest(userId: String, username: String) async throws {}
    func removeFriend(userId: String, friendId: String) async throws {}
    func fetchFriendActivity(userId: String) async throws -> FSFriendActivityFeed { Self.mockFriendActivity }
    // Task 20260906-friend-nudges: no live rate limit/backend to model here,
    // so the mock always reports success -- previews/UI tests that need the
    // other outcomes construct their own DataServiceProtocol stub instead of
    // extending this shared one (matches how other write methods above stay
    // no-ops rather than growing failure-injection knobs).
    func sendNudge(userId: String, friendId: String) async -> NudgeResult { .sent }

    // Reports / Blocks (Guideline 1.2)
    func reportUser(reportedUserId: String, reason: String, detail: String) async throws {}
    func blockUser(userId: String, blockedId: String) async throws {}
    func unblockUser(userId: String, blockedId: String) async throws {}
    func fetchBlockedUsers(userId: String) async throws -> [FSBlockedUser] { [] }

    // Groups
    func createGroup(userId: String, groupId: String, title: String, users: [String]) async throws {}
    func updateGroup(userId: String, groupId: String, title: String, users: [String]) async throws {}
    func leaveGroup(userId: String, groupId: String) async throws {}
    func deleteGroup(userId: String, groupId: String) async throws {}

    // Sessions
    func fetchSessionsForContact(contactId: String) async throws -> [FSSession] { [Self.mockSession] }

    func createSession(userId: String, devotion: FSSession, contactId: String) async throws -> String {
        UUID().uuidString
    }

    func updateSession(userId: String, sessionId: String, devotion: FSSession) async throws {}
    func deleteSession(userId: String, sessionId: String, devotion: FSSession) async throws {}
    func joinSession(userId: String, sessionId: String) async throws {}
    func leaveSession(userId: String, sessionId: String) async throws {}

    // Notifications
    func registerDeviceToken(userId: String, token: String) async throws {}
    func registerVoipDeviceToken(userId: String, token: String) async throws {}

    func joinCall(userId: String, sessionId: String) async throws -> ChimeJoinResponse {
        throw AppError.networkError("Calls are not available in preview mode.")
    }

    func ringMembers(userId: String, sessionId: String, targetIds: [String]) async throws -> [String: RingResult] {
        Dictionary(uniqueKeysWithValues: targetIds.map { ($0, RingResult(sent: true, reason: nil)) })
    }

    // UI-TESTING-THREADS (additive test-only launch argument, task
    // 20261008-group-row-thread-dropdown): turns the `threads` capability on
    // and serves stub thread titles so the Groups list's expandable thread
    // dropdown can be driven in the simulator with no network. Without the
    // argument the pre-existing behaviour (capabilities/threads throw ->
    // fail closed) is unchanged.
    private static var isUITestingThreads: Bool {
        ProcessInfo.processInfo.arguments.contains("UI-TESTING-THREADS")
    }
    // UI-TESTING-REACTIONS (additive test-only launch argument, task
    // 20261022-reactions-live): turns the message_reactions capability on and
    // answers add/remove from memory with the server's {emoji,count,viewer_reacted}
    // shape, so a simulator UI test can prove a tapped reaction chip renders
    // immediately. Without the argument capabilities/reactions behave as before.
    private static var isUITestingReactions: Bool {
        ProcessInfo.processInfo.arguments.contains("UI-TESTING-REACTIONS")
    }
    func addMessageReaction(userId: String, messageId: String, emoji: String) async throws -> ReactionSummary {
        guard Self.isUITestingReactions else { throw FSReactionError.failed("Reactions aren't available right now.") }
        return ReactionSummary(emoji: emoji, count: 1, viewerReacted: true)
    }
    func removeMessageReaction(userId: String, messageId: String, emoji: String) async throws -> ReactionSummary {
        guard Self.isUITestingReactions else { throw FSReactionError.failed("Reactions aren't available right now.") }
        return ReactionSummary(emoji: emoji, count: 0, viewerReacted: false)
    }
    func fetchCapabilities() async throws -> FSCapabilities {
        if Self.isUITestingHighlights { return Self.fellowshipCapabilities }
        if Self.isUITestingAskAi {
            return FSCapabilities(features: ["ask_ai_default_agent": true, "agent_chats": true], exploreLink: nil, termsCurrent: true)
        }
        if Self.isUITestingPaging {
            return FSCapabilities(features: ["chat_pagination_dm": true], exploreLink: nil, termsCurrent: true)
        }
        if Self.isUITestingReactions {
            return FSCapabilities(features: ["message_reactions": true], exploreLink: nil, termsCurrent: true,
                                  reactionEmoji: FSReactionEmoji(quick: ["👍", "❤️", "🙏"], more: []))
        }
        guard Self.isUITestingThreads else { throw AppError.networkError("Capabilities unavailable.") }
        return FSCapabilities(features: ["threads": true], exploreLink: nil, termsCurrent: true)
    }
    func fetchThreads(userId: String, groupId: String, limit: Int, cursorTimestamp: String?, cursorId: String?) async throws -> FSThreadsPage {
        guard Self.isUITestingThreads else { throw FSThreadsError.failed("Couldn't load threads.") }
        let titles = ["Romans 8 discussion", "Prayer requests for this week", "Questions about tomorrow's session"]
        var rows = titles.enumerated().map { FSThreadSummary(id: "thread-stub-\($0.offset)", title: $0.element, createdBy: Self.mockUser.username) }
        // UI-TESTING-THREAD-BADGE (test-only, task 20261208-chat-thread-badge-spacing).
        if Self.isUITestingThreadBadge { rows = Self.threadBadgeRows(groupId: groupId, rows: rows) }
        return FSThreadsPage(threads: rows, hasMore: false, cursorTimestamp: nil, cursorId: nil)
    }

    // Subscriptions
    //
    // UI-TESTING-SUBSCRIBED (additive test-only launch argument, task:
    // 20260814-subscription-benefits-detail): lets AccountUITests drive the
    // active-subscriber branch of subscriptionSection (activePlanRow +
    // benefitsDisclosure) end-to-end. Gated behind its own separate launch
    // argument (checked only here, in addition to the existing "UI-TESTING"
    // argument FellowScriptApp already reads to select MockDataService) so
    // every other UI/unit test — including this file's own no-active-plan
    // default — keeps getting the pre-existing `nil` behavior unless a test
    // opts in explicitly.
    private static var isUITestingSubscribed: Bool {
        ProcessInfo.processInfo.arguments.contains("UI-TESTING-SUBSCRIBED")
    }
    static let mockActiveSubscription = FSSubscription(
        id: "sub-mock-001", user_id: mockUser.user_id, plan_type: "group",
        status: "active", price_cents: 1215, max_members: 3
    )
    // Mirrors the real backend's usage_summary() shape exactly (api/backend/
    // subscription/limits.py:105-116): even for a subscribed user, `limit`
    // stays populated with the FREE_LIMITS reference number (not zeroed out)
    // alongside `unlimited: true` — that's what lets benefitRow's "Free
    // plan: N" captions read as an intentional comparison ("here's what
    // you'd be capped at without this plan"), not a stale/blank value.
    static let mockActiveUsage = FSUsage(
        subscribed: true, plan_type: "group", window_days: 7,
        resources: [
            "notes":        FSUsageResource(unlimited: true, used: 0, limit: 5, remaining: nil),
            "agent_events": FSUsageResource(unlimited: true, used: 0, limit: 0,  remaining: nil),
        ]
    )
    // UI-TESTING-NOTE-CHARS (test-only, task 20261207-note-editor-header-overlap):
    // a free-plan usage carrying the per-note `note_chars` limit, so the note
    // editor renders its character counter row exactly as production does.
    // Opt-in only; every other test keeps the pre-existing nil.
    private static var isUITestingNoteChars: Bool {
        ProcessInfo.processInfo.arguments.contains("UI-TESTING-NOTE-CHARS")
    }
    static let mockFreeUsageWithNoteChars = FSUsage(
        subscribed: false, plan_type: "free", window_days: 7,
        resources: [:], note_chars: FSNoteChars(unlimited: false, limit: 30_000)
    )
    func fetchUsage(userId: String) async throws -> FSUsage? {
        if Self.isUITestingSubscribed { return Self.mockActiveUsage }
        return Self.isUITestingNoteChars ? Self.mockFreeUsageWithNoteChars : nil
    }
    func fetchUserSubscription(userId: String) async throws -> FSSubscription? {
        Self.isUITestingSubscribed ? Self.mockActiveSubscription : nil
    }
    func startSubscription(userId: String, memberCount: Int, billing: FSBillingInfo?) async throws -> String { UUID().uuidString }
    func updateSubscriptionSeats(subscriptionId: String, memberCount: Int) async throws {}
    func cancelSubscription(subscriptionId: String) async throws {}
    func fetchSubMembers(subscriptionId: String) async throws -> [FSSubMember] { [] }
    func removeSubMember(subscriptionId: String, userId: String) async throws {}
    func fetchSubRequests(subscriptionId: String) async throws -> [FSSubMember] { [] }
    func fetchMySubRequests(userId: String) async throws -> [FSSubRequest] { [] }
    func requestJoinSubscription(subscriptionId: String, fromUserId: String) async throws {}
    func acceptSubRequest(subscriptionId: String, fromUserId: String) async throws {}
    func declineSubRequest(subscriptionId: String, fromUserId: String) async throws {}
    func syncAppleSubscription(userId: String, jws: String) async throws -> FSSubscription? { nil }
}

// ── AppError ──────────────────────────────────────────────────────────────────
enum AppError: LocalizedError {
    case authFailed(String)
    case networkError(String)
    case limitReached(resource: String, used: Int, limit: Int)
    case notFound
    // Task 20260906-friend-nudges: a distinguishable case for a 429 from
    // POST /friends/{userId}/{friendId}/nudge (or any future rate-limited
    // write), so callers that need to show a specific "already nudged
    // recently"-style state don't have to sniff .networkError's message
    // string to tell a rate limit apart from any other rejection.
    case rateLimited(String)
    // Not really an error — signIn() throws this to signal the login should
    // pause for an emailed 2FA code instead of completing. AuthView catches
    // this case specifically and navigates to the verify screen.
    case mfaRequired(userId: String)

    var errorDescription: String? {
        switch self {
        case .authFailed(let m):   return m
        case .networkError(let m): return m
        case .mfaRequired:         return "Two-factor authentication code required."
        case .limitReached(let resource, let used, let limit):
            // Per-note length cap (not a weekly count): the draft stays in the
            // editor, nothing is truncated. The upgrade line is appended by the
            // editor only for free users; paid users are already on the top plan.
            if resource == "note_chars" {
                let over = used - limit
                let overPart = over > 0 ? " (\(NoteLength.format(over)) over)" : ""
                return "This note is too long to save: the limit is \(NoteLength.format(limit)) characters\(overPart). "
                     + "Shorten it and try again. Your text is kept."
            }
            if resource == "agent_events" {
                // User-facing term is "scheduled devotions"; the wire name
                // "agent_events" is a public identifier and stays as-is.
                if limit == 0 {
                    return "Scheduled devotions are for subscribers. "
                         + "Upgrade to a Group plan for as many as you like, such as one for morning and one for bedtime."
                }
                return "Your free plan includes \(limit) scheduled devotion\(limit == 1 ? "" : "s"). "
                     + "Upgrade to a Group plan for as many as you like, such as one for morning and one for bedtime."
            }
            let name: String
            switch resource {
            case "notes":        name = "notes"
            default:             name = resource
            }
            return "You've reached your free plan limit for \(name) (max \(limit)). "
                 + "Upgrade to a Group plan for unlimited access."
        case .notFound:            return "Resource not found."
        case .rateLimited(let m): return m
        }
    }
}
