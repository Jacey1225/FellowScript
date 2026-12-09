// AskAiAllowanceTests.swift — task 20261209-ask-ai-free-usage-limit (step 7).
//
// Client side of the Ask AI free allowance:
//   * AskAiAllowance: ask_ai_limit frame -> BlockedInfo, local reset copy (day /
//     month), limit copy never trips VerseAskCopy's too many|slow down|rate
//     replacement, the Account usage line and its hidden states
//   * FSUsage decodes with, without, and with a partial `ask_ai` key
//   * PlanBlock / UpgradePromptCenter: ask_ai title, CTA and body; others unchanged
//   * Verse ask: VerseAskFrame.parse -> .askAiLimit, VerseAskCopy uses the
//     allowance copy (not VerseAskCopy.limit), the view model opens the upgrade
//     prompt, hides Try again (blockedByAllowance) and keeps the draft
//   * AgentChatViewModel.handleSocketText: the three gate codes are never a
//     bubble, restore the draft, clear thinking; ask_ai_limit opens the upgrade
//     prompt; on the Ask AI socket and the legacy agent socket

import XCTest
@testable import FellowScript

private let LA = TimeZone(identifier: "America/Los_Angeles")!
private let enUS = Locale(identifier: "en_US")
/// iOS 17+ short times use a narrow no-break space before AM/PM.
private func norm(_ s: String?) -> String? {
    s?.replacingOccurrences(of: "\u{202F}", with: " ").replacingOccurrences(of: "\u{00A0}", with: " ")
}
private let banned = "too many|slow down|rate"
private func hasBanned(_ s: String) -> Bool {
    s.range(of: banned, options: [.regularExpression, .caseInsensitive]) != nil
}
/// Shape from api/backend/interactions/ask_ai_usage.limit_frame. 08:00Z = LA midnight.
private func limitFrameJSON(chatId: String = "", period: String = "day",
                            resetsAt: String = "2026-12-10T08:00:00+00:00") -> String {
    """
    {"role":"error","code":"ask_ai_limit","agent_id":"ask-ai","chat_id":"\(chatId)",\
    "content":"You've used today's free Ask AI allowance. It resets at 12:00 AM UTC. Subscribe for unlimited Ask AI.",\
    "resource":"ask_ai","allowed":false,"unlimited":false,"used":75000,"limit":75000,"remaining":0,\
    "resets_at":"\(resetsAt)","period":"\(period)"}
    """
}
private func jsonObject(_ s: String) -> [String: Any] {
    (try? JSONSerialization.jsonObject(with: Data(s.utf8)) as? [String: Any]) ?? [:]
}

// MARK: - Pure logic

@MainActor
final class AskAiAllowanceLogicTests: XCTestCase {

    override func setUp() async throws { UpgradePromptCenter.shared.dismiss() }
    override func tearDown() async throws { UpgradePromptCenter.shared.dismiss() }

    func test_blockedInfo_fromLimitFrame() throws {
        let info = try XCTUnwrap(AskAiAllowance.blockedInfo(fromFrame: jsonObject(limitFrameJSON())))
        XCTAssertEqual(info.resource, "ask_ai")
        XCTAssertEqual(info.used, 75000)
        XCTAssertEqual(info.limit, 75000)
        XCTAssertEqual(info.period, "day")
        XCTAssertEqual(info.resetsAt, Date(timeIntervalSince1970: 1_796_889_600)) // 2026-12-10T08:00:00Z
        XCTAssertFalse(info.paidOnly)
        XCTAssertEqual(AskAiAllowance.blockedInfo(fromFrame: jsonObject(limitFrameJSON(period: "month")))?.period, "month")
    }

    func test_blockedInfo_nilForOtherFrames() {
        XCTAssertNil(AskAiAllowance.blockedInfo(fromFrame: ["role": "assistant", "content": "hi"]))
        XCTAssertNil(AskAiAllowance.blockedInfo(fromFrame: ["role": "error", "code": "chat_limit"]))
        XCTAssertNil(AskAiAllowance.blockedInfo(fromFrame: ["role": "error", "code": "ask_ai_input_too_long"]))
        XCTAssertNil(AskAiAllowance.blockedInfo(fromFrame: ["role": "error", "code": "ask_ai_usage_unavailable"]))
        XCTAssertEqual(AskAiAllowance.gateCodes, ["ask_ai_limit", "ask_ai_input_too_long", "ask_ai_usage_unavailable"])
    }

