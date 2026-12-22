// AskAiRedesignTests.swift -- task 20261221-askai-chat-redesign (iPhone).
// Pure logic (marker parsing, chips, scripture blocks, highlight rules), font
// registration, source-wire parsing for the verse ask, and a render pass that
// writes PNGs of the states the UI test cannot reach (thinking, empty state,
// dialogs, banners, scripture card) to /tmp/askai-redesign-shots.
import XCTest
import SwiftUI
@testable import FellowScript

final class AskAiRedesignLogicTests: XCTestCase {

    private func src(_ n: Int) -> FSAgentSource { FSAgentSource(n: n, title: "S\(n)", domain: "x.org", url: "https://x.org/\(n)") }

    func test_markers_hoistPunctuation_putsMarkersAfterPeriod() {
        XCTAssertEqual(AskAiReply.hoistPunctuation("It is built [1][2]."), "It is built. [1][2]")
        XCTAssertEqual(AskAiReply.hoistPunctuation("one [1], two [2]."), "one, [1] two. [2]")
        XCTAssertEqual(AskAiReply.hoistPunctuation("no markers."), "no markers.")
    }

    func test_markerNumbers_inReadingOrder() {
        XCTAssertEqual(AskAiReply.markerNumbers(in: "a [2] b [1][3]"), [2, 1, 3])
    }

    func test_items_dropMarkerWithNoSource() {
        let items = AskAiReply.items(spans: [("Hello world.[1][9]", .plain)], valid: [1])
        let markers = items.flatMap { $0.pieces }.compactMap { p -> Int? in if case .marker(let n) = p { return n }; return nil }
        XCTAssertEqual(markers, [1])
    }

    func test_items_markerNeverStartsItem_gluedToPreviousWord() {
        let items = AskAiReply.items(spans: [("end. ", .plain), ("[1]", .plain)], valid: [1])
        XCTAssertEqual(items.count, 1)
        XCTAssertEqual(items[0].pieces.last, .marker(1))
    }

    func test_items_chipThenPunctuationStayTogether() {
        let items = AskAiReply.items(spans: [("See James 1:4, then", .plain)], valid: [])
        let chipItem = items.first { $0.pieces.contains { if case .chip = $0 { return true }; return false } }
        XCTAssertNotNil(chipItem)
        XCTAssertEqual(chipItem?.pieces.count, 2, "chip + comma are one unbreakable item")
    }

    func test_verseRefs_findsRangeAliasAndOrderedBooks() {
        let refs = AskAiReply.verseRefs(in: "Psalm 23:1-3 and 1 John 4:8 and John 3:16.")
        XCTAssertEqual(refs.map { $0.ref.book }, ["Psalms", "1 John", "John"])
        XCTAssertEqual(refs.first?.ref.verse, 1)
        XCTAssertEqual(refs.first?.ref.label, "Psalm 23:1-3")
    }

    func test_verseRefs_ignoresNonVerseNumbers() {
        XCTAssertTrue(AskAiReply.verseRefs(in: "Consider Psalm 23. In 2024 John 3 said").isEmpty)
    }

    func test_scriptureFromQuote_pullsReferenceIntoHeader() {
        let b = AskAiReply.scriptureFromQuote("Let steadfastness have its full effect. \u{2014} James 1:4")
        XCTAssertEqual(b.reference, "James 1:4")
        XCTAssertEqual(b.text, "Let steadfastness have its full effect.")
        XCTAssertEqual(b.ref?.chapter, 1)
    }

    func test_scriptureFromQuote_dropsMarkersInsideBlock() {
        let b = AskAiReply.scriptureFromQuote("Be still [2]. \u{2014} Psalm 46:10")
        XCTAssertFalse(b.text.contains("["))
    }

    func test_scriptureFallbackLine_parsed() {
        let b = AskAiReply.scriptureFallbackLine("John 3:16 [2]: For God so loved the world.")
        XCTAssertEqual(b?.reference, "John 3:16")
        XCTAssertEqual(b?.text, "For God so loved the world.")
        XCTAssertNil(AskAiReply.scriptureFallbackLine("Just a sentence."))
    }

    func test_markerOpacity_dimmedUntilFinal() {
        XCTAssertEqual(AskAiReply.markerOpacity(isFinal: false), 0.55)
        XCTAssertEqual(AskAiReply.markerOpacity(isFinal: true), 1)
    }

    func test_highlight_tapTogglesAndRowMapping() {
        let sources = [src(1), src(2), src(3)]
        XCTAssertEqual(AskAiReply.nextHighlight(current: nil, tapped: 2), 2)
        XCTAssertNil(AskAiReply.nextHighlight(current: 2, tapped: 2))
        XCTAssertEqual(AskAiReply.nextHighlight(current: 2, tapped: 3), 3)
        XCTAssertEqual(AskAiReply.rowIndex(forMarker: 3, in: sources), 2)
        XCTAssertNil(AskAiReply.rowIndex(forMarker: 9, in: sources))
    }

    func test_validNumbers_fallsBackToPosition() {
        XCTAssertEqual(AskAiReply.validNumbers([FSAgentSource(title: "a"), FSAgentSource(title: "b")]), [1, 2])
    }

    func test_stripUnknownMarkers_removesRawBrackets() {
        XCTAssertEqual(AskAiReply.stripUnknownMarkers("Plain answer [1].", valid: []), "Plain answer.")
        XCTAssertEqual(AskAiReply.stripUnknownMarkers("Keep [1] drop [4].", valid: [1]), "Keep [1] drop.")
    }

