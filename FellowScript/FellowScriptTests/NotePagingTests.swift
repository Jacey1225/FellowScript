// NotePagingTests.swift -- display-only page model of the "One Passage" note
// viewer (task 20261223-note-viewer-one-passage): every word once and in order,
// formatting survives, heading rule and fallback, paging, verse tag grouping.

import XCTest
import SwiftUI
import UIKit
@testable import FellowScript

@MainActor
final class NotePagingTests: XCTestCase {

    private let para1 = "Revelation 19:11-16 emerges from a context where early Christians faced severe persecution under Roman rule. The imagery of Christ as a warrior on a white horse would have been deeply countercultural."
    private let para2 = "The white horse symbolizes purity and victory. His many crowns show universal authority, while the blood-stained robe signifies both his sacrifice and judgment on everything that opposes him."

    private func words(_ s: String) -> [String] { s.split(whereSeparator: \.isWhitespace).map(String.init) }
    private func words(_ pages: [NotePage]) -> [String] {
        words(pages.flatMap(\.lines).map(\.text).joined(separator: "\n"))
    }
    private func headings(_ pages: [NotePage]) -> [String] {
        pages.flatMap(\.lines).filter(\.isHeading).map(\.trimmed)
    }
    private func run(_ containing: String, in pages: [NotePage],
                     file: StaticString = #filePath, line: UInt = #line) -> NoteRun {
        let found = pages.flatMap(\.lines).flatMap(\.runs).first { $0.text.contains(containing) }
        XCTAssertNotNil(found, "no run containing \(containing)", file: file, line: line)
        return found ?? NoteRun(text: "")
    }

    // ── Headed notes, stored shapes ──────────────────────────────────────────

    func test_headedNote_everyStoredShape_twoPages_wordsOnceInOrder() {
        let h1 = "The outside world", h2 = "The inside world"
        let expected = words("\(h1) \(para1) \(h2) \(para2)")
        let shapes = [
            "br": "\(h1)<br><br>\(para1)<br><br>\(h2)<br><br>\(para2)",
            "plain newlines": "\(h1)\n\n\(para1)\n\n\(h2)\n\n\(para2)",
            "div": "<div>\(h1)</div><div><br></div><div>\(para1)</div><div><br></div><div>\(h2)</div><div>\(para2)</div>",
            "p": "<p>\(h1)</p><p>\(para1)</p><p>\(h2)</p><p>\(para2)</p>",
        ]
        for (name, html) in shapes {
            let pages = NotePaging.pages(html: html, title: "Christ the Conqueror")
            XCTAssertEqual(pages.count, 2, name)
            XCTAssertEqual(headings(pages), [h1, h2], name)
            XCTAssertEqual(words(pages), expected, name)
            XCTAssertEqual(pages.last?.lines.first?.trimmed, h2, name)
        }
    }

    func test_shortPreambleJoinsFirstSection_andConsecutiveHeadingsStayTogether() {
        let pages = NotePaging.pages(
            html: "Quick thought.<br><br><b>Part one</b><br><b>Subheading</b><br>\(para1)<br><b>Part two</b><br>\(para2)",
            title: "T")
        XCTAssertEqual(pages.count, 2)
        XCTAssertEqual(pages[0].lines.first?.trimmed, "Quick thought.")
        XCTAssertEqual(headings([pages[0]]), ["Part one", "Subheading"])
    }

    func test_noHeadings_stayOrdinaryText_andPageByParagraph() {
        let pages = NotePaging.pages(html: "\(para1)<br><br>\(para2)", title: "T")
        XCTAssertEqual(headings(pages), [])
        XCTAssertEqual(pages.count, 1, "second paragraph is under 200 characters, so it merges back")
        let long = NotePaging.pages(html: "\(para1)<br><br>\(para2) \(para2)", title: "T")
        XCTAssertEqual(long.count, 2)
        XCTAssertEqual(words(long), words("\(para1) \(para2) \(para2)"))
    }

    func test_headingGuess_doesNotFireOnSentences_references_listItems_orLastLine() {
        let negatives = ["God is good.", "Why does this matter?", "Read John 3:16 again", "- Faith",
                         "1. Hope", "this starts lowercase", "A line that has far too many words to be"]
        for candidate in negatives {
            let pages = NotePaging.pages(html: "\(candidate)<br>\(para1)", title: "T")
            XCTAssertEqual(headings(pages), [], candidate)
        }
        XCTAssertEqual(headings(NotePaging.pages(html: "\(para1)<br><br>Amen", title: "T")), [])
        XCTAssertEqual(headings(NotePaging.pages(html: "<b>Only bold line</b>", title: "T")), [])
        XCTAssertEqual(headings(NotePaging.pages(html: "Grace<br>Mercy<br>Peace", title: "T")), [])
    }