    func test_blockedInfo_toleratesMissingFields_noFabricatedDate() throws {
        let info = try XCTUnwrap(AskAiAllowance.blockedInfo(fromFrame: ["role": "error", "code": "ask_ai_limit"]))
        XCTAssertNil(info.resetsAt)
        XCTAssertEqual(info.period, "day")
        XCTAssertEqual(AskAiAllowance.limitMessage(info), "You've used today's free Ask AI allowance.")
    }

    func test_resetPhrase_localTime_dayAndMonth() {
        let laMidnight = parseFlexibleISO8601("2026-12-10T08:00:00+00:00")
        XCTAssertEqual(norm(AskAiAllowance.resetPhrase(laMidnight, period: "day", timeZone: LA, locale: enUS)), "12:00 AM")
        // Same instant shown in UTC on a device in UTC.
        XCTAssertEqual(norm(AskAiAllowance.resetPhrase(laMidnight, period: "day",
                                                       timeZone: TimeZone(identifier: "UTC")!, locale: enUS)), "8:00 AM")
        let jan1LA = parseFlexibleISO8601("2027-01-01T08:00:00+00:00")
        XCTAssertEqual(AskAiAllowance.resetPhrase(jan1LA, period: "month", timeZone: LA, locale: enUS), "January 1")
        // Account zone differs from the device: date plus time so it isn't misleading.
        let jan1UTC = parseFlexibleISO8601("2027-01-01T00:00:00Z")
        XCTAssertEqual(norm(AskAiAllowance.resetPhrase(jan1UTC, period: "month", timeZone: LA, locale: enUS)),
                       "December 31 at 4:00 PM")
        XCTAssertNil(AskAiAllowance.resetPhrase(nil, period: "day"))
    }

    func test_limitMessage_localTime_andNeverRateLimitWords() {
        let day = AskAiAllowance.blockedInfo(used: 75000, limit: 75000, resetsAt: "2026-12-10T08:00:00+00:00", period: "day")
        let month = AskAiAllowance.blockedInfo(used: 600000, limit: 600000, resetsAt: "2027-01-01T08:00:00+00:00", period: "month")
        let none = AskAiAllowance.blockedInfo(used: 1, limit: 1, resetsAt: nil, period: nil)
        let dayCopy = AskAiAllowance.limitMessage(day, timeZone: LA, locale: enUS)
        let monthCopy = AskAiAllowance.limitMessage(month, timeZone: LA, locale: enUS)
        XCTAssertEqual(norm(dayCopy), "You've used today's free Ask AI allowance. It resets at 12:00 AM.")
        XCTAssertEqual(monthCopy, "You've used this month's free Ask AI allowance. It resets on January 1.")
        XCTAssertEqual(AskAiAllowance.limitMessage(none), "You've used today's free Ask AI allowance.")
        for s in [dayCopy, monthCopy, AskAiAllowance.limitMessage(none), AskAiAllowance.upgradeTitle,
                  AskAiAllowance.upgradeCta, AskAiAllowance.unavailableCopy] {
            XCTAssertFalse(hasBanned(s), "copy would be replaced by the rate-limit text: \(s)")
        }
    }

    // MARK: usage line

    private func askAi(_ json: String) throws -> FSAskAiUsage {
        try JSONDecoder().decode(FSAskAiUsage.self, from: Data(json.utf8))
    }
    private let freeJSON = #"{"unlimited":false,"enforced":true,"period":"day","used":18750,"limit":75000,"remaining":56250,"percent_used":25,"resets_at":"2026-12-10T08:00:00+00:00","daily_used":18750,"daily_limit":75000,"monthly_used":18750,"monthly_limit":600000}"#