    func test_needsFlow_onlyWhenSomethingToRender() {
        XCTAssertFalse(AskAiReplyBody.needsFlow(text: "Consider Psalm 23.", sources: []))
        XCTAssertTrue(AskAiReplyBody.needsFlow(text: "Read John 3:16.", sources: []))
        XCTAssertTrue(AskAiReplyBody.needsFlow(text: "Yes [1].", sources: [src(1)]))
        XCTAssertFalse(AskAiReplyBody.needsFlow(text: "Yes [1].", sources: []))
        XCTAssertTrue(AskAiReplyBody.needsFlow(text: "> quoted", sources: []))
    }

    // Verse ask: the reply frame carries sources.
    func test_verseAskFrame_parsesSourcesAndStaysCompatible() throws {
        let withSources = #"{"role":"assistant","content":"Hi [1]","sources":[{"n":1,"title":"T","domain":"a.org","url":"https://a.org"}]}"#
        let r = try VerseAskFrame.parseReply(withSources)
        XCTAssertEqual(r.text, "Hi [1]")
        XCTAssertEqual(r.sources.count, 1)
        let old = #"{"role":"assistant","content":"Hi"}"#
        XCTAssertEqual(try VerseAskFrame.parseReply(old).sources, [])
        XCTAssertEqual(try VerseAskFrame.parse(old), "Hi")
    }

    // Font registration: both Source Serif 4 files are bundled with the PostScript names we use.
    func test_sourceSerif4_registered() {
        XCTAssertTrue(ScriptureFont.isAvailable(ScriptureFont.regularName), "SourceSerif4-Regular missing")
        XCTAssertTrue(ScriptureFont.isAvailable(ScriptureFont.italicName), "SourceSerif4-It missing")
        let names = UIFont.fontNames(forFamilyName: "Source Serif 4")
        XCTAssertTrue(names.contains(ScriptureFont.regularName), "family names: \(names)")
        XCTAssertTrue(names.contains(ScriptureFont.italicName), "family names: \(names)")
    }

    func test_infoPlist_listsSourceSerifFiles() {
        let fonts = Bundle.main.object(forInfoDictionaryKey: "UIAppFonts") as? [String] ?? []
        XCTAssertTrue(fonts.contains("SourceSerif4-Regular.ttf"))
        XCTAssertTrue(fonts.contains("SourceSerif4-It.ttf"))
    }
}

@MainActor
final class AskAiRedesignRenderTests: XCTestCase {
    private func shot<V: View>(_ name: String, width: CGFloat = 390, _ view: V) {
        let wrapped = ZStack { Ember.ground; view.padding(20) }
            .frame(width: width)
            .environmentObject(AppState())
            .preferredColorScheme(.dark)
        let r = ImageRenderer(content: wrapped)
        r.scale = 2
        guard let img = r.uiImage, let png = img.pngData() else { return XCTFail("render failed: \(name)") }
        let dir = "/tmp/askai-redesign-shots"
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        try? png.write(to: URL(fileURLWithPath: "\(dir)/\(name).png"))
    }

    func test_renderStates() {
        let chat = FSAgentChat(id: "c", title: "Patience in James 1")
        shot("s1-thinking", TypingIndicator().frame(maxWidth: .infinity, alignment: .leading))
        shot("s2-scripture-card", ScriptureCard(block: AskAiReply.scriptureFromQuote("Let steadfastness have its full effect, that you may be perfect and complete, lacking in nothing. \u{2014} James 1:4")))
        shot("s3-rename-dialog", EmberDialogScrim { EmberRenameDialog(chat: chat, rename: { _, _ in }, onClose: { _ in }) }.frame(height: 420))
        shot("s4-delete-dialog", EmberDialogScrim { EmberDeleteDialog(chat: chat, onCancel: {}, onDelete: {}) }.frame(height: 420))
        shot("s5-banners", VStack(spacing: 10) {
            EmberBanner(text: "Reconnecting\u{2026}", showsSpinner: true)
            EmberBanner(text: "Couldn\u{2019}t refresh this chat. Showing the saved copy.", kind: .error, actionTitle: "Retry", action: {})
            EmberBanner(text: "Your session ended. Sign in again to keep chatting.", kind: .error, actionTitle: "Sign in", action: {})
        })
        shot("s6-empty-hero", VStack(spacing: 8) {
            ZStack {
                RadialGradient(colors: [Ember.amberLight.opacity(0.28), .clear], center: .center, startRadius: 0, endRadius: 85).frame(width: 170, height: 170)
                AskAiAvatar(size: 96)
            }
            Text("Ask about Scripture").font(.inter(26, weight: .semibold)).foregroundColor(Ember.parchment)
            Text("Questions, passages, or something you are working through.").font(.inter(16)).foregroundColor(Ember.secondary).multilineTextAlignment(.center)
            Button("Start a chat") {}.buttonStyle(EmberPrimaryButtonStyle())
        }.frame(height: 360))
        shot("s7-markers", AskAiReplyBody(text: "James 1:4 describes endurance as **still being built** in you while the trial lasts. [1][2]\n\nRomans 5:3 follows the same line: suffering produces endurance. [3]",
                                         sources: [FSAgentSource(n: 1, title: "a"), FSAgentSource(n: 2, title: "b"), FSAgentSource(n: 3, title: "c")],
                                         isFinal: false, selected: nil, onMarker: { _ in }))
        shot("s8-markers-final-selected", AskAiReplyBody(text: "James 1:4 describes endurance as **still being built** in you while the trial lasts. [1][2]",
                                         sources: [FSAgentSource(n: 1, title: "a"), FSAgentSource(n: 2, title: "b")],
                                         isFinal: true, selected: 2, onMarker: { _ in }))
        XCTAssertTrue(FileManager.default.fileExists(atPath: "/tmp/askai-redesign-shots/s1-thinking.png"))
    }
}