    // ── Short, long, bulleted, empty ─────────────────────────────────────────

    func test_shortAndEmptyNotes_areOnePage() {
        XCTAssertEqual(NotePaging.pages(html: "Be still.", title: "T").count, 1)
        XCTAssertEqual(NotePaging.pages(html: "", title: "T"), [NotePage()])
        XCTAssertEqual(NotePaging.pages(html: "<br><br>", title: "T"), [NotePage()])
    }

    func test_veryLongSingleBlock_isOnePage_noWordLost() {
        let text = Array(repeating: para1, count: 40).joined(separator: " ")
        let pages = NotePaging.pages(html: text, title: "T")
        XCTAssertEqual(pages.count, 1)
        XCTAssertEqual(words(pages), words(text))
    }

    func test_htmlLists_keepMarkers_andNeverGetAPageEach() {
        let item = "A list item that is deliberately long enough to pass the paragraph threshold, so that only the never-break-before-a-list-item rule can keep it with its neighbours on a single page here."
        for (tag, markers) in [("ul", ["•", "•", "•"]), ("ol", ["1.", "2.", "3."])] {
            let html = "<p>\(para1)</p><\(tag)><li>\(item)</li><li>\(item)</li><li>\(item)</li></\(tag)>"
            let pages = NotePaging.pages(html: html, title: "T")
            XCTAssertEqual(pages.count, 1, tag)
            let items = pages.flatMap(\.lines).filter(\.isListItem)
            XCTAssertEqual(items.map { words($0.text).first ?? "" }, markers, tag)
            XCTAssertEqual(items.map { words($0.text).dropFirst().joined(separator: " ") },
                           Array(repeating: item, count: 3), tag)
        }
    }

    func test_typedBullets_arePreservedAsTyped() {
        let pages = NotePaging.pages(html: "Prayer list\n• Mum's surgery\n• New job\n- Patience", title: "T")
        XCTAssertEqual(pages.flatMap(\.lines).map(\.text), ["Prayer list", "• Mum's surgery", "• New job", "- Patience"])
    }

    // ── Title ────────────────────────────────────────────────────────────────

    func test_titleDuplicateFirstLine_isTheOnlyOmission() {
        XCTAssertEqual(words(NotePaging.pages(html: "sunday   SERVICE<br>\(para1)", title: "Sunday Service")), words(para1))
        XCTAssertEqual(words(NotePaging.pages(html: "Sunday Service", title: "Sunday Service")), ["Sunday", "Service"])
        XCTAssertEqual(words(NotePaging.pages(html: "Sunday Service notes<br>x", title: "Sunday Service")),
                       ["Sunday", "Service", "notes", "x"])
        XCTAssertEqual(words(NotePaging.pages(html: "Hope<br>x", title: "")), ["Hope", "x"])
    }

    // ── Formatting ───────────────────────────────────────────────────────────

    /// The stored format is whatever the iOS editor's serializer writes.
    func test_editorSerializedFormatting_survives_includingBoldItalic() {
        let base = UIFont(name: "Lora-Regular", size: 16) ?? .systemFont(ofSize: 16)
        func font(_ traits: UIFontDescriptor.SymbolicTraits) -> UIFont {
            UIFont(descriptor: UIFont.systemFont(ofSize: 16).fontDescriptor.withSymbolicTraits(traits)!, size: 16)
        }
        let normal = UIColor(red: 244/255, green: 228/255, blue: 193/255, alpha: 0.78)
        let blue = UIColor(red: 126/255, green: 184/255, blue: 224/255, alpha: 1)
        let attr = NSMutableAttributedString()
        func add(_ s: String, _ extra: [NSAttributedString.Key: Any] = [:]) {
            var a: [NSAttributedString.Key: Any] = [.font: base, .foregroundColor: normal]
            a.merge(extra) { _, new in new }
            attr.append(NSAttributedString(string: s, attributes: a))
        }
        add("plain "); add("boldword", [.font: font(.traitBold)]); add(" ")
        add("italicword", [.font: font(.traitItalic)]); add(" ")
        add("bothword", [.font: font([.traitBold, .traitItalic])]); add(" ")
        add("underword", [.underlineStyle: NSUnderlineStyle.single.rawValue]); add(" ")
        add("markword", [.backgroundColor: UIColor(red: 200/255, green: 134/255, blue: 26/255, alpha: 0.28)]); add(" ")
        add("blueword", [.foregroundColor: blue])

        let pages = NotePaging.pages(html: attributedStringToHTML(attr), title: "T")
        XCTAssertTrue(run("boldword", in: pages).bold)
        XCTAssertFalse(run("boldword", in: pages).italic)
        XCTAssertTrue(run("italicword", in: pages).italic)
        XCTAssertFalse(run("italicword", in: pages).bold)
        XCTAssertTrue(run("bothword", in: pages).bold)
        XCTAssertTrue(run("bothword", in: pages).italic)
        XCTAssertTrue(run("underword", in: pages).underline)
        XCTAssertNotNil(run("markword", in: pages).highlight)
        XCTAssertNotNil(run("blueword", in: pages).color)
        let plain = run("plain", in: pages)
        XCTAssertFalse(plain.bold || plain.italic || plain.underline || plain.strikethrough)
        XCTAssertNil(plain.color, "the editor default colour is themed, not kept")
        XCTAssertNil(plain.highlight)
    }

