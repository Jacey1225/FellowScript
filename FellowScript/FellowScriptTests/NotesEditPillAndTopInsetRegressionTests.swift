// NotesEditPillAndTopInsetRegressionTests.swift — regression guard for task
// 20261206-notes-edit-button-editor-top-inset.
//
// Root cause of the recurrence: both fixes were applied per call site only.
//   * ghostPill got .fixedSize() (Close wrapped in the iOS 26 narrow toolbar
//     slot) but its sibling gradientPill (Edit) did not, so Edit wrapped.
//   * The Dynamic Island fix (cba7514f) lived inside AnnouncementBannerCropView
//     only; NoteEditorView still relied on safe-area propagation in sheets.
// These tests pin the shared fixes in source. iOS build/run: UNVERIFIED on the
// Linux authoring host; run serially on a Mac.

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

    func testEditorHeaderUsesSharedTopClearance() throws {
        let src = try source("Notes/NoteEditorView.swift")
        XCTAssertTrue(src.contains(".topSafeAreaClearance(enabled: !isInline)"))
    }

    func testCropViewSharesWindowInsetsHelper() throws {
        let src = try source("Chat/AnnouncementBannerCropView.swift")
        XCTAssertTrue(src.contains("TopSafeAreaClearance.windowInsets"))
    }

    func testDeficitMath() {
        // Full-screen presentation under a 59pt Dynamic Island, nothing reported.
        XCTAssertEqual(TopSafeAreaClearance.deficit(windowTop: 59, minY: 0, reported: 0), 59)
        // Safe area propagated correctly: no extra padding.
        XCTAssertEqual(TopSafeAreaClearance.deficit(windowTop: 59, minY: 0, reported: 59), 0)
        // Page-sheet card already below the status bar.
        XCTAssertEqual(TopSafeAreaClearance.deficit(windowTop: 59, minY: 70, reported: 0), 0)
        // Never negative, ignores negative reported insets.
        XCTAssertEqual(TopSafeAreaClearance.deficit(windowTop: 0, minY: 0, reported: -5), 0)
    }
}
