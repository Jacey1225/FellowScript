// NetworkService+Agents.swift — AI agent read (list, messages, heartbeats)
// and write (create/update/rename/delete, heartbeat CRUD, commit/summarize).
// Split out of NetworkService.swift (readability #H16, 20260904-frontend-
// arch-sweep) -- same type, same behavior, just this domain's own file. See
// NetworkService.swift's header comment for the full split rationale and
// the list of sibling domain files.

import Foundation

extension NetworkService {

    /// Task 20261106-remove-agents-ask-ai: path prefix for one agent's routes.
    /// The local Ask AI handle (FSAgent.askAiId) maps to the agent-id-free
    /// `/ask-ai/{user}` surface; any other id keeps the legacy `/agent/...` path
    /// (flag off = unchanged behavior).
    static func agentBase(userId: String, agentId: String) -> String {
        agentId == FSAgent.askAiId ? "/ask-ai/\(userId)" : "/agent/\(userId)/\(agentId)"
    }

    // ── Agents (read) ─────────────────────────────────────────────────────────
    // GET /agent/{userId}
    // GET /agent/{userId}/{agentId}/messages
    // GET /agent/{userId}/{agentId}/heartbeats

    func fetchAgents(userId: String) async throws -> [FSAgent] {
        let endpoint = "GET /agent/{user_id}"
        let data = try await get("/agent/\(userId)")
        // task 20260903-account-stats-not-loading: tagged like the two above.
        // FSAgent's own Decodable init is lenient per-field (see Models.swift),
        // so a failure here can only come from the top-level payload not being
        // a `{uuid: {...}}` object at all -- rare, but still possible (e.g. an
        // error body slipping past the HTTP-status check, or a truncated
        // response), and still worth a signal rather than silently reading as
        // "zero agents".
        //
        // Root-cause fix (task 20260910-account-events-refresh-regression):
        // this was the one sibling fetch in this file that still fabricated a
        // "successful" `[]` on a decode failure instead of throwing --
        // unlike fetchHeartbeats below, which task
        // 20260910-refresh-clobber-live-rootcause already hardened to throw
        // for exactly this reason. Traced through
        // AccountViewModel.load(): an empty-but-non-nil `agentsResult` makes
        // `eventsUsable` evaluate true even though nothing was actually
        // fetched, so `events` (and `agents`) get wiped in-memory AND that
        // wipe gets persisted to disk on the very next unconditional cache
        // write -- this is not a cancellation, so the "cancelled round
        // persists nothing" guard doesn't apply, and the whole-round
        // eventsUsable/cache-write logic in AccountViewModel.load() has no
        // other way to tell "genuinely zero agents" apart from "decode
        // failed" once this call itself already collapsed that distinction
        // into a bare `[]`. Now throws instead, exactly mirroring
        // fetchHeartbeats' own fix, so `AccountViewModel.load()`'s existing
        // generic per-fetch catch (`agentsResult = nil`, `statsFailed =
        // true`, `agents`/`events` left untouched rather than wiped) is what
        // actually runs on a decode failure here -- no changes needed there,
        // it already handles any thrown fetchAgents error the same way it
        // handles the other 6 concurrent fetches (Q26-27: propagate, never
        // silently substitute a default).
        guard let dict = decode([String: FSAgent].self, from: data, endpoint: endpoint) else {
            RefreshDiagnostics.fetchOutcome(endpoint: endpoint, outcome: "decode-failure-thrown")
            throw AppError.networkError("Could not read your agents.")
        }
        RefreshDiagnostics.fetchOutcome(endpoint: endpoint, outcome: "success", count: dict.count)
        return dict.map { key, val in
            FSAgent(id: key, user_id: val.user_id, name: val.name,
                    role: val.role, enabled: val.enabled, chats: val.chats)
        }
    }

    func fetchAgentMessages(userId: String, agentId: String) async throws -> [FSAgentMessage] {
        let data = try await get("\(Self.agentBase(userId: userId, agentId: agentId))/messages")
        // Backend returns dict keyed by message id: {msgId: {content, title, timestamp}}
        guard let dict = decode([String: RawAgentMsg].self, from: data) else { return [] }
        return dict.map { key, m in
            FSAgentMessage(id: key, text: m.content, mine: m.title == "user",
                           timestamp: m.timestamp ?? "", sources: FSAgentSource.clean(m.sources))
        }.sorted { $0.timestamp < $1.timestamp }
    }

