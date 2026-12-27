// NetworkService+Contacts.swift — Contacts (friends+groups list with DM/group
// previews), Friends (requests/add/remove), Friend Activity, and Reports/
// Blocks (Guideline 1.2). Split out of NetworkService.swift (readability
// #H16, 20260904-frontend-arch-sweep) -- same type, same behavior, just this
// domain's own file. See NetworkService.swift's header comment for the full
// split rationale and the list of sibling domain files.

import Foundation

extension NetworkService {

    // ── Contacts ──────────────────────────────────────────────────────────────
    // GET /user/{userId}           → friends[], groups[]
    // GET /user/{friendId}         → resolve username per friend
    // GET /message/messages/{userId}/?guest_user={friendId}   → DM preview
    // GET /groups/{userId}/{groupId}                           → group info + messages

    func fetchContacts(userId: String) async throws -> ([FSContact], [String: FSGroup]) {
        try await fetchContacts(userId: userId, capabilities: .allOff)
    }

    // Task 20261001-chat-pagination: with chat_pagination (groups) /
    // chat_pagination_dm (DMs) on, each row's last-message preview asks for
    // limit=1 instead of downloading the full history; a response without a
    // `page` block falls back to the legacy decode of the same body. Preview
    // semantics are unchanged: lastMessageSenderId is the current user's id for
    // an own message (paged rows say `mine`, and carry a username, not an id),
    // so AppState.hasUnread's self-sent suppression, lastMessageAt and the
    // contact sort keep working.
    func fetchContacts(userId: String, capabilities: FSCapabilities) async throws -> ([FSContact], [String: FSGroup]) {
        let pageDMs    = capabilities.isEnabled("chat_pagination_dm")
        let pageGroups = capabilities.isEnabled("chat_pagination")
        let userData = try await get("/user/\(userId)")
        guard let profile = decode(FSUser.self, from: userData) else { return ([], [:]) }

        let friends: [FSContact] = await withTaskGroup(of: FSContact?.self) { group in
            for fid in profile.friends {
                group.addTask { [self] in
                    guard let d = try? await self.get("/user/\(fid)"),
                          let u = self.decode(FSUser.self, from: d) else {
                        return FSContact(id: fid, name: String(fid.prefix(8)), type: .friend)
                    }
                    // Fetch last DM for preview + timestamp
                    var preview  = ""
                    var lastAt   = ""
                    // Task 20260920-chat-self-sent-unread-badge: nil unless a
                    // last message actually decoded -- see FSContact.
                    // lastMessageSenderId's doc comment for why this stays
                    // nil rather than guessing on a missing/failed fetch.
                    var lastFrom: String? = nil
                    let previewPath = "/message/messages/\(userId)/?guest_user=\(fid)" + (pageDMs ? "&limit=1" : "")
                    if let md = try? await self.get(previewPath) {
                        if pageDMs, let paged = self.decode(RawPagedPayload.self, from: md)?.payload,
                           paged.page != nil, let rows = paged.messages {
                            // Server order, newest page last: no string re-sort.
                            if let last = rows.last {
                                preview  = FSVoice.contactPreview(text: last.text, attachmentKind: last.attachment_kind)
                                lastAt   = last.timestamp
                                lastFrom = (last.mine ?? false) ? userId : last.from_user
                            }
                        } else if let resp = self.decode(RawMsgPayload.self, from: md) {
                            let all  = resp.payload?.allMsgs ?? []
                            let last = all.sorted { $0.timestamp < $1.timestamp }.last
                            preview  = FSVoice.contactPreview(text: last?.text, attachmentKind: last?.attachment_kind)
                            lastAt   = last?.timestamp ?? ""
                            lastFrom = last?.from_user
                        }
                    }
                    // Task 20260905-profile-photo: `u` is the friend's own
                    // full profile (already fetched above for `username`),
                    // which now carries a freshly-issued `profile_photo_url`
                    // -- no extra round-trip needed to thread it onto the
                    // contact for ChatRootView's contact rows / ChatThreadView's
                    // DM header+avatar.
                    return FSContact(id: fid, name: u.username, type: .friend,
                                     preview: preview, toUsers: [fid], lastMessageAt: lastAt,
                                     photoUrl: u.profile_photo_url, lastMessageSenderId: lastFrom)
                }
            }
            var result: [FSContact] = []
            for await c in group { if let c { result.append(c) } }
            return result
        }

        var groupMap: [String: FSGroup] = [:]
        var groupContacts: [FSContact]  = []
        for gid in profile.groups {
            guard let gd = try? await get(pageGroups ? "/groups/\(userId)/\(gid)?limit=1" : "/groups/\(userId)/\(gid)"),
                  let resp = decode(RawGroupResponse.self, from: gd) else {
                groupContacts.append(FSContact(id: gid, name: String(gid.prefix(8)), type: .group))
                continue
            }
            let g = resp.group ?? RawGroup()
            let title = g.title ?? gid
            let users = g.users ?? []
            groupMap[gid] = FSGroup(id: gid, title: title, users: users, creatorId: g.creator_id)
            var lastMsg: RawMsg?
            var lastFromId: String?
            if pageGroups, let paged = decode(RawPagedResponse.self, from: gd), paged.page != nil, let rows = paged.messages {
                lastMsg    = rows.last
                lastFromId = (rows.last?.mine ?? false) ? userId : rows.last?.from_user
            } else {
                let allMsgs = (resp.host_msgs ?? []) + (resp.other_msgs ?? [])
                lastMsg    = allMsgs.sorted { $0.timestamp < $1.timestamp }.last
                lastFromId = lastMsg?.from_user
            }
            let preview  = FSVoice.contactPreview(text: lastMsg?.text, attachmentKind: lastMsg?.attachment_kind)
            // Backend `members` is the list of member usernames (excluding self).
            let memberNames = resp.members ?? []
            // Task 20261208-chat-thread-badge-spacing: present only while the
            // threads flag is on; missing, malformed or negative stays nil.
            let threadUnread = (decode(RawGroupThreadUnread.self, from: gd)?.thread_unread_count).flatMap { $0 >= 0 ? $0 : nil }
            groupContacts.append(FSContact(id: gid, name: title, type: .group,
                                           preview: preview, toUsers: users,
                                           memberNames: memberNames,
                                           lastMessageAt: lastMsg?.timestamp ?? "",
                                           photoUrl: g.photo_url,
                                           creatorId: g.creator_id,
                                           // Task 20260920-chat-self-sent-unread-badge:
                                           // see FSContact.lastMessageSenderId's doc
                                           // comment -- nil when there's no last
                                           // message at all, never guessed.
                                           lastMessageSenderId: lastFromId,
                                           threadUnreadCount: threadUnread))
        }

        return (friends + groupContacts, groupMap)
    }