    func test_webStrikethrough_andColour_survive() {
        let pages = NotePaging.pages(
            html: "a <s>sone</s> <strike>stwo</strike> <del>sthree</del> <span style=\"color:#7EB8E0\">tinted</span>",
            title: "T")
        for word in ["sone", "stwo", "sthree"] { XCTAssertTrue(run(word, in: pages).strikethrough, word) }
        XCTAssertNotNil(run("tinted", in: pages).color)
    }

    func test_inlineReferences_goldOnlyOnDefaultColouredText() {
        let pages = NotePaging.pages(
            html: "See Psalm 45:3-5 and <span style=\"color:#7EB8E0\">John 3:16</span> today", title: "T")
        XCTAssertTrue(run("Psalm 45:3-5", in: pages).isReference)
        XCTAssertFalse(run("John 3:16", in: pages).isReference)
        XCTAssertFalse(run("today", in: pages).isReference)
        XCTAssertEqual(words(pages), words("See Psalm 45:3-5 and John 3:16 today"))
    }

    func test_bundledViewerFaces_areRegistered() {
        for face in ["Geist-Regular", "Geist-SemiBold", "Geist-Bold", "Geist-Italic", "Geist-BoldItalic"] {
            XCTAssertEqual(UIFont(name: face, size: 19)?.fontName, face, face)
        }
    }

    func test_eachRunStyle_usesItsRealGeistFace() {
        let cases: [(bold: Bool, italic: Bool, face: String, traits: UIFontDescriptor.SymbolicTraits)] = [
            (false, false, "Geist-Regular", []),
            (true, false, "Geist-Bold", .traitBold),
            (false, true, "Geist-Italic", .traitItalic),
            (true, true, "Geist-BoldItalic", [.traitBold, .traitItalic]),
        ]
        for c in cases {
            let line = NoteLine(runs: [NoteRun(text: "w", bold: c.bold, italic: c.italic)])
            let body = NotePageBody.attributed([line], heading: false)
            XCTAssertEqual(body.runs.first?.font, Font.custom(c.face, size: 17.5, relativeTo: .body), c.face)
            // Headings stay upright SemiBold whatever the stored run says.
            let heading = NotePageBody.attributed([line], heading: true)
            XCTAssertEqual(heading.runs.first?.font,
                           Font.custom("Geist-SemiBold", size: 29, relativeTo: .title), c.face)
            // The file itself carries the style, so nothing is synthesised.
            let traits = UIFont(name: c.face, size: 17.5)?.fontDescriptor.symbolicTraits ?? []
            XCTAssertEqual(traits.intersection([.traitBold, .traitItalic]), c.traits, c.face)
        }
    }

    func test_geist_isUsedOnlyByNoteViewerAndHighlightSurfaces() throws {
        let app = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("FellowScript")
        let files = try XCTUnwrap(FileManager.default.enumerator(at: app, includingPropertiesForKeys: nil))
        var users: Set<String> = []
        for case let file as URL in files where file.pathExtension == "swift" {
            if try String(contentsOf: file, encoding: .utf8).contains("\"Geist-") {
                users.insert(file.lastPathComponent)
            }
        }
        // design-notes.md (task 20261227) asks for Geist in the highlights sheet and panel.
        XCTAssertEqual(users, ["NoteDetailView.swift", "NotePageViews.swift", "FriendHighlightsView.swift",
                               "VerseSelectionViews.swift", "HighlightSharingViews.swift",
                               "VerseTourViews.swift",
                               "VerseActionSheet.swift", "VerseSheetPages.swift", "VerseAskPage.swift"])   // task 20261227-verse-action-sheet
    }