    // ── Agent multi-chat (flag `agent_chats`) ─────────────────────────────────
    // GET  /agent/{userId}/{agentId}/chats           -> {"chats": [{id,title,created_at,last_message_at}]}
    // POST /agent/{userId}/{agentId}/chats           -> the new chat (409 chat_limit at the cap)
    // GET  /agent/{userId}/{agentId}/messages?chat_id=
    // All three throw on failure (404 unknown/unowned chat included): never
    // fabricate an empty list or a client-side chat.

    private struct AgentChatsResponse: Decodable { let chats: [FSAgentChat] }

    func fetchAgentChats(userId: String, agentId: String) async throws -> [FSAgentChat] {
        let endpoint = "GET /agent/{user_id}/{agent_id}/chats"
        let data = try await get("\(Self.agentBase(userId: userId, agentId: agentId))/chats")
        guard let resp = decode(AgentChatsResponse.self, from: data, endpoint: endpoint) else {
            RefreshDiagnostics.fetchOutcome(endpoint: endpoint, outcome: "decode-failure-thrown")
            throw AppError.networkError("Could not read this agent's chats.")
        }
        RefreshDiagnostics.fetchOutcome(endpoint: endpoint, outcome: "success", count: resp.chats.count)
        return resp.chats
    }

    func createAgentChat(userId: String, agentId: String) async throws -> FSAgentChat {
        let data: Data
        do {
            data = try await checkedRequestRaw("\(Self.agentBase(userId: userId, agentId: agentId))/chats", method: "POST", jsonObject: [String: Any]())
        } catch AppError.networkError(let message) where agentId == FSAgent.askAiId && message == "Server error 409" {
            // 409 chat_limit (its detail is an object, so no server message).
            throw AppError.networkError(AskAiChatCopy.chatLimit)
        }
        guard let chat = decode(FSAgentChat.self, from: data, endpoint: "POST /agent/{user_id}/{agent_id}/chats") else {
            throw AppError.networkError(extractErrorDetail(from: data) ?? "Could not start a new chat.")
        }
        return chat
    }

    func fetchAgentMessages(userId: String, agentId: String, chatId: String) async throws -> [FSAgentMessage] {
        let endpoint = "GET /agent/{user_id}/{agent_id}/messages?chat_id"
        let q = chatId.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? chatId
        let data = try await get("\(Self.agentBase(userId: userId, agentId: agentId))/messages?chat_id=\(q)")
        guard let dict = decode([String: RawAgentMsg].self, from: data, endpoint: endpoint) else {
            throw AppError.networkError("Could not read this chat.")
        }
        return dict.map { key, m in
            FSAgentMessage(id: key, text: m.content, mine: m.title == "user", timestamp: m.timestamp ?? "",
                           sources: FSAgentSource.clean(m.sources))
        }.sorted { $0.timestamp < $1.timestamp }
    }

    // PATCH  /ask-ai/{userId}/chats/{chatId}  {"title"} -> the chat
    // DELETE /ask-ai/{userId}/chats/{chatId}             -> 204

    func renameAgentChat(userId: String, chatId: String, title: String) async throws -> FSAgentChat {
        let data = try await askAiChatMutation(userId: userId, chatId: chatId, method: "PATCH", body: ["title": title])
        guard let chat = decode(FSAgentChat.self, from: data, endpoint: "PATCH /ask-ai/{user_id}/chats/{chat_id}") else {
            throw AppError.networkError("Could not rename this chat.")
        }
        return chat
    }

    func deleteAgentChat(userId: String, chatId: String) async throws {
        _ = try await askAiChatMutation(userId: userId, chatId: chatId, method: "DELETE", body: nil)
    }

