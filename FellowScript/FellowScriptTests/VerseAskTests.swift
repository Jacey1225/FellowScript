// VerseAskTests.swift -- task 20261112-verse-ask-ai (step 5).
// Wire frame, warm error copy and the view-model state machine. No network.

import XCTest
@testable import FellowScript

@MainActor
final class VerseAskViewModelTests: XCTestCase {
    private struct Stub: VerseAskTransport {
        var result: () async throws -> String
        func askVerse(userId: String, question: String, context: VerseAskContext) async throws -> String { try await result() }
    }
    private let ctx = VerseAskContext(reference: "John 3:16", translation: "WEB", text: "For God so loved the world")

    private func vm(_ result: @escaping () async throws -> String, copy: @escaping (String) -> Void = { _ in }) -> VerseAskViewModel {
        VerseAskViewModel(userId: "u1", verseNumber: 16, context: ctx, transport: Stub(result: result), copyToPasteboard: copy)
    }

    private func settle() async { try? await Task.sleep(nanoseconds: 80_000_000) }

    func testEmptyQuestionCannotSend() {
        let m = vm { "x" }
        m.draft = "   "
        XCTAssertFalse(m.canSend)
        m.send()
        XCTAssertEqual(m.phase, .idle)
        XCTAssertFalse(m.hasPanel)
    }

    func testSendSuccessShowsAnswer() async {
        let m = vm { "Because of love." }
        m.draft = " Why? "
        m.send()
        XCTAssertEqual(m.phase, .loading(question: "Why?"))
        await settle()
        XCTAssertEqual(m.phase, .answer(question: "Why?", text: "Because of love."))
    }

    func testFailureKeepsQuestionAndRetries() async {
        var calls = 0
        let m = vm { calls += 1; if calls == 1 { throw VerseAskError.network }; return "ok" }
        m.draft = "Why?"
        m.send(); await settle()
        XCTAssertEqual(m.phase, .failed(question: "Why?", message: VerseAskCopy.generic))
        XCTAssertEqual(m.draft, "Why?")
        m.retry(); await settle()
        XCTAssertEqual(m.phase, .answer(question: "Why?", text: "ok"))
    }

    func testCancelIgnoresLateReply() async {
        let m = vm { try? await Task.sleep(nanoseconds: 30_000_000); return "late" }
        m.draft = "Why?"
        m.send()
        m.cancel()
        await settle()
        XCTAssertEqual(m.phase, .loading(question: "Why?"))   // never became an answer
    }

    func testCopyConfirmsAndCopiesPlainText() async {
        var copied: String?
        let m = vm({ "Answer" }, copy: { copied = $0 })
        m.draft = "Why?"; m.send(); await settle()
        m.copyAnswer()
        XCTAssertEqual(copied, "Answer")
        XCTAssertTrue(m.copied)
    }

    func testQuestionLimit() {
        let m = vm { "x" }
        m.draft = String(repeating: "a", count: 501)
        XCTAssertFalse(m.canSend)
        m.draft = String(repeating: "a", count: 450)
        XCTAssertTrue(m.showsCounter)
    }

    func testWarmErrorCopy() {
        XCTAssertEqual(VerseAskCopy.message(for: VerseAskError.offline), VerseAskCopy.offline)
        XCTAssertEqual(VerseAskCopy.message(for: VerseAskError.timeout), VerseAskCopy.generic)
        XCTAssertEqual(VerseAskCopy.message(for: VerseAskError.server("Too many messages")), VerseAskCopy.limit)
        XCTAssertEqual(VerseAskCopy.message(for: VerseAskError.server("Verse text is too long.")), "Verse text is too long.")
    }
}

final class VerseAskFrameTests: XCTestCase {
    func testRequestFrameCarriesVerseContext() throws {
        let ctx = VerseAskContext(reference: "John 3:16", translation: "WEB", text: "For God")
        let json = try VerseAskFrame.request(question: "Why?", context: ctx)
        let obj = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
        XCTAssertEqual(obj["content"] as? String, "Why?")
        XCTAssertNil(obj["chat_id"])
        let v = try XCTUnwrap(obj["verse_context"] as? [String: String])
        XCTAssertEqual(v, ["reference": "John 3:16", "translation": "WEB", "text": "For God"])
    }

    func testParseAssistantFrame() throws {
        XCTAssertEqual(try VerseAskFrame.parse(#"{"role":"assistant","content":"Hi","ephemeral":true,"chat_id":""}"#), "Hi")
    }

    func testParseThrowsOnErrorEmptyAndGarbage() {
        XCTAssertThrowsError(try VerseAskFrame.parse(#"{"role":"error","content":"Nope"}"#)) {
            XCTAssertEqual($0 as? VerseAskError, .server("Nope"))
        }
        XCTAssertThrowsError(try VerseAskFrame.parse(#"{"role":"assistant","content":"  "}"#))
        XCTAssertThrowsError(try VerseAskFrame.parse("not json"))
    }
}
