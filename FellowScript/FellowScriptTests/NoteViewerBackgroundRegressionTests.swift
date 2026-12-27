// NoteViewerBackgroundRegressionTests.swift -- task 20261227-note-viewer-background.
// Source pins: the iPhone note viewer sheet draws the shared warm-bloom ground
// (the group chat page's) and nothing of its own; the iPad inline viewer keeps
// the workspace panel chrome. The pixel check is NoteViewerBackgroundUITests.

import XCTest

final class NoteViewerBackgroundRegressionTests: XCTestCase {

    private func slice(from start: String, to end: String) throws -> String {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("FellowScript/Notes/NoteDetailView.swift")
        let source = try String(contentsOf: url, encoding: .utf8)
        let a = try XCTUnwrap(source.range(of: start), "missing \(start)")
        let b = try XCTUnwrap(source.range(of: end, range: a.upperBound..<source.endIndex), "missing \(end)")
        return String(source[a.upperBound..<b.lowerBound])
    }

    private func sheetBody() throws -> String {
        try slice(from: "private var sheetBody: some View {", to: ".toolbar {")
    }

    func test_sheetBody_usesSharedWarmBloomGround() throws {
        XCTAssertTrue(try sheetBody().contains(".warmBloomBackground()"))
    }

    func test_sheetBody_drawsNoGroundOfItsOwn() throws {
        let body = try sheetBody()
        for own in ["RadialGradient", "LinearGradient", "Theme.bgPage", "Color(hex:", ".background("] {
            XCTAssertFalse(body.contains(own), "sheetBody must not draw \(own) alongside the shared ground")
        }
    }

    func test_inlineBody_keepsPanelChrome() throws {
        let body = try slice(from: "private var inlineBody: some View {", to: "private var detailScroll")
        XCTAssertFalse(body.contains(".warmBloomBackground()"))
        XCTAssertTrue(body.contains("WorkspaceLayout.dockSolid"))
    }
}