    func test_usageLine_percentAndLocalReset_noRawTokens() throws {
        let line = try XCTUnwrap(AskAiAllowance.usageLine(askAi(freeJSON), timeZone: LA, locale: enUS))
        XCTAssertEqual(line.percent, 25)
        XCTAssertFalse(line.maxed)
        XCTAssertEqual(norm(line.text), "25% of today's Ask AI used, resets at 12:00 AM")
        XCTAssertNil(line.text.range(of: "18750|75000|token", options: [.regularExpression, .caseInsensitive]))
    }

    func test_usageLine_month_andClamp() throws {
        var u = try askAi(freeJSON)
        u.period = "month"; u.percent_used = 100; u.resets_at = "2027-01-01T08:00:00+00:00"
        let line = try XCTUnwrap(AskAiAllowance.usageLine(u, timeZone: LA, locale: enUS))
        XCTAssertEqual(line.text, "100% of this month's Ask AI used, resets on January 1")
        XCTAssertTrue(line.maxed)
        u.percent_used = 140
        XCTAssertEqual(AskAiAllowance.usageLine(u, timeZone: LA, locale: enUS)?.percent, 100)
        u.percent_used = -5
        XCTAssertEqual(AskAiAllowance.usageLine(u, timeZone: LA, locale: enUS)?.percent, 0)
        u.percent_used = 10; u.resets_at = nil
        XCTAssertEqual(AskAiAllowance.usageLine(u)?.text, "10% of this month's Ask AI used")
    }

    func test_usageLine_hiddenForUnlimited_flagOff_missing() throws {
        var u = try askAi(freeJSON)
        u.unlimited = true
        XCTAssertNil(AskAiAllowance.usageLine(u), "subscribers see no meter")
        u = try askAi(freeJSON); u.enforced = false
        XCTAssertNil(AskAiAllowance.usageLine(u), "flag off for this user")
        u = try askAi(freeJSON); u.percent_used = nil
        XCTAssertNil(AskAiAllowance.usageLine(u), "never a made-up 0%")
        XCTAssertNil(AskAiAllowance.usageLine(nil), "older server")
        // A server without `enforced` still shows the line.
        u = try askAi(freeJSON); u.enforced = nil
        XCTAssertEqual(AskAiAllowance.usageLine(u)?.percent, 25)
    }

    // MARK: decoding

    func test_usageDecodes_withAskAi() throws {
        let json = #"{"subscribed":false,"plan_type":"free","window_days":7,"resources":{},"ask_ai":\#(freeJSON)}"#
        let u = try JSONDecoder().decode(FSUsage.self, from: Data(json.utf8))
        XCTAssertEqual(u.ask_ai?.percent_used, 25)
        XCTAssertEqual(u.ask_ai?.enforced, true)
        XCTAssertEqual(u.ask_ai?.monthly_limit, 600000)
    }

    func test_usageDecodes_withoutAskAi_forOlderServers() throws {
        let json = #"{"subscribed":false,"plan_type":"free","window_days":7,"resources":{"notes":{"unlimited":false,"used":1,"limit":5,"remaining":4}}}"#
        let u = try JSONDecoder().decode(FSUsage.self, from: Data(json.utf8))
        XCTAssertNil(u.ask_ai)
        XCTAssertNil(AskAiAllowance.usageLine(u.ask_ai))
        XCTAssertEqual(u.notes.limit, 5)
    }

    func test_usageDecodes_partialOrNullAskAi_keepsRest() throws {
        let partial = #"{"subscribed":true,"plan_type":"monthly","window_days":7,"resources":{},"ask_ai":{"unlimited":true,"percent_used":null,"resets_at":null,"remaining":null}}"#
        let u = try JSONDecoder().decode(FSUsage.self, from: Data(partial.utf8))
        XCTAssertEqual(u.ask_ai?.unlimited, true)
        XCTAssertNil(u.ask_ai?.percent_used)
        XCTAssertNil(AskAiAllowance.usageLine(u.ask_ai))
        let nulled = #"{"subscribed":false,"plan_type":"free","window_days":7,"resources":{},"ask_ai":null}"#
        XCTAssertNil(try JSONDecoder().decode(FSUsage.self, from: Data(nulled.utf8)).ask_ai)
    }

    // MARK: upgrade prompt

