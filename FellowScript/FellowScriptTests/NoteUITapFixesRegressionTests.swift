// NoteUITapFixesRegressionTests.swift -- regression guard for task
// 20261201-note-ui-tap-fixes.
//
// Bugs: (1) the gold compact "Edit" pill in NoteDetailView's top bar wrapped
// to "Ed / it" because gradientPill had no fixedSize/lineLimit(1); (2) the
// NoteEditorView header sat under the status bar / clock when the presented
// editor reported a top safe area smaller than the real inset; (3) tap
// targets in both screens were under 44pt.
//
// SwiftUI layout cannot be asserted cheaply here, so these are source-pinned
// (same precedent as NotesKeyboardDismissFixRegressionTests.swift).

import XCTest
@testable import FellowScript

final class NoteUITapFixesRegressionTests: XCTestCase {

    private func readSource(_ relativePath: String) throws -> String {
        let thisFile = URL(fileURLWithPath: #filePath)
        let file = thisFile
            .deletingLastPathComponent()   // FellowScriptTests/
            .deletingLastPathComponent()   // FellowScript/
            .appendingPathComponent(relativePath)
        return try String(contentsOf: file, encoding: .utf8)
    }

    private func body(of source: String, after marker: String, length: Int) throws -> String {
        guard let r = source.range(of: marker) else {
            XCTFail("marker not found: \(marker)")
            return ""
        }
        return String(source[r.upperBound...].prefix(length))
    }

    func test_minTapTargetConstant_is44() {
        XCTAssertEqual(noteEditorMinTapTarget, 44)
    }

    func test_gradientPill_doesNotWrap() throws {
        let src = try readSource("FellowScript/Notes/NoteDetailView.swift")
        let b = try body(of: src, after: "func gradientPill(", length: 900)
        XCTAssertTrue(b.contains(".lineLimit(1)"), "Edit pill must be single line")
        XCTAssertTrue(b.contains(".fixedSize()"), "Edit pill must ignore the narrow toolbar width proposal")
        XCTAssertLessThan(b.range(of: ".fixedSize()")!.lowerBound, b.range(of: ".frame(height:")!.lowerBound,
                          "fixedSize must come before the pill's frame/background")
    }

    func test_detailIconPills_have44ptHitArea() throws {
        let src = try readSource("FellowScript/Notes/NoteDetailView.swift")
        XCTAssertGreaterThanOrEqual(src.components(separatedBy: ".frame(width: 44, height: 44)").count - 1, 2,
                       "dictation and send-in-chat pills need 44x44 hit frames")
    }

    func test_editorHeader_appliesTopInsetShortfall() throws {
        let src = try readSource("FellowScript/Notes/NoteEditorView.swift")
        XCTAssertTrue(src.contains(".padding(.top, Theme.spacingSM + topInsetShortfall)"),
                      "header must be pushed below the status bar by the measured shortfall")
        XCTAssertTrue(src.contains(".noteEditorTopInsetShortfall($topInsetShortfall)"))
        let chrome = try readSource("FellowScript/Notes/NoteEditorChrome.swift")
        XCTAssertTrue(chrome.contains("windowTop - geo.safeAreaInsets.top"))
        XCTAssertTrue(chrome.contains("max(0,"), "shortfall must never be negative (no double padding)")
    }

    func test_editorControls_useTapTargetHelper() throws {
        let src = try readSource("FellowScript/Notes/NoteEditorView.swift")
        for (marker, len) in [("var cancelChip", 650), ("var doneChip", 650), ("var editPermissionBadge", 1300)] {
            let b = try body(of: src, after: marker, length: len)
            XCTAssertTrue(b.contains(".noteEditorTapTarget()"), "\(marker) must have a 44pt hit area")
        }
        XCTAssertGreaterThanOrEqual(src.components(separatedBy: ".noteEditorTapTarget()").count - 1, 6,
                                    "cancel, done, permission, +Verse, reset, swatch")
        XCTAssertFalse(src.contains(".frame(width: 46, height: 42)"), "format buttons must be 44pt tall")
    }

    func test_keyboardAndFabPlacementUntouched() throws {
        let src = try readSource("FellowScript/Notes/NoteEditorView.swift")
        XCTAssertTrue(src.contains("measuredScreenSize"))
        XCTAssertEqual(src.components(separatedBy: ".dismissesKeyboardOnScrollAndTap()").count - 1, 1)
    }
}