    /// Never retried. 404 and 422 become typed errors; anything else that is
    /// not a success throws through the shared mapping (including the 401 path).
    private func askAiChatMutation(userId: String, chatId: String, method: String, body: [String: Any]?) async throws -> Data {
        let id = chatId.addingPercentEncoding(withAllowedCharacters: .alphanumerics.union(CharacterSet(charactersIn: "-_"))) ?? chatId
        var req = URLRequest(url: url("/ask-ai/\(userId)/chats/\(id)"))
        req.httpMethod = method
        req.timeoutInterval = Self.requestTimeout
        if let body {
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        let (data, response) = try await URLSession.shared.data(for: req)
        switch (response as? HTTPURLResponse)?.statusCode {
        case 404:
            throw AgentChatMutationError.notFound
        case 422:
            let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            let detail = json?["detail"] as? [String: Any]
            throw AgentChatMutationError.invalidTitle(
                code: detail?["code"] as? String ?? "invalid_title",
                maxLength: detail?["max_length"] as? Int ?? AskAiChatTitle.maxLength)
        default:
            try throwIfError(response, data)
            return data
        }
    }

    func fetchHeartbeats(userId: String, agentId: String) async throws -> [FSHeartbeat] {
        let endpoint = "GET /agent/{user_id}/{agent_id}/heartbeats"
        let data = try await get("\(Self.agentBase(userId: userId, agentId: agentId))/heartbeats")
        // task 20260903-account-events-not-loading: tagged like the sibling
        // fetches (fetchNotesCount/fetchHighlights/fetchAgents) fixed earlier
        // today -- this was the one fetch that fix missed. A decode failure
        // here (e.g. the missing-column production-migration gap that caused
        // this exact task) previously vanished indistinguishably from "this
        // agent really has zero events", with no reportDecodeFailure/CloudWatch
        // signal at all.
        //
        // Root-cause fix (task 20260910-refresh-clobber-live-rootcause, spec
        // scope item 3, Q27 "propagate upward, never silently substitute
        // defaults"): `?? []` here was the exact fabricate-success-on-
        // decode-failure anti-pattern the spec calls out -- "decode(...)
        // returned nil, `[]` is fabricated" was indistinguishable from
        // "decode(...) returned a genuinely empty array" both to this
        // function's caller and to whatever it persisted to disk. Now throws
        // instead, so AccountViewModel.load()'s existing per-agent
        // Result-capture/preserve-on-failure splice (already written for a
        // thrown per-agent failure) is what actually runs on a decode
        // failure, rather than this call silently reporting a clean empty
        // success.
        guard let decoded = decode([FSHeartbeat].self, from: data, endpoint: endpoint) else {
            RefreshDiagnostics.fetchOutcome(endpoint: endpoint, outcome: "decode-failure-thrown")
            throw AppError.networkError("Could not read this agent's scheduled devotions.")
        }
        RefreshDiagnostics.fetchOutcome(endpoint: endpoint, outcome: "success", count: decoded.count)
        return decoded
    }

    // ── Agents (write) ────────────────────────────────────────────────────────
    // POST   /agent/{userId}                    body: {user_id, chats, enabled, role?}
    // PUT    /agent/{userId}/{agentId}          body: {enabled} or other fields
    // DELETE /agent/{userId}/{agentId}
    // POST   /agent/{userId}/{agentId}/heartbeat      body: FSHeartbeat
    // POST   /agent/{userId}/{agentId}/{heartbeatId}/commit_heartbeat body: {prompt}
    // POST   /agent/{userId}/{agentId}/summarize      body: {session, group_id}

    func createAgent(userId: String, role: String) async throws -> FSAgent {
        // checkedRequestRaw (not requestRaw) so a rejected create throws instead
        // of falling through to the `return FSAgent(id: UUID()...)` fallback below,
        // which used to fabricate a plausible-looking agent with a client-generated
        // id on ANY failure (network error, 4xx/5xx, or a decode miss) — the worst
        // instance of this file's silent-failure pattern, since it invented a
        // success value rather than merely dropping one.
        var body: [String: Any] = ["user_id": userId, "chats": [], "enabled": true]
        if !role.isEmpty { body["role"] = role }
        let data = try await checkedRequestRaw("/agent/\(userId)", method: "POST", jsonObject: body)
        guard let resp = decode([String: String].self, from: data), let id = resp["id"] else {
            throw AppError.networkError(extractErrorDetail(from: data) ?? "Could not create agent.")
        }
        return FSAgent(id: id, user_id: userId, role: role, enabled: true, chats: [])
    }

    func updateAgent(userId: String, agentId: String, enabled: Bool) async throws {
        // checked so a backend rejection throws instead of leaving the caller's
        // optimistic local mutation (AccountView.toggleAgent) silently drifted
        // from server state.
        _ = try await checkedRequestRaw("/agent/\(userId)/\(agentId)", method: "PUT",
                                  jsonObject: ["enabled": enabled])
    }

    func renameAgent(userId: String, agentId: String, name: String) async throws {
        // checked — see updateAgent above.
        _ = try await checkedRequestRaw("/agent/\(userId)/\(agentId)", method: "PUT",
                                  jsonObject: ["name": name])
    }

    func deleteAgent(userId: String, agentId: String) async throws {
        _ = try await request("/agent/\(userId)/\(agentId)", method: "DELETE")
    }

    func addHeartbeat(userId: String, agentId: String, heartbeat: FSHeartbeat, idempotencyKey: String?) async throws {
        let tsArray = heartbeat.timestamps.map { $0 != nil ? $0! as Any : NSNull() as Any }
        // group_id: "" (rather than omitting the key) matches the server's
        // own `body.get("group_id") or None` falsy check in api/routes/agent.py.
        var body: [String: Any] = [
            "timestamps":   tsArray,
            "prompt":       heartbeat.prompt,
            "group_id":     heartbeat.group_id ?? "",
            "notes_public": heartbeat.notes_public,
        ]
        // idempotency_key (task 20260905-heartbeat-timezone-duplicate-bugs,
        // Bug 2): a per-save-attempt token, generated once when the user
        // taps Save (EventSetupSheet.swift) so a double-tap or retry that
        // dispatches two requests for the same attempt collides on the
        // server's UNIQUE (user_id, agent_id, idempotency_key) index and
        // yields exactly one persisted row instead of two. Omitted entirely
        // (not sent as null) when absent so the server's own
        // `body.get("idempotency_key")` fallback-generation path applies.
        if let idempotencyKey { body["idempotency_key"] = idempotencyKey }
        // checked so a free-tier 403 surfaces as AppError.limitReached
        _ = try await checkedRequestRaw("\(Self.agentBase(userId: userId, agentId: agentId))/heartbeat", method: "POST", jsonObject: body)
    }

    func deleteHeartbeat(userId: String, agentId: String, heartbeatId: String) async throws {
        _ = try await request("\(Self.agentBase(userId: userId, agentId: agentId))/heartbeat/\(heartbeatId)", method: "DELETE")
    }

    func updateHeartbeat(userId: String, heartbeatId: String, heartbeat: FSHeartbeat) async throws {
        // checked — see updateAgent above; AccountView.updateEvent applies its
        // local mutation unconditionally today, so a swallowed rejection here
        // would leave the UI showing an edit the server never saved.
        let tsArray = heartbeat.timestamps.map { $0 != nil ? $0! as Any : NSNull() as Any }
        let body: [String: Any] = [
            "agent_id":     heartbeat.agent_id,
            "timestamps":   tsArray,
            "prompt":       heartbeat.prompt,
            "group_id":     heartbeat.group_id ?? "",
            "notes_public": heartbeat.notes_public,
        ]
        _ = try await checkedRequestRaw("/agent/\(userId)/\(heartbeatId)/update_heartbeats", method: "PUT", jsonObject: body)
    }

    func commitHeartbeat(userId: String, agentId: String, heartbeatId: String, prompt: String) async throws -> [String: String] {
        // checked — the route gates this on the same free-tier "notes" cap as
        // addHeartbeat/createEvent, and a manual "execute now" trigger (task
        // 20260901-heartbeat-manual-trigger-button) must surface that 403 as
        // AppError.limitReached rather than silently decoding an empty/error
        // JSON body as if the fire succeeded (this previously used the
        // unchecked requestRaw, which never validated the HTTP status).
        //
        // "force": true — this method's one and only caller is
        // AccountViewModel.fireHeartbeatNow, the manual "execute now" trigger,
        // which per task 20260901-heartbeat-manual-force-fire must always
        // succeed regardless of whether this heartbeat already fired today
        // (by schedule or an earlier manual force-fire), without disturbing
        // the scheduler's own once-per-day claim (api/backend/interactions/
        // agent.py::commit_hb_response's forced branch never touches
        // last_fired). Since every call through this client method IS a
        // manual/forced fire, force is sent unconditionally here rather than
        // threading an unused parameter through the protocol for a case
        // (an unforced client-triggered fire) nothing in this app calls.
        let data = try await checkedRequestRaw(
            agentId == FSAgent.askAiId ? "/ask-ai/\(userId)/heartbeats/\(heartbeatId)/commit"
                                     : "/agent/\(userId)/\(agentId)/\(heartbeatId)/commit_heartbeat", method: "POST",
            jsonObject: ["prompt": prompt, "force": true]
        )
        return decode([String: String].self, from: data) ?? [:]
    }

    func summarizeSession(userId: String, agentId: String, session: FSSession, groupId: String) async throws {
        _ = try await summarizeSessionReportingDeferral(userId: userId, agentId: agentId, session: session, groupId: groupId)
    }

    func summarizeSessionReportingDeferral(userId: String, agentId: String, session: FSSession, groupId: String) async throws -> Bool {
        // checked — see updateAgent above.
        let data = try await checkedRequestRaw("\(Self.agentBase(userId: userId, agentId: agentId))/summarize", method: "POST",
                                  jsonObject: ["session": try jsonObject(session), "group_id": groupId])
        // Task 20261013-session-call-live-transcript-summary (bounce 2):
        // {"ok": true, "deferred": true} means "not generated yet".
        if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           obj["deferred"] as? Bool == true { return true }
        return false
    }
}

extension DataServiceProtocol {
    func summarizeSessionReportingDeferral(userId: String, agentId: String, session: FSSession, groupId: String) async throws -> Bool {
        try await summarizeSession(userId: userId, agentId: agentId, session: session, groupId: groupId)
        return false
    }
}