    // ── Friends ───────────────────────────────────────────────────────────────
    // POST /friends/{userId}/request?friend_username={username}
    // POST /friends/{userId}/add?friend_username={username}
    // DELETE /friends/{userId}/{friendId}

    // GET /friends/{userId}/requests → [{user_id, username, profile_photo_url}]
    // Task 20260905-profile-photo-avatar-gaps: friends.py's get_requests()
    // already resolves profile_photo_url per pending request (same
    // generate_download_url precedent as get_friends()) -- this client-side
    // tuple simply discarded it before this fix.
    func fetchFriendRequests(userId: String) async throws -> [(id: String, username: String, profile_photo_url: String?)] {
        let data = try await get("/friends/\(userId)/requests")
        let raw = decode([RawFriendRequest].self, from: data) ?? []
        return raw.map { (id: $0.user_id, username: $0.username, profile_photo_url: $0.profile_photo_url) }
    }

    func sendFriendRequest(userId: String, username: String) async throws {
        _ = try await request("/friends/\(userId)/request?friend_username=\(encodeURIComponent(username))",
                              method: "POST")
    }

    func acceptFriendRequest(userId: String, username: String) async throws {
        _ = try await request("/friends/\(userId)/add?friend_username=\(encodeURIComponent(username))",
                              method: "POST")
    }

    func removeFriend(userId: String, friendId: String) async throws {
        _ = try await request("/friends/\(userId)/\(encodeURIComponent(friendId))", method: "DELETE")
    }

