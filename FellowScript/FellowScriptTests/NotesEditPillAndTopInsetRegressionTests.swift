// NotesEditPillAndTopInsetRegressionTests.swift — regression guard for task
// 20261206-notes-edit-button-editor-top-inset.
//
// Root cause of the recurrence: both fixes were applied per call site only.
//   * ghostPill got .fixedSize() (Close wrapped in the iOS 26 narrow toolbar
//     slot) but its sibling gradientPill (Edit) did not, so Edit wrapped.
//   * The Dynamic Island fix (cba7514f) lived inside AnnouncementBannerCropView
//     only; NoteEditorView still relied on safe-area propagation in sheets.
// These tests pin the shared fixes in source. The editor top-inset part was
// reworked by task 20261207-note-editor-header-overlap (see the test below).

import XCTest
@testable import FellowScript

final class NotesEditPillAndTopInsetRegressionTests: XCTestCase {

    private func source(_ relative: String) throws -> String {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("FellowScript")
        return try String(contentsOf: root.appendingPathComponent(relative), encoding: .utf8)
    }

    /// Body text of `private func <name>(` up to the next `private func`.
    private func functionBody(_ name: String, in src: String) throws -> String {
        let start = try XCTUnwrap(src.range(of: "private func \(name)("))
        let rest = src[start.upperBound...]
        let end = rest.range(of: "private func ")?.lowerBound ?? rest.endIndex
        return String(rest[..<end])
    }

    func testEveryPillVariantStaysOnOneLine() throws {
        let src = try source("Notes/NoteDetailView.swift")
        for name in ["gradientPill", "ghostPill"] {
            let body = try functionBody(name, in: src)
            XCTAssertTrue(body.contains(".fixedSize()"), "\(name) must be fixedSize (narrow toolbar slot wrap)")
        }
        XCTAssertTrue(try functionBody("gradientPill", in: src).contains(".lineLimit(1)"))
    }

    /// Task 20261207-note-editor-header-overlap: the real top-inset cause was the
    /// editor's unused NavigationStack (it zeroed the top safe area in the nested
    /// full-screen-cover edit). The self-measuring header padding that papered
    /// over it raced and stacked the header under the toolbar, so it is gone.
    /// Source pins only; the real-layout guard is
    /// FellowScriptUITests/NoteEditorHeaderLayoutUITests.
    func testEditorHasNoNavigationStackOrSelfMeasuredHeaderPadding() throws {
        let src = try source("Notes/NoteEditorView.swift")
        XCTAssertFalse(src.contains("NavigationStack {"), "NoteEditorView must not wrap itself in a NavigationStack")
        XCTAssertFalse(src.contains(".topSafeAreaClearance("), "header must not be padded from a measured preference")
    }

    func testCropViewSharesWindowInsetsHelper() throws {
        let src = try source("Chat/AnnouncementBannerCropView.swift")
        XCTAssertTrue(src.contains("TopSafeAreaClearance.windowInsets"))
    }
}