    func test_planBlock_askAiTitleCtaBody_othersUnchanged() {
        let info = AskAiAllowance.blockedInfo(used: 75000, limit: 75000, resetsAt: nil, period: "day")
        XCTAssertEqual(PlanBlock.title(for: info), "Free Ask AI allowance used")
        XCTAssertEqual(PlanBlock.cta(for: info), "Subscribe for unlimited Ask AI.")
        XCTAssertEqual(PlanBlock.body(for: info), "You've used today's free Ask AI allowance.")
        for r in ["notes", "agent_events", "sessions", "session_summaries", "explorer_publish"] {
            let other = BlockedInfo(resource: r, used: 1, limit: 1)
            XCTAssertEqual(PlanBlock.title(for: other), PlanBlock.title)
            XCTAssertEqual(PlanBlock.cta(for: other), PlanBlock.cta)
        }
    }

    func test_presenter_presentInfo_setsPromptAndBumpsCount() {
        let center = UpgradePromptCenter.shared
        let before = center.blockCount
        let info = AskAiAllowance.blockedInfo(used: 1, limit: 1, resetsAt: "2026-12-10T08:00:00Z", period: "day")
        center.present(info)
        XCTAssertEqual(center.prompt, info)
        XCTAssertEqual(center.blockCount, before + 1)
    }
}

// MARK: - Verse ask

final class AskAiAllowanceVerseFrameTests: XCTestCase {
    func test_parse_limitFrame_throwsAskAiLimit() {
        XCTAssertThrowsError(try VerseAskFrame.parse(limitFrameJSON())) { err in
            guard case VerseAskError.askAiLimit(_, let used, let limit, let resetsAt, let period)? = err as? VerseAskError else {
                return XCTFail("expected .askAiLimit, got \(err)")
            }
            XCTAssertEqual(used, 75000)
            XCTAssertEqual(limit, 75000)
            XCTAssertEqual(resetsAt, "2026-12-10T08:00:00+00:00")
            XCTAssertEqual(period, "day")
        }
    }

    func test_parse_otherGateCodes_stayServerErrors() {
        XCTAssertThrowsError(try VerseAskFrame.parse(
            #"{"role":"error","code":"ask_ai_usage_unavailable","content":"Ask AI isn't available right now. Please try again in a moment."}"#)) {
            XCTAssertEqual($0 as? VerseAskError, .server("Ask AI isn't available right now. Please try again in a moment."))
        }
    }

    func test_copy_limitIsAllowanceText_notRateLimitReplacement() {
        // The server content even mentions a reset; the rate regex must never apply.
        let err = VerseAskError.askAiLimit(content: "too many? slow down, rate", used: 1, limit: 1,
                                           resetsAt: "2026-12-10T08:00:00+00:00", period: "day")
        let copy = VerseAskCopy.message(for: err)
        XCTAssertNotEqual(copy, VerseAskCopy.limit)
        XCTAssertTrue(copy.hasPrefix("You've used today's free Ask AI allowance. It resets at "), copy)
        XCTAssertFalse(hasBanned(copy))
        // Regression: ordinary rate text is still replaced.
        XCTAssertEqual(VerseAskCopy.message(for: VerseAskError.server("Too many messages")), VerseAskCopy.limit)
        XCTAssertNil(VerseAskCopy.allowanceBlock(for: VerseAskError.network))
        XCTAssertEqual(VerseAskCopy.allowanceBlock(for: err)?.resource, "ask_ai")
    }
}

@MainActor
final class AskAiAllowanceVerseViewModelTests: XCTestCase {
    private struct Stub: VerseAskTransport {
        var result: () async throws -> String
        func askVerse(userId: String, question: String, context: VerseAskContext) async throws -> String { try await result() }
    }
    private let ctx = VerseAskContext(reference: "John 3:16", translation: "WEB", text: "For God so loved the world")
    private func settle() async { try? await Task.sleep(nanoseconds: 80_000_000) }
    private let limitError = VerseAskError.askAiLimit(content: "x", used: 75000, limit: 75000,
                                                      resetsAt: "2026-12-10T08:00:00+00:00", period: "day")