    // GET /friends/{userId}/activity → {friends_active: [...], check_in_candidates: [...]}
    // (check_in_candidates: task 20260902-dashboard-friend-randomization —
    // a bounded top-N "longest since contact" pool, was a single check_in
    // winner object|null.)
    // Dashboard's Friend Activity hero card. Declared server-side ahead of
    // /friends/{userId}/{friendId} so the literal "activity" path segment
    // matches first.
    //
    // Wrapped in reportFetchFailure so a thrown fetch-level error (any
    // 4xx/5xx from throwIfError(), e.g. the 404 a stale-deploy build
    // returned in 20260827-checkin-row-investigation) is logged + beaconed
    // before it reaches DashboardViewModel.load()'s `try? ... ?? .empty` —
    // that swallow still degrades to cache/.empty exactly as before, but the
    // failure is no longer invisible. decode(endpoint:) below already covers
    // the "200 but can't parse" half of this same silent-failure class.
    func fetchFriendActivity(userId: String) async throws -> FSFriendActivityFeed {
        let endpoint = "/friends/{userId}/activity"
        let data = try await reportFetchFailure(endpoint: endpoint) {
            try await self.get("/friends/\(userId)/activity")
        }
        return decode(FSFriendActivityFeed.self, from: data, endpoint: endpoint) ?? .empty
    }

    // ── Reports / Blocks (Guideline 1.2) ────────────────────────────────────────
    // POST   /reports/                     body: {content_type, content_id?, reported_user_id?, reason, detail}
    // GET    /blocks/{userId}               → [{user_id, username}]
    // POST   /blocks/{userId}/{blockedId}
    // DELETE /blocks/{userId}/{blockedId}

    func reportUser(reportedUserId: String, reason: String, detail: String) async throws {
        _ = try await checkedRequestRaw("/reports/", method: "POST", jsonObject: [
            "content_type": "user",
            "reported_user_id": reportedUserId,
            "reason": reason,
            "detail": detail,
        ])
    }

    func blockUser(userId: String, blockedId: String) async throws {
        _ = try await request("/blocks/\(userId)/\(encodeURIComponent(blockedId))", method: "POST")
        NotificationCenter.default.post(name: .fsUserBlocked, object: blockedId)
    }

    func unblockUser(userId: String, blockedId: String) async throws {
        _ = try await request("/blocks/\(userId)/\(encodeURIComponent(blockedId))", method: "DELETE")
    }

    func fetchBlockedUsers(userId: String) async throws -> [FSBlockedUser] {
        let data = try await get("/blocks/\(userId)")
        return decode([FSBlockedUser].self, from: data) ?? []
    }

    // ── Nudge (task 20260906-friend-nudges) ─────────────────────────────────────
    // POST /friends/{userId}/{friendId}/nudge -> 204 on success.
    //
    // Shared by every nudge-trigger surface (CheckInRow's send action today;
    // the avatar-tile nudge control from the sibling /design task
    // 20260906-friend-activity-avatar-row once its tile restyle lands) --
    // see NudgeResult's doc comment for why this is non-throwing. The
    // backend's rejection reasons collapse as follows:
    //   204                          -> .sent
    //   429 (per-pair rate limit,
    //        or the per-IP backstop) -> .rateLimited
    //   403 (not friend/blocked),
    //   404 (feature disabled, or
    //        recipient unreachable),
    //   502 (APNs delivery failure),
    //   or any other thrown error    -> .failed
    // A misconfigured-APNs 500 also lands in .failed here -- server-side it's
    // deliberately left uncaught/loud (see community.py's nudge_friend
    // docstring) so it still shows up in crash/error reporting, but the
    // *user* only ever needs "that didn't work, try again," same as any
    // other delivery failure.
    func sendNudge(userId: String, friendId: String) async -> NudgeResult {
        do {
            _ = try await request("/friends/\(userId)/\(encodeURIComponent(friendId))/nudge", method: "POST")
            return .sent
        } catch AppError.rateLimited {
            return .rateLimited
        } catch {
            return .failed
        }
    }
}
