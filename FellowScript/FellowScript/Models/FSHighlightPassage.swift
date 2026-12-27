// Models/FSHighlightPassage.swift -- task 20261227-joined-highlights-fellowship.
// A "passage" is derived, never stored: consecutive verses of one chapter with
// the same owner, the same non-null passage_id and the same color (the server's
// rule, backend/interactions/highlight_passages.py). Every surface uses this one
// derivation and label format.

import Foundation

enum HighlightColor {
    static func name(_ hex: String) -> String {
        switch hex.uppercased() {
        case "#F5E642": return "Yellow"
        case "#E07070": return "Red"
        case "#6DBF7E": return "Green"
        case "#7EB8E0": return "Blue"
        case "#B07EE0": return "Purple"
        case VerseReactionEmoji.neutralColor: return "Reaction"
        default:        return "Color"
        }
    }
}

struct HighlightRun: Identifiable, Equatable {
    let book: String
    let chapter: Int
    let start: Int
    let end: Int
    let color: String
    let passageId: String?

    var id: String { "\(book)-\(chapter)-\(start)" }
    var verses: ClosedRange<Int> { start...end }
    var keys: [String] { verses.map { "\(book)-\(chapter)-\($0)" } }
    var isPassage: Bool { end > start }
    var label: String { Self.label(book: book, chapter: chapter, start: start, end: end) }
    var spokenLabel: String {
        isPassage ? "\(book) \(chapter), verses \(start) to \(end)" : "\(book) \(chapter):\(start)"
    }

    static func label(book: String, chapter: Int, start: Int, end: Int) -> String {
        end > start ? "\(book) \(chapter):\(start)-\(end)" : "\(book) \(chapter):\(start)"
    }

    /// Runs for any set of highlights, in canonical Bible order. Keys that don't
    /// parse stay as single rows (chapter 0) so nothing silently disappears.
    static func derive(colors: [String: String], passages: [String: String]) -> [HighlightRun] {
        let rows = colors.map { FSHighlight.from(key: $0.key, color: $0.value) }.sorted(by: canonicalOrder)
        var runs: [HighlightRun] = []
        for h in rows {
            let pid = passages[h.id]
            if let last = runs.last, let pid, last.passageId == pid, last.color == h.color,
               last.book == h.book, last.chapter == h.chapter, last.end + 1 == h.verse {
                runs[runs.count - 1] = HighlightRun(book: h.book, chapter: h.chapter, start: last.start,
                                                    end: h.verse, color: h.color, passageId: pid)
            } else {
                runs.append(HighlightRun(book: h.book, chapter: h.chapter, start: h.verse,
                                         end: h.verse, color: h.color, passageId: pid))
            }
        }
        return runs
    }

    static func canonicalOrder(_ a: FSHighlight, _ b: FSHighlight) -> Bool {
        let order = BibleData.bookNames
        let ai = order.firstIndex(of: a.book) ?? order.count
        let bi = order.firstIndex(of: b.book) ?? order.count
        if ai != bi { return ai < bi }
        if a.book != b.book { return a.book < b.book }
        return (a.chapter, a.verse) < (b.chapter, b.verse)
    }

    /// The run holding one verse, or nil if that verse isn't highlighted.
    static func containing(book: String, chapter: Int, verse: Int,
                           colors: [String: String], passages: [String: String]) -> HighlightRun? {
        let prefix = "\(book)-\(chapter)-"
        guard colors[prefix + "\(verse)"] != nil else { return nil }
        return derive(colors: colors.filter { $0.key.hasPrefix(prefix) }, passages: passages)
            .first { $0.verses.contains(verse) }
    }

    /// Passage ids after a range write, mirroring the server: the range takes
    /// `id`, and any same-color passage overlapping or touching it is relabeled.
    static func passagesAfterWrite(book: String, chapter: Int, range: ClosedRange<Int>, color: String,
                                   id: String, colors: [String: String],
                                   passages: [String: String]) -> [String: String] {
        let prefix = "\(book)-\(chapter)-"
        var out = passages
        for run in derive(colors: colors.filter { $0.key.hasPrefix(prefix) }, passages: passages)
        where run.passageId != nil && run.color == color
            && run.end >= range.lowerBound - 1 && run.start <= range.upperBound + 1 {
            for key in run.keys { out[key] = id }
        }
        for v in range { out[prefix + "\(v)"] = id }
        return out
    }
}

/// Contiguous verse selection anchored on the first verse chosen.
struct VerseSelection: Equatable {
    var anchor: Int
    var lower: Int
    var upper: Int
    var adjusting: Bool

    var range: ClosedRange<Int> { lower...upper }
    var count: Int { upper - lower + 1 }

    init(anchor: Int, upper: Int? = nil, adjusting: Bool = false) {
        self.anchor = anchor
        self.lower = anchor
        self.upper = upper ?? anchor
        self.adjusting = adjusting
    }

    /// Anchor-to-`verse` range; nil when the sole selected verse is tapped (exit).
    func tapping(_ verse: Int) -> VerseSelection? {
        if count == 1, verse == lower { return nil }
        var s = self
        s.lower = min(anchor, verse)
        s.upper = max(anchor, verse)
        return s
    }
}