    func test_limit_opensPrompt_hidesRetry_keepsDraft() async {
        var presented: [BlockedInfo] = []
        var calls = 0
        let err = limitError
        let m = VerseAskViewModel(userId: "u1", verseNumber: 16, context: ctx,
                                  transport: Stub { calls += 1; if calls == 1 { throw err }; return "ok" },
                                  copyToPasteboard: { _ in }, presentUpgrade: { presented.append($0) })
        m.draft = "Who is speaking?"
        m.send(); await settle()
        guard case .failed(let q, let message) = m.phase else { return XCTFail("expected failed, got \(m.phase)") }
        XCTAssertEqual(q, "Who is speaking?")
        XCTAssertNotEqual(message, VerseAskCopy.limit)
        XCTAssertTrue(message.hasPrefix("You've used today's free Ask AI allowance."))
        XCTAssertTrue(m.blockedByAllowance, "Try again is hidden")
        XCTAssertEqual(presented.count, 1)
        XCTAssertEqual(presented.first?.resource, "ask_ai")
        XCTAssertEqual(presented.first?.resetsAt, Date(timeIntervalSince1970: 1_796_889_600))
        XCTAssertEqual(m.draft, "Who is speaking?", "the typed question is never cleared")
        // A later successful ask clears the blocked state.
        m.send(); await settle()
        XCTAssertEqual(m.phase, .answer(question: "Who is speaking?", text: "ok"))
        XCTAssertFalse(m.blockedByAllowance)
        XCTAssertEqual(presented.count, 1)
    }

    func test_otherFailure_keepsRetry_noPrompt() async {
        var presented = 0
        let m = VerseAskViewModel(userId: "u1", verseNumber: 16, context: ctx,
                                  transport: Stub { throw VerseAskError.server("Too many messages") },
                                  copyToPasteboard: { _ in }, presentUpgrade: { _ in presented += 1 })
        m.draft = "Why?"
        m.send(); await settle()
        XCTAssertEqual(m.phase, .failed(question: "Why?", message: VerseAskCopy.limit))
        XCTAssertFalse(m.blockedByAllowance)
        XCTAssertEqual(presented, 0)
    }
}

// MARK: - Chat socket frames

@MainActor
final class AskAiAllowanceChatFrameTests: XCTestCase {
    private var suite: UserDefaults!
    private let suiteName = "AskAiAllowanceChatFrameTests"

    override func setUp() async throws {
        suite = UserDefaults(suiteName: suiteName)
        suite.removePersistentDomain(forName: suiteName)
        UpgradePromptCenter.shared.dismiss()
    }
    override func tearDown() async throws {
        suite.removePersistentDomain(forName: suiteName)
        UpgradePromptCenter.shared.dismiss()
    }

    private func store() -> AgentLastVisitedChatStore { AgentLastVisitedChatStore(defaults: suite) }

    private func askAiThread() async -> AgentChatViewModel {
        let service = ThrowingTestDataService()
        service.wsBaseOverride = "ws://127.0.0.1:1"   // never reachable: no real socket
        service.agentChatsResult = [FSAgentChat(id: "a", title: "A"), FSAgentChat(id: "b", title: "B")]
        let vm = AgentChatViewModel(lastVisited: store())
        await vm.load(service: service, agentId: FSAgent.askAiId, userId: "u-\(UUID().uuidString)", chatsEnabled: true)
        return vm
    }

    private func legacyThread() async -> AgentChatViewModel {
        let service = ThrowingTestDataService()
        service.wsBaseOverride = "ws://127.0.0.1:1"
        let vm = AgentChatViewModel(lastVisited: store())
        await vm.load(service: service, agentId: "legacy-agent", userId: "u-\(UUID().uuidString)", chatsEnabled: false)
        return vm
    }

    func test_askAi_limitFrame_noBubble_restoresDraft_opensPrompt() async {
        let vm = await askAiThread()
        defer { vm.disconnect() }
        XCTAssertEqual(vm.activeChatId, "a")
        let before = vm.messages.count
        vm.sendMessage(text: "What does grace mean?")
        XCTAssertTrue(vm.isThinking)
        vm.handleSocketText(limitFrameJSON(chatId: "a"))
        XCTAssertEqual(vm.messages.count, before, "neither the sent bubble nor the limit text remains")
        XCTAssertFalse(vm.messages.contains { $0.text.contains("allowance") })
        XCTAssertFalse(vm.isThinking)
        XCTAssertEqual(vm.restoredDraft, "What does grace mean?")
        let prompt = UpgradePromptCenter.shared.prompt
        XCTAssertEqual(prompt?.resource, "ask_ai")
        XCTAssertEqual(prompt?.period, "day")
        XCTAssertEqual(prompt?.resetsAt, Date(timeIntervalSince1970: 1_796_889_600))
        XCTAssertNil(vm.sendError)
    }

