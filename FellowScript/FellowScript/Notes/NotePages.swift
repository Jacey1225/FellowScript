// NotePages.swift -- note viewer "One Passage" (task
// 20261223-note-viewer-one-passage). The display-only page model: a styled note
// body becomes lines, lines become pages. Nothing here ever writes the note.
// Separate from htmlToAttributedString / NoteHTMLView, which the editor shares.

import UIKit

struct NoteRun: Equatable {
    var text: String
    var bold = false
    var italic = false
    var underline = false
    var strikethrough = false
    /// nil = the editor's default text colour (the viewer themes it).
    var color: UIColor? = nil
    var highlight: UIColor? = nil
    /// An inline verse reference on default-coloured text (drawn gold).
    var isReference = false
}

struct NoteLine: Equatable {
    var runs: [NoteRun] = []
    var isHeading = false

    var text: String { runs.map(\.text).joined() }
    var trimmed: String { text.trimmingCharacters(in: .whitespacesAndNewlines) }
    var isBlank: Bool { trimmed.isEmpty }
    var isListItem: Bool {
        trimmed.range(of: "^([•◦▪\\-*–]|\\d+[.)])\\s+", options: .regularExpression) != nil
    }
}

struct NotePage: Equatable {
    var lines: [NoteLine] = []
}

enum NotePaging {
    static let headingMaxBoldOnly = 80
    static let headingMaxPlain = 40
    static let headingMaxWords = 6
    static let longFollower = 80
    static let longParagraph = 160
    static let minPage = 200

    /// Whole pipeline. Always returns at least one page. Main thread only
    /// (the system HTML importer requires it).
    static func pages(html: String, title: String) -> [NotePage] {
        pages(lines: lines(from: importHTML(html)), title: title)
    }

    static func pages(lines: [NoteLine], title: String) -> [NotePage] {
        let marked = markingHeadings(removingTitleDuplicate(lines, title: title))
        return paginate(marked.map { $0.isHeading ? $0 : markingReferences($0) })
    }

    // MARK: - HTML -> lines

    /// Georgia on purpose: only Lora-SemiBold is bundled, so a "Lora" import
    /// cannot be trusted to report bold and italic traits.
    static func importHTML(_ body: String) -> NSAttributedString {
        guard !body.isEmpty else { return NSAttributedString() }
        let styled = """
        <html><head><meta charset="UTF-8">
        <style>
          body { font-family: Georgia; font-size: 19px; color: rgba(244,228,193,0.78);
                 background: transparent; }
          b, strong { font-weight: bold; }
          i, em     { font-style: italic; }
          u         { text-decoration: underline; }
          mark      { background-color: rgba(200,134,26,0.28); }
        </style></head><body>\(plainTextBodyToHTMLIfNeeded(body))</body></html>
        """
        guard let data = styled.data(using: .utf8),
              let attr = try? NSAttributedString(
                data: data,
                options: [.documentType: NSAttributedString.DocumentType.html,
                          .characterEncoding: String.Encoding.utf8.rawValue],
                documentAttributes: nil)
        else { return NSAttributedString(string: body) }
        return attr
    }

