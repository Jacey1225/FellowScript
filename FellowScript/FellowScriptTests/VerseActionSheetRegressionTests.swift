// VerseActionSheetRegressionTests.swift -- task 20261227-verse-action-sheet.
// Source pins for what a UI test can't reach (VoiceOver row actions, chapter
// change dismissal, onboarding failure report).
import XCTest
@testable import FellowScript

final class VerseActionSheetRegressionTests: XCTestCase {
    private func source(_ rel: String) throws -> String {
        let file = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent(rel)
        return try String(contentsOf: file, encoding: .utf8)
    }

    func test_contextMenuAndOldSubmenus_areGone() throws {
        let reader = try source("FellowScript/Bible/BibleReaderView.swift")
        XCTAssertFalse(reader.contains(".contextMenu {"))
        XCTAssertFalse(reader.contains(#"Menu("Highlight")"#))
        XCTAssertFalse(try source("FellowScript/Bible/BibleReaderView+Highlights.swift").contains("passageMenu"))
    }

    func test_voiceOverRowActions_reachEverything() throws {
        let s = try source("FellowScript/Bible/BibleReaderView.swift")
        let start = try XCTUnwrap(s.range(of: "private func verseAccessibilityActions"))
        let end = try XCTUnwrap(s.range(of: "func copyVerse(text: String)"))
        let body = String(s[start.lowerBound..<end.lowerBound])
        for name in ["Verse actions", "Friends' highlights for verse", "Adjust passage from verse",
                     "Select verses from", "Highlight verse", "Clear highlight from verse", "Copy verse",
                     "Add verse", "Share verse", "Ask AI about verse", "Send verse",
                     "reactionAccessibilityActions", "Remove reaction from verse"] {
            XCTAssertTrue(body.contains(name), name)
        }
    }

    func test_sheetClosesOnChapterOrBookChange_andRunsActionsAfterDismiss() throws {
        let s = try source("FellowScript/Bible/VerseActionSheet.swift")
        XCTAssertTrue(s.contains("onDismiss: { reader.runPendingVerseAction() }"))
        XCTAssertTrue(s.contains(".onChange(of: vm.curChapter) { _, _ in reader.dropVerseSheet() }"))
        XCTAssertTrue(s.contains(".onChange(of: vm.curBook) { _, _ in reader.dropVerseSheet() }"))
    }

    func test_failedPassageSave_reportsToOnboarding() throws {
        let s = try source("FellowScript/Bible/BibleReaderView.swift")
        let start = try XCTUnwrap(s.range(of: "func persistPassage("))
        XCTAssertTrue(s[start.lowerBound...].prefix(2500).contains("OnboardingEngine.shared.reportFailure(.highlightSaved"))
    }

    @MainActor func test_onboardingHighlightStep_noLongerNamesTheRemovedMenu() throws {
        let s = try source("FellowScript/Onboarding/Walkthrough/OnboardingModels.swift")
        XCTAssertFalse(s.contains("Choose Highlight"))
        XCTAssertFalse(s.contains("then Highlight\""))
        let hold = OnboardingCue.verseContent(VerseCueID.hold, options: .none, presentation: .closed)
        XCTAssertEqual(hold.title, "Press and hold a verse")
    }

    // MARK: Ask AI page: Back cancels, keeps the question and answer

    private struct SlowTransport: VerseAskTransport {
        func askVerse(userId: String, question: String, context: VerseAskContext) async throws -> String {
            // Deliberately ignores cancellation: a late reply must still be dropped.
            try? await Task.sleep(nanoseconds: 40_000_000)
            return "answer to " + question
        }
    }

    @MainActor private func askVM() -> VerseAskViewModel {
        VerseAskViewModel(userId: "u1", verseNumber: 2,
                          context: VerseAskContext(reference: "Exodus 3:2", translation: "WEB", text: "bush"),
                          transport: SlowTransport(), copyToPasteboard: { _ in })
    }

    @MainActor func test_backWhileInFlight_returnsToIdle_keepsQuestion_dropsLateReply() async {
        let m = askVM()
        m.draft = "Why?"
        m.send()
        m.stopInFlight()
        XCTAssertEqual(m.phase, .idle, "no spinner left behind")
        XCTAssertEqual(m.draft, "Why?")
        try? await Task.sleep(nanoseconds: 120_000_000)
        XCTAssertEqual(m.phase, .idle, "late reply ignored")
        XCTAssertTrue(m.canSend, "can ask again")
        m.send()
        try? await Task.sleep(nanoseconds: 120_000_000)
        XCTAssertEqual(m.phase, .answer(question: "Why?", text: "answer to Why?"))
    }

    @MainActor func test_backAfterAnswer_keepsAnswer() async {
        let m = askVM()
        m.draft = "Why?"
        m.send()
        try? await Task.sleep(nanoseconds: 120_000_000)
        m.copyAnswer()
        m.stopInFlight()
        XCTAssertEqual(m.answerText, "answer to Why?")
        XCTAssertFalse(m.copied)
    }
}