    func test_askAi_limitFrame_emptyChatId_meansActiveChat() async {
        let vm = await askAiThread()
        defer { vm.disconnect() }
        vm.sendMessage(text: "q")
        vm.handleSocketText(limitFrameJSON(chatId: ""))
        XCTAssertEqual(vm.restoredDraft, "q")
        XCTAssertFalse(vm.isThinking)
    }

    func test_askAi_inputTooLong_andUnavailable_showServerText_noPrompt() async {
        for (code, content) in [
            ("ask_ai_input_too_long", "That message is too long for free Ask AI. Shorten it to 4000 characters or less."),
            ("ask_ai_usage_unavailable", "Ask AI isn't available right now. Please try again in a moment."),
        ] {
            let vm = await askAiThread()
            let before = vm.messages.count
            vm.sendMessage(text: "words")
            vm.handleSocketText(#"{"role":"error","code":"\#(code)","chat_id":"a","content":"\#(content)"}"#)
            XCTAssertEqual(vm.messages.count, before, code)
            XCTAssertEqual(vm.restoredDraft, "words", code)
            XCTAssertFalse(vm.isThinking, code)
            XCTAssertEqual(vm.sendError, content, code)
            XCTAssertNil(UpgradePromptCenter.shared.prompt, code)
            vm.disconnect()
        }
    }

    func test_askAi_gateFrameWithoutContent_usesNeutralCopy() async {
        let vm = await askAiThread()
        defer { vm.disconnect() }
        vm.sendMessage(text: "q")
        vm.handleSocketText(#"{"role":"error","code":"ask_ai_usage_unavailable","chat_id":"a"}"#)
        XCTAssertEqual(vm.sendError, AskAiAllowance.unavailableCopy)
    }

    func test_askAi_limitFrameForOtherChat_neverFillsThisComposer() async {
        let vm = await askAiThread()
        defer { vm.disconnect() }
        vm.sendMessage(text: "for a")
        await vm.selectChat("b")
        vm.handleSocketText(limitFrameJSON(chatId: "a"))
        XCTAssertNil(vm.restoredDraft, "chat a's text must not land in chat b's composer")
        XCTAssertEqual(UpgradePromptCenter.shared.prompt?.resource, "ask_ai")
    }

    func test_legacySocket_limitFrame_handledTheSame() async {
        let vm = await legacyThread()
        defer { vm.disconnect() }
        XCTAssertNil(vm.activeChatId)
        let before = vm.messages.count
        vm.sendMessage(text: "legacy question")
        vm.handleSocketText(limitFrameJSON(chatId: ""))
        XCTAssertEqual(vm.messages.count, before)
        XCTAssertEqual(vm.restoredDraft, "legacy question")
        XCTAssertFalse(vm.isThinking)
        XCTAssertEqual(UpgradePromptCenter.shared.prompt?.resource, "ask_ai")
    }

    func test_regression_chatLimit_andNormalReplies_unchanged() async {
        let vm = await askAiThread()
        defer { vm.disconnect() }
        vm.sendMessage(text: "q")
        vm.handleSocketText(#"{"role":"error","code":"chat_limit","chat_id":"","content":"limit"}"#)
        XCTAssertEqual(vm.createChatError, AskAiChatCopy.chatLimit)
        XCTAssertNil(UpgradePromptCenter.shared.prompt)
        vm.sendMessage(text: "q2")
        vm.handleSocketText(#"{"role":"assistant","chat_id":"a","content":"An answer"}"#)
        XCTAssertEqual(vm.messages.suffix(2).map(\.text), ["q2", "An answer"])
        XCTAssertFalse(vm.isThinking)
    }
}