    static func lines(from attr: NSAttributedString) -> [NoteLine] {
        var lines: [NoteLine] = []
        var current = NoteLine()
        // A U+2028 (<br>) directly before a paragraph end is one break, as in a browser.
        var afterLineSeparator = false
        var itemCounts: [ObjectIdentifier: Int] = [:]

        attr.enumerateAttributes(in: NSRange(location: 0, length: attr.length)) { attrs, range, _ in
            var style = self.style(attrs)
            let list = (attrs[.paragraphStyle] as? NSParagraphStyle)?.textLists.last
            var buffer = String.UnicodeScalarView()
            func flush() {
                guard !buffer.isEmpty else { return }
                style.text = String(buffer)
                // The importer may keep <ul>/<ol> only as paragraph attributes,
                // with no marker characters; write the marker back.
                if current.runs.isEmpty, let list, !buffer.starts(with: "\t".unicodeScalars) {
                    let id = ObjectIdentifier(list)
                    let number = list.startingItemNumber + itemCounts[id, default: 0]
                    itemCounts[id, default: 0] += 1
                    current.runs.append(NoteRun(text: list.marker(forItemNumber: number) + " "))
                }
                current.runs.append(style)
                buffer = String.UnicodeScalarView()
            }
            for scalar in (attr.string as NSString).substring(with: range).unicodeScalars {
                switch scalar {
                case "\n", "\r", "\u{2028}", "\u{2029}":
                    if afterLineSeparator && scalar == "\n" {
                        afterLineSeparator = false
                        continue
                    }
                    flush()
                    lines.append(current)
                    current = NoteLine()
                    afterLineSeparator = scalar == "\u{2028}"
                default:
                    afterLineSeparator = false
                    buffer.append(scalar)
                }
            }
            flush()
        }
        if !current.runs.isEmpty { lines.append(current) }
        return lines.map(normalizingListMarker)
    }

    private static func style(_ attrs: [NSAttributedString.Key: Any]) -> NoteRun {
        var run = NoteRun(text: "")
        if let font = attrs[.font] as? UIFont {
            run.bold = font.fontDescriptor.symbolicTraits.contains(.traitBold)
            run.italic = font.fontDescriptor.symbolicTraits.contains(.traitItalic)
        }
        run.underline = (attrs[.underlineStyle] as? Int ?? 0) != 0
        run.strikethrough = (attrs[.strikethroughStyle] as? Int ?? 0) != 0
        if let c = attrs[.foregroundColor] as? UIColor, !isDefaultColor(c) { run.color = c }
        if let bg = attrs[.backgroundColor] as? UIColor, bg.cgColor.alpha > 0.05 { run.highlight = bg }
        return run
    }

    /// The editor's default text colour (same 0.06 tolerance as
    /// attributedStringToHTML) or the importer's black.
    static func isDefaultColor(_ color: UIColor) -> Bool {
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        color.getRed(&r, green: &g, blue: &b, alpha: &a)
        if r < 0.15 && g < 0.15 && b < 0.15 { return true }
        return abs(r - 244 / 255) < 0.06 && abs(g - 228 / 255) < 0.06 && abs(b - 193 / 255) < 0.06
    }

    /// The importer writes <ul>/<ol> markers as "\t•\t"; show them as "• ".
    private static func normalizingListMarker(_ line: NoteLine) -> NoteLine {
        let text = line.text
        guard text.hasPrefix("\t"),
              let match = text.range(of: "^\\t+[^\\t]{1,6}\\t", options: .regularExpression) else { return line }
        var drop = text[match].unicodeScalars.count
        let marker = text[match].trimmingCharacters(in: .whitespaces)
        var out = line
        var runs: [NoteRun] = []
        for var run in line.runs {
            if drop > 0 {
                let scalars = run.text.unicodeScalars
                let n = min(drop, scalars.count)
                run.text = String(String.UnicodeScalarView(scalars.dropFirst(n)))
                drop -= n
            }
            if !run.text.isEmpty { runs.append(run) }
        }
        var prefix = runs.first ?? NoteRun(text: "")
        prefix.text = marker + " "
        prefix.underline = false
        prefix.strikethrough = false
        prefix.highlight = nil
        out.runs = [prefix] + runs
        return out
    }

    // MARK: - Title and headings

    static func removingTitleDuplicate(_ lines: [NoteLine], title: String) -> [NoteLine] {
        func normalized(_ s: String) -> String {
            s.split(whereSeparator: \.isWhitespace).joined(separator: " ").lowercased()
        }
        let wanted = normalized(title)
        guard !wanted.isEmpty,
              let first = lines.firstIndex(where: { !$0.isBlank }),
              !lines[first].isListItem,
              normalized(lines[first].text) == wanted,
              lines[(first + 1)...].contains(where: { !$0.isBlank })
        else { return lines }
        var out = lines
        out.remove(at: first)
        return out
    }