    // ── Verse tag ────────────────────────────────────────────────────────────

    private func v(_ book: String, _ chapter: Int, _ verse: Int) -> [FSVerseComponent] {
        [.string(book), .int(chapter), .int(verse)]
    }

    func test_verseTag_groupsConsecutiveAcrossBooksAndChapters() {
        let verses = [v("Revelation", 19, 13), v("Revelation", 19, 11), v("Revelation", 19, 12),
                      v("Revelation", 19, 14), v("Revelation", 19, 15), v("Revelation", 19, 16),
                      v("Revelation", 19, 18), v("Revelation", 19, 18), v("Psalms", 45, 3),
                      v("Revelation", 20, 1)]
        XCTAssertEqual(NotePaging.verseTag(verses), "Revelation 19:11-16, 18; 20:1; Psalm 45:3")
    }

    /// The server sends chapter and verse as strings.
    func test_verseTag_acceptsServerStrings_skipsMalformed_nilWhenEmpty() {
        XCTAssertEqual(NotePaging.verseTag([[.string("John"), .string("1"), .string("14")],
                                            [.string("John"), .string("x"), .string("2")],
                                            [.string("John")]]), "John 1:14")
        XCTAssertNil(NotePaging.verseTag([]))
        XCTAssertNil(NotePaging.verseTag([[.string(""), .int(1), .int(1)]]))
    }

    // MARK: - References never wrap

    /// Lays `text` out in Geist at `width` and returns each visual line.
    private func laidOut(_ text: String, size: CGFloat, width: CGFloat) -> [NSRange] {
        let storage = NSTextStorage(string: text,
                                    attributes: [.font: UIFont(name: "Geist-Regular", size: size)!])
        let layout = NSLayoutManager()
        let box = NSTextContainer(size: CGSize(width: width, height: .greatestFiniteMagnitude))
        box.lineFragmentPadding = 0
        storage.addLayoutManager(layout)
        layout.addTextContainer(box)
        var lines: [NSRange] = []
        layout.enumerateLineFragments(forGlyphRange: layout.glyphRange(for: box)) { _, _, _, glyphs, _ in
            lines.append(layout.characterRange(forGlyphRange: glyphs, actualGlyphRange: nil))
        }
        return lines
    }

    func test_references_stayOnOneLine_atEveryWidth() {
        for ref in ["Isaiah 63:1-6", "1 Thessalonians 5:16-18", "Song of Solomon 8:6\u{2013}7"] {
            for size in [CGFloat(17.5), 23] {
                for width in stride(from: CGFloat(300), through: 420, by: 1) {
                    for lead in ["", "warrior king motifs (", "the passage draws on the words of "] {
                        let font = UIFont(name: "Geist-Regular", size: size)!
                        let fits: (String) -> Bool = {
                            ($0 as NSString).size(withAttributes: [.font: font]).width <= width - 1
                        }
                        let glued = NotePaging.keepingReferencesWhole(
                            NoteLine(runs: [NoteRun(text: "\(lead)\(ref)) and more after it")]), fits: fits).text
                        guard fits(ref) else { continue }
                        let start = (lead as NSString).length
                        let end = start + (glued as NSString).range(of: ")").location - start
                        let touching = laidOut(glued, size: size, width: width)
                            .filter { NSIntersectionRange($0, NSRange(location: start, length: end - start)).length > 0 }
                        XCTAssertEqual(touching.count, 1, "\(ref) at \(size)pt, width \(width), after '\(lead)'")
                    }
                }
            }
        }
    }

    func test_reference_tooWideForTheLine_breaksOnlyBeforeTheNumbers() {
        let line = NoteLine(runs: [NoteRun(text: "1 Thessalonians 5:16-18")])
        // Only the book name fits.
        let text = NotePaging.keepingReferencesWhole(line) { $0 == "1 Thessalonians" }.text
        XCTAssertEqual(text, "1\u{00A0}Thessalonians 5:16\u{2060}-\u{2060}18")
    }

    func test_reference_splitAcrossRuns_isGlued_andOtherTextUntouched() {
        let line = NoteLine(runs: [NoteRun(text: "see Isaiah ", bold: true), NoteRun(text: "63:1-6 today")])
        let out = NotePaging.keepingReferencesWhole(line)
        XCTAssertEqual(out.runs.map(\.text), ["see Isaiah\u{00A0}", "63:1\u{2060}-\u{2060}6 today"])
        XCTAssertEqual(out.runs.map(\.bold), [true, false])
    }
}
