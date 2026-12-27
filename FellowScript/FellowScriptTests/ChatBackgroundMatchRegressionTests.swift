// Source pins for task 20261226-chat-background-match. On iPhone the chat page and
// the composer backdrop must both come from the shared warmBloomBackground(); the
// material + tint backdrop (rendered as a grey band) is for iPad only. The pixel
// proof lives in FellowScriptUITests/ChatBackgroundMatchUITests.swift.

import XCTest

final class ChatBackgroundMatchRegressionTests: XCTestCase {
    private func source() throws -> String {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        return try String(contentsOf: root.appendingPathComponent("FellowScript/Chat/ChatThreadView.swift"), encoding: .utf8)
    }

    private func slice(_ s: String, from: String, to: String) throws -> String {
        let start = try XCTUnwrap(s.range(of: from)?.lowerBound, from)
        let end = try XCTUnwrap(s.range(of: to, range: start..<s.endIndex)?.lowerBound, to)
        return String(s[start..<end])
    }

    func test_pageGround_usesSharedBloom_notAnInlineCopy() throws {
        let content = try slice(try source(), from: "private var content: some View {", to: "VStack(spacing: 0) {")
        XCTAssertTrue(content.contains("if !embedded {"))
        XCTAssertTrue(content.contains("warmBloomBackground()"))
        XCTAssertFalse(content.contains("RadialGradient"))
        XCTAssertTrue(content.contains("pageGroundFrame = $0"), "the ground's frame feeds the composer slice")
    }

    func test_composerBackdrop_materialAndTintOnlyOnIPad() throws {
        let s = try source()
        let composer = try slice(s, from: "private var composer: some View {", to: ".padding(.top, -40)")
        let branch = try slice(composer, from: "if embedded {", to: ".mask(")
        let parts = branch.components(separatedBy: "} else {")
        XCTAssertEqual(parts.count, 2)
        XCTAssertTrue(parts[0].contains(".ultraThinMaterial"))
        XCTAssertTrue(parts[0].contains("Theme.bgPage.opacity(0.28)"))
        XCTAssertTrue(parts[1].contains("pageGroundSlice"))
        XCTAssertFalse(parts[1].contains("Material"))
        XCTAssertEqual(composer.components(separatedBy: ".ultraThinMaterial").count, 2, "no second material outside the iPad branch")
    }

    func test_pageGroundSlice_redrawsSharedBloomInPageRegister() throws {
        let body = try slice(try source(), from: "private var pageGroundSlice: some View {", to: "private var composer: some View {")
        XCTAssertTrue(body.contains(".warmBloomBackground()"))
        XCTAssertTrue(body.contains(".frame(width: pageGroundFrame.width, height: pageGroundFrame.height)"))
        XCTAssertTrue(body.contains("pageGroundFrame.minX - origin.x"))
        XCTAssertTrue(body.contains("pageGroundFrame.minY - origin.y"))
        XCTAssertTrue(body.contains(".clipped()"))
    }
}