    static func markingHeadings(_ lines: [NoteLine]) -> [NoteLine] {
        var out = lines
        let first = lines.firstIndex { !$0.isBlank }
        for i in lines.indices {
            let line = lines[i]
            guard !line.isBlank, !line.isListItem,
                  let next = lines[(i + 1)...].first(where: { !$0.isBlank }) else { continue }
            let text = line.trimmed

            let boldOnly = text.count <= headingMaxBoldOnly && line.runs.allSatisfy {
                $0.bold || $0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            }
            var guessed = false
            if !boldOnly,
               text.count <= headingMaxPlain,
               text.split(whereSeparator: \.isWhitespace).count <= headingMaxWords,
               let head = text.first, head.isUppercase || head.isNumber,
               let tail = text.last, !".!?,;:…".contains(tail),
               text.range(of: "\\d+:\\d+", options: .regularExpression) == nil,
               next.trimmed.count >= longFollower || next.isListItem {
                guessed = i == first || (i > 0 && (lines[i - 1].isBlank || endsSentence(lines[i - 1].trimmed)))
            }
            out[i].isHeading = boldOnly || guessed
        }
        return out
    }

    private static func endsSentence(_ s: String) -> Bool {
        s.range(of: "[.!?][\"'\u{201D}\u{2019})\\]]*$", options: .regularExpression) != nil
    }

    // MARK: - Inline references

    /// Flags "Book c:v[-v]" spans on default-coloured runs, splitting runs as needed.
    static func markingReferences(_ line: NoteLine) -> NoteLine {
        let refs = AskAiReply.verseRefs(in: line.text).map(\.range)
        guard !refs.isEmpty else { return line }
        var out = line
        out.runs = []
        var offset = 0
        for run in line.runs {
            let ns = run.text as NSString
            let whole = NSRange(location: offset, length: ns.length)
            var cuts: Set<Int> = [whole.location, NSMaxRange(whole)]
            for r in refs {
                for edge in [r.location, NSMaxRange(r)] where edge > whole.location && edge < NSMaxRange(whole) {
                    cuts.insert(edge)
                }
            }
            let sorted = cuts.sorted()
            for (a, b) in zip(sorted, sorted.dropFirst()) {
                var piece = run
                piece.text = ns.substring(with: NSRange(location: a - offset, length: b - a))
                piece.isReference = run.color == nil && refs.contains { NSLocationInRange(a, $0) }
                out.runs.append(piece)
            }
            offset += ns.length
        }
        return out
    }

    // MARK: - Unbreakable references (display only)

    /// Glues each verse reference so it cannot wrap: spaces become no-break
    /// spaces and dashes get word joiners. When `fits` says the whole reference
    /// is wider than the line (large Dynamic Type), it may break between the
    /// book and "c:v" instead; the numbers never split and nothing truncates.
    /// Offsets span runs, so a partly bold reference is handled too.
    static func keepingReferencesWhole(_ line: NoteLine, fits: (String) -> Bool = { _ in true }) -> NoteLine {
        let text = line.text as NSString
        let refs = AskAiReply.verseRefs(in: line.text).map(\.range)
        guard !refs.isEmpty else { return line }
        var replaced: [Int: String] = [:]
        for r in refs {
            let ref = text.substring(with: r) as NSString
            // The space before "c:v"; everything ahead of it is the book name.
            let colon = ref.range(of: ":").location
            let split = ref.rangeOfCharacter(from: .whitespacesAndNewlines, options: .backwards,
                                             range: NSRange(location: 0, length: colon)).location
            let whole = fits(ref as String)
            let bookFits = whole || fits(ref.substring(to: split))
            for i in 0..<ref.length {
                let ch = ref.substring(with: NSRange(location: i, length: 1))
                if ch == "-" || ch == "\u{2013}" || ch == "\u{2014}" {
                    replaced[r.location + i] = "\u{2060}\(ch)\u{2060}"
                } else if ch.allSatisfy(\.isWhitespace), whole || i > split || (i < split && bookFits) {
                    replaced[r.location + i] = "\u{00A0}"
                }
            }
        }
        var out = line
        var offset = 0
        for n in out.runs.indices {
            let ns = out.runs[n].text as NSString
            var s = ""
            var from = 0
            for i in 0..<ns.length {
                guard let new = replaced[offset + i] else { continue }
                s += ns.substring(with: NSRange(location: from, length: i - from)) + new
                from = i + 1
            }
            out.runs[n].text = s + ns.substring(from: from)
            offset += ns.length
        }
        return out
    }

    // MARK: - Pages

    static func paginate(_ lines: [NoteLine]) -> [NotePage] {
        let body = trimmingBlankEdges(lines[...])
        guard !body.isEmpty else { return [NotePage()] }

        func count(_ slice: ArraySlice<NoteLine>) -> Int { slice.reduce(0) { $0 + $1.trimmed.count } }

        var starts = [body.startIndex]
        if body.contains(where: \.isHeading) {
            var previousWasHeading = false
            for i in body.indices where !body[i].isBlank {
                if body[i].isHeading && !previousWasHeading && i > body.startIndex { starts.append(i) }
                previousWasHeading = body[i].isHeading
            }
            // A short preamble joins the first section.
            if starts.count > 1, !body[body.startIndex].isHeading,
               count(body[body.startIndex..<starts[1]]) < minPage {
                starts.remove(at: 1)
            }
        } else {
            var pageCount = 0
            var previousLength = 0
            for i in body.indices where !body[i].isBlank {
                let line = body[i]
                if i > body.startIndex, pageCount >= minPage, !line.isListItem,
                   body[i - 1].isBlank || previousLength >= longParagraph {
                    starts.append(i)
                    pageCount = 0
                }
                previousLength = line.trimmed.count
                pageCount += previousLength
            }
            if starts.count > 1, let last = starts.last, count(body[last..<body.endIndex]) < minPage {
                starts.removeLast()
            }
        }

        let ends = starts.dropFirst() + [body.endIndex]
        return zip(starts, ends).map { NotePage(lines: Array(trimmingBlankEdges(body[$0..<$1]))) }
    }

    static func trimmingBlankEdges(_ lines: ArraySlice<NoteLine>) -> ArraySlice<NoteLine> {
        var slice = lines
        while slice.first?.isBlank == true { slice = slice.dropFirst() }
        while slice.last?.isBlank == true { slice = slice.dropLast() }
        return slice
    }

    // MARK: - Attached verses

    /// "Revelation 19:11-16, 18; 20:1; Psalm 45:3"; nil when nothing usable is attached.
    static func verseTag(_ verses: [[FSVerseComponent]]) -> String? {
        var books: [String] = []
        var found: [String: [Int: Set<Int>]] = [:]
        for entry in verses {
            guard entry.count >= 3 else { continue }
            let book = entry[0].asString.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !book.isEmpty, let chapter = entry[1].asInt, let verse = entry[2].asInt,
                  chapter > 0, verse > 0 else { continue }
            if found[book] == nil { books.append(book) }
            found[book, default: [:]][chapter, default: []].insert(verse)
        }
        guard !books.isEmpty else { return nil }
        return books.map { book in
            let chapters = found[book, default: [:]].sorted { $0.key < $1.key }.map { chapter, verses in
                var ranges: [(Int, Int)] = []
                for v in verses.sorted() {
                    if let last = ranges.last, v == last.1 + 1 { ranges[ranges.count - 1].1 = v }
                    else { ranges.append((v, v)) }
                }
                let list = ranges.map { $0.0 == $0.1 ? "\($0.0)" : "\($0.0)-\($0.1)" }.joined(separator: ", ")
                return "\(chapter):\(list)"
            }
            return "\(book == "Psalms" ? "Psalm" : book) \(chapters.joined(separator: "; "))"
        }.joined(separator: "; ")
    }
}
