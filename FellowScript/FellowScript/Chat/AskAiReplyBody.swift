// AskAiReplyBody.swift -- Ask AI chat redesign (task 20261221-askai-chat-redesign).
// Renders one Ask AI reply: words, inline verse chips and [n] citation marker
// pills laid out in a flow, scripture blocks (layout B) and the matching
// highlight state for the Sources list. The parsing is pure (AskAiReply) so
// the unit tests cover it without any view.
//
// Rules from the spec (section 3 to 5):
//  - order inside a sentence: words, chip, punctuation, then markers; a marker
//    never starts a line (it is glued to the word before it);
//  - a marker with no matching source is dropped, never shown as raw "[n]";
//  - markers are dimmed (.55) and inert until the reply is finished;
//  - markers never appear inside a scripture block.

import SwiftUI

// ── Pure parsing ─────────────────────────────────────────────────────────────
struct AskAiVerseRef: Equatable {
    let label: String      // as written, e.g. "James 1:4-6"
    let book: String       // canonical, e.g. "James"
    let chapter: Int
    let verse: Int         // first verse of a range
}

enum ReplyStyle: Equatable { case plain, bold, italic, boldItalic, code }

enum ReplyPiece: Equatable {
    case text(String, ReplyStyle)
    case chip(AskAiVerseRef)
    case marker(Int)
}

/// Words, chips and markers that must never be split across lines.
struct ReplyItem: Equatable { var pieces: [ReplyPiece] = [] }

enum AskAiReply {
    // Book names (canonical), longest first so "1 John" beats "John".
    private static let aliases: [String: String] = ["Psalm": "Psalms", "Song of Songs": "Song of Solomon"]
    private static let bookPattern: String = {
        let names = (BibleData.bookNames + Array(aliases.keys)).sorted { $0.count > $1.count }
        return names.map(NSRegularExpression.escapedPattern(for:)).joined(separator: "|")
    }()
    // Whole-word book, chapter:verse, optional range.
    private static let verseRegex = try! NSRegularExpression(
        pattern: "(?<![A-Za-z0-9])(\(bookPattern))\\s+(\\d{1,3}):(\\d{1,3})(?:\\s?[-\u{2013}\u{2014}]\\s?\\d{1,3})?(?![0-9])")
    private static let markerRegex = try! NSRegularExpression(pattern: "\\[(\\d{1,2})\\]")
    private static let hoistRegex = try! NSRegularExpression(
        pattern: "((?:\\s*\\[\\d{1,2}\\])+)[ \\t]*([.,;:!?)\u{201D}\u{2019}\"]+)")
    // "John 3:16 [2]: For God so loved..." (the Scripture fallback line)
    private static let fallbackLine = try! NSRegularExpression(
        pattern: "^((?:[1-3] )?[A-Za-z]+(?: [A-Za-z]+)* \\d{1,3}:\\d{1,3}(?:[-\u{2013}]\\d{1,3})?)\\s*(?:\\[\\d{1,2}\\])+:\\s+(.+)$")

    private static func ns(_ s: String) -> NSString { s as NSString }

    /// "word [1]." becomes "word.[1]": punctuation first, then markers.
    static func hoistPunctuation(_ text: String) -> String {
        hoistRegex.stringByReplacingMatches(in: text, range: NSRange(location: 0, length: ns(text).length),
                                            withTemplate: "$2$1")
    }

    /// Marker numbers in reading order (duplicates kept).
    static func markerNumbers(in text: String) -> [Int] {
        markerRegex.matches(in: text, range: NSRange(location: 0, length: ns(text).length))
            .compactMap { Int(ns(text).substring(with: $0.range(at: 1))) }
    }

    /// Verse references found in running text.
    static func verseRefs(in text: String) -> [(range: NSRange, ref: AskAiVerseRef)] {
        verseRegex.matches(in: text, range: NSRange(location: 0, length: ns(text).length)).compactMap { m in
            let book0 = ns(text).substring(with: m.range(at: 1))
            let book = aliases[book0] ?? book0
            guard BibleData.bookNames.contains(book),
                  let ch = Int(ns(text).substring(with: m.range(at: 2))),
                  let v = Int(ns(text).substring(with: m.range(at: 3))) else { return nil }
            return (m.range, AskAiVerseRef(label: ns(text).substring(with: m.range), book: book, chapter: ch, verse: v))
        }
    }

    /// Splits styled spans into unbreakable items. `valid` = source numbers that exist.
    static func items(spans: [(String, ReplyStyle)], valid: Set<Int>, detectChips: Bool = true) -> [ReplyItem] {
        var items: [ReplyItem] = []
        var cur = ReplyItem()
        func endItem() { if !cur.pieces.isEmpty { items.append(cur); cur = ReplyItem() } }
        func addText(_ s: String, _ st: ReplyStyle) {
            guard !s.isEmpty else { return }
            if case .text(let prev, let pst)? = cur.pieces.last, pst == st {
                cur.pieces[cur.pieces.count - 1] = .text(prev + s, st)
            } else { cur.pieces.append(.text(s, st)) }
        }
        func addMarker(_ n: Int) {
            guard valid.contains(n) else { return }
            if cur.pieces.isEmpty, !items.isEmpty { items[items.count - 1].pieces.append(.marker(n)) }
            else { cur.pieces.append(.marker(n)) }
        }
        for (str, style) in spans {
            // Segment the string into text / marker / chip.
            var marks: [(NSRange, ReplyPiece)] = []
            for m in markerRegex.matches(in: str, range: NSRange(location: 0, length: ns(str).length)) {
                if let n = Int(ns(str).substring(with: m.range(at: 1))) { marks.append((m.range, .marker(n))) }
            }
            if detectChips && style == .plain {
                for v in verseRefs(in: str) { marks.append((v.range, .chip(v.ref))) }
            }
            marks.sort { $0.0.location < $1.0.location }
            var pos = 0
            func words(_ s: String) {
                var buf = ""
                for ch in s {
                    if ch.isWhitespace { addText(buf, style); buf = ""; endItem() } else { buf.append(ch) }
                }
                addText(buf, style)
            }
            for (r, piece) in marks {
                if r.location < pos { continue }
                words(ns(str).substring(with: NSRange(location: pos, length: r.location - pos)))
                switch piece {
                case .marker(let n): addMarker(n)
                case .chip: cur.pieces.append(piece)
                default: break
                }
                pos = r.location + r.length
            }
            words(ns(str).substring(from: pos))
        }
        endItem()
        return items
    }

    /// The reference and quote for a scripture block, or nil.
    struct ScriptureBlock: Equatable { let reference: String; let text: String; let ref: AskAiVerseRef? }

    /// A "John 3:16 [2]: For God so loved..." line (the backend's Scripture fallback).
    static func scriptureFallbackLine(_ line: String) -> ScriptureBlock? {
        let t = line.trimmingCharacters(in: .whitespaces)
        guard let m = fallbackLine.firstMatch(in: t, range: NSRange(location: 0, length: ns(t).length)) else { return nil }
        let ref = ns(t).substring(with: m.range(at: 1))
        let body = ns(t).substring(with: m.range(at: 2))
        return ScriptureBlock(reference: ref, text: body, ref: verseRefs(in: ref).first?.ref)
    }

    /// A blockquote ("> text" lines) is Scripture: pull a trailing "- Ref" or "(Ref)" into the header.
    static func scriptureFromQuote(_ quote: String) -> ScriptureBlock {
        var body = hoistFree(quote).trimmingCharacters(in: .whitespacesAndNewlines)
        var ref: AskAiVerseRef?
        if let last = verseRefs(in: body).last, ns(body).length - (last.range.location + last.range.length) <= 3 {
            ref = last.ref
            var cut = ns(body).substring(to: last.range.location)
            cut = cut.trimmingCharacters(in: CharacterSet(charactersIn: " \t(\u{2014}\u{2013}-"))
            body = cut
        } else if let first = verseRefs(in: body).first, first.range.location <= 2 {
            ref = first.ref
            body = ns(body).substring(from: first.range.location + first.range.length)
                .trimmingCharacters(in: CharacterSet(charactersIn: " \t:\u{2014}\u{2013}-"))
        }
        return ScriptureBlock(reference: ref?.label ?? "Scripture", text: body, ref: ref)
    }

    /// Scripture blocks never carry citation markers.
    static func hoistFree(_ s: String) -> String {
        markerRegex.stringByReplacingMatches(in: s, range: NSRange(location: 0, length: ns(s).length), withTemplate: "")
            .replacingOccurrences(of: "  ", with: " ")
    }

    /// Removes markers that point at no source (used by the plain renderer).
    static func stripUnknownMarkers(_ text: String, valid: Set<Int>) -> String {
        let t = hoistPunctuation(text)
        let r = NSRange(location: 0, length: ns(t).length)
        var out = ""
        var pos = 0
        for m in markerRegex.matches(in: t, range: r) {
            let n = Int(ns(t).substring(with: m.range(at: 1))) ?? -1
            if valid.contains(n) { continue }
            var start = m.range.location
            // swallow the single space before a dropped marker
            if start > pos, ns(t).substring(with: NSRange(location: start - 1, length: 1)) == " " { start -= 1 }
            out += ns(t).substring(with: NSRange(location: pos, length: start - pos))
            pos = m.range.location + m.range.length
        }
        return out + ns(t).substring(from: pos)
    }

    /// Opacity of a marker pill: dimmed until the reply has finished.
    static func markerOpacity(isFinal: Bool) -> Double { isFinal ? 1 : 0.55 }
    /// Highlight toggles: tapping the highlighted marker again clears it.
    static func nextHighlight(current: Int?, tapped: Int) -> Int? { current == tapped ? nil : tapped }
    /// Highlighted row index (0-based) for marker n, matched on `FSAgentSource.n` or position.
    static func rowIndex(forMarker n: Int, in sources: [FSAgentSource]) -> Int? {
        if let i = sources.firstIndex(where: { $0.n == n }) { return i }
        return (n >= 1 && n <= sources.count && sources[n - 1].n == nil) ? n - 1 : nil
    }
    static func validNumbers(_ sources: [FSAgentSource]) -> Set<Int> {
        Set(sources.enumerated().map { $0.element.n ?? ($0.offset + 1) })
    }
}

// ── Flow layout ──────────────────────────────────────────────────────────────
struct ReplyFlowLayout: Layout {
    var hSpacing: CGFloat = 5
    var vSpacing: CGFloat = 2

    private func rows(_ subviews: Subviews, maxWidth: CGFloat) -> (rows: [[Int]], sizes: [CGSize]) {
        var rows: [[Int]] = [[]]
        var sizes: [CGSize] = []
        var x: CGFloat = 0
        for (i, sv) in subviews.enumerated() {
            var s = sv.sizeThatFits(.unspecified)
            if s.width > maxWidth { s = sv.sizeThatFits(ProposedViewSize(width: maxWidth, height: nil)) }
            sizes.append(s)
            if x > 0 && x + s.width > maxWidth + 0.5 { rows.append([]); x = 0 }
            rows[rows.count - 1].append(i)
            x += s.width + hSpacing
        }
        return (rows, sizes)
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxW = proposal.width ?? .infinity
        let (rs, sizes) = rows(subviews, maxWidth: maxW.isFinite ? maxW : 100_000)
        var h: CGFloat = 0, w: CGFloat = 0
        for (ri, r) in rs.enumerated() {
            guard !r.isEmpty else { continue }
            h += r.map { sizes[$0].height }.max() ?? 0
            if ri < rs.count - 1 { h += vSpacing }
            w = max(w, r.reduce(0) { $0 + sizes[$1].width } + hSpacing * CGFloat(r.count - 1))
        }
        return CGSize(width: maxW.isFinite ? maxW : w, height: h)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let (rs, sizes) = rows(subviews, maxWidth: bounds.width)
        var y = bounds.minY
        for r in rs {
            guard !r.isEmpty else { continue }
            let rh = r.map { sizes[$0].height }.max() ?? 0
            var x = bounds.minX
            for i in r {
                subviews[i].place(at: CGPoint(x: x, y: y + (rh - sizes[i].height) / 2),
                                  anchor: .topLeading, proposal: ProposedViewSize(sizes[i]))
                x += sizes[i].width + hSpacing
            }
            y += rh + vSpacing
        }
    }
}

// ── Views ────────────────────────────────────────────────────────────────────
/// 22 pt marker pill. Tap area 44 x 44 (invisible); dimmed and inert until final.
struct CitationMarker: View {
    let n: Int
    let isFinal: Bool
    let selected: Bool
    let onTap: (Int) -> Void

    var body: some View {
        let pill = Text("\(n)")
            .font(.inter(12, weight: .semibold))
            .foregroundColor(selected ? Ember.ink : Ember.amberLight)
            .padding(.horizontal, 6)
            .frame(minWidth: 22, minHeight: 22, maxHeight: 22)
            .background(Capsule().fill(selected ? Ember.amber : Ember.amber.opacity(0.20)))
            .overlay(Capsule().stroke(Ember.amberLight.opacity(0.55), lineWidth: selected ? 0 : 1))
            .opacity(AskAiReply.markerOpacity(isFinal: isFinal))
            .offset(y: 2)
            .padding(.leading, 3)
        if isFinal {
            Button { onTap(n) } label: {
                pill.contentShape(Rectangle().inset(by: -11))
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Source \(n)")
            .accessibilityAddTraits(.isButton)
            .accessibilityIdentifier("ask-ai-marker-\(n)")
        } else {
            pill.accessibilityHidden(true)
        }
    }
}

/// 30 pt verse chip; opens the Bible at the passage.
struct VerseChip: View {
    let ref: AskAiVerseRef
    @EnvironmentObject private var appState: AppState

    var body: some View {
        Button {
            appState.pendingBibleNav = BibleNavTarget(book: ref.book, chapter: ref.chapter, verse: ref.verse)
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "book").font(.system(size: 14, weight: .regular))
                Text(ref.label).font(.inter(15, weight: .semibold)).lineLimit(1).fixedSize()
            }
            .foregroundColor(Ember.amberLight)
            .padding(.horizontal, 12)
            .frame(height: 30)
            .background(Capsule().fill(Ember.amber.opacity(0.14)))
            .overlay(Capsule().stroke(Ember.amberLight.opacity(0.45), lineWidth: 1))
            .contentShape(Rectangle().inset(by: -7))
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(ref.label), opens the Bible")
        .accessibilityIdentifier("ask-ai-verse-chip")
    }
}

/// Scripture card, layout B: reference header strip, then the verse in Source Serif 4.
struct ScriptureCard: View {
    let block: AskAiReply.ScriptureBlock
    @EnvironmentObject private var appState: AppState

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button(action: open) {
                HStack(spacing: 8) {
                    Image(systemName: "book").font(.system(size: 16)).foregroundColor(Ember.amberLight)
                    Text(block.reference).font(.scriptureRef(16)).foregroundColor(Ember.amberLight).lineLimit(1)
                    Spacer(minLength: 8)
                    Text("Open").font(.inter(14, weight: .semibold))
                    Image(systemName: "chevron.right").font(.system(size: 13, weight: .semibold))
                }
                .foregroundColor(Ember.amberLight)
                .padding(.horizontal, 16).padding(.vertical, 10)
                .frame(minHeight: 44)
                .background(Ember.amber.opacity(0.12))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(block.ref == nil)
            .accessibilityLabel("\(block.reference), open in the Bible")
            Rectangle().fill(Ember.border).frame(height: 1)
            Text(block.text)
                .font(.scripture(18))
                .lineSpacing(3)            // 18 / 28
                .foregroundColor(Ember.parchment)
                .padding(EdgeInsets(top: 16, leading: 18, bottom: 18, trailing: 18))
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .background(Ember.card)
        .clipShape(RoundedRectangle(cornerRadius: 20))
        .overlay(RoundedRectangle(cornerRadius: 20).stroke(Ember.border, lineWidth: 1))
        .accessibilityIdentifier("ask-ai-scripture-card")
    }

    private func open() {
        guard let r = block.ref else { return }
        appState.pendingBibleNav = BibleNavTarget(book: r.book, chapter: r.chapter, verse: r.verse)
    }
}

/// One paragraph / list item: flowed words, chips and markers.
struct ReplyFlow: View {
    let items: [ReplyItem]
    let isFinal: Bool
    let selected: Int?
    let onMarker: (Int) -> Void
    var size: CGFloat = 17
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver

    var body: some View {
        if voiceOver {
            flow.accessibilityRepresentation { representation }
        } else {
            flow
        }
    }

    /// VoiceOver reads the paragraph as one sentence, then offers each marker as a button.
    private var representation: some View {
        VStack(alignment: .leading) {
            Text(plain)
            if isFinal {
                ForEach(Array(markers.enumerated()), id: \.offset) { _, n in
                    Button("Source \(n)") { onMarker(n) }
                }
            }
        }
    }

    private var flow: some View {
        ReplyFlowLayout {
            ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                HStack(spacing: 0) {
                    ForEach(Array(group(item).enumerated()), id: \.offset) { _, g in
                        switch g {
                        case .text(let t): t
                        case .chip(let r): VerseChip(ref: r)
                        case .marker(let n):
                            CitationMarker(n: n, isFinal: isFinal, selected: selected == n, onTap: onMarker)
                        }
                    }
                }
                .fixedSize()
                .frame(minHeight: 24)
            }
        }
    }

    private enum Part { case text(Text), chip(AskAiVerseRef), marker(Int) }

    private func group(_ item: ReplyItem) -> [Part] {
        var out: [Part] = []
        var run: Text?
        func flush() { if let r = run { out.append(.text(r)); run = nil } }
        for p in item.pieces {
            switch p {
            case .text(let s, let st):
                let t = styled(s, st)
                run = run.map { $0 + t } ?? t
            case .chip(let r): flush(); out.append(.chip(r))
            case .marker(let n): flush(); out.append(.marker(n))
            }
        }
        flush()
        return out
    }

    private func styled(_ s: String, _ st: ReplyStyle) -> Text {
        let color = Ember.parchment
        if st == .plain, Linkify.segments(s).contains(where: { $0.isLink }) {
            return Text(MentionText.linkified(s)).font(.inter(size)).foregroundColor(color)
        }
        switch st {
        case .plain:      return Text(s).font(.inter(size)).foregroundColor(color)
        case .bold:       return Text(s).font(.inter(size, weight: .bold)).foregroundColor(color)
        case .italic:     return Text(s).font(.inter(size).italic()).foregroundColor(color)
        case .boldItalic: return Text(s).font(.inter(size, weight: .bold).italic()).foregroundColor(color)
        case .code:       return Text(s).font(.system(size: size - 2, design: .monospaced)).foregroundColor(Theme.goldLight)
        }
    }

    private var plain: String {
        items.map { $0.pieces.compactMap { p -> String? in
            switch p { case .text(let s, _): return s; case .chip(let r): return r.label; case .marker: return nil } }.joined() }
            .joined(separator: " ")
    }
    private var markers: [Int] {
        items.flatMap { $0.pieces.compactMap { p -> Int? in if case .marker(let n) = p { return n }; return nil } }
    }
}

/// The whole reply: blocks in order, scripture cards inline with 12 pt margin.
struct AskAiReplyBody: View {
    let text: String
    let sources: [FSAgentSource]
    var isFinal: Bool = true
    let selected: Int?
    let onMarker: (Int) -> Void
    /// Verse chips navigate to the Bible tab; off where that would be wrong (verse-ask panel).
    var detectChips: Bool = true

    var body: some View {
        let valid = AskAiReply.validNumbers(sources)
        let blocks = merged(parseBlocks(AskAiReply.hoistPunctuation(text)))
        VStack(alignment: .leading, spacing: 12) {
            ForEach(Array(blocks.enumerated()), id: \.offset) { _, b in
                view(for: b, valid: valid)
            }
        }
    }

    /// True when the reply needs the flow renderer (a valid marker, a verse
    /// reference, a scripture quote or a Scripture fallback line).
    static func needsFlow(text: String, sources: [FSAgentSource]) -> Bool {
        let valid = AskAiReply.validNumbers(sources)
        if AskAiReply.markerNumbers(in: text).contains(where: valid.contains) { return true }
        if !AskAiReply.verseRefs(in: text).isEmpty { return true }
        return text.split(separator: "\n").contains { $0.hasPrefix(">") || AskAiReply.scriptureFallbackLine(String($0)) != nil }
    }

    private enum Merged { case block(MDBlock), quote(String) }

    /// Adjacent blockquote lines become one quote.
    private func merged(_ blocks: [MDBlock]) -> [Merged] {
        var out: [Merged] = []
        for b in blocks {
            if case .blockquote(let spans) = b {
                let s = Self.plainText(spans)
                if case .quote(let prev)? = out.last { out[out.count - 1] = .quote(prev + " " + s) } else { out.append(.quote(s)) }
            } else { out.append(.block(b)) }
        }
        return out
    }

    private static func plainText(_ spans: [MDSpan]) -> String {
        spans.map { s -> String in
            switch s { case .plain(let t), .bold(let t), .italic(let t), .boldItalic(let t), .code(let t): return t }
        }.joined()
    }
    private static func styled(_ spans: [MDSpan]) -> [(String, ReplyStyle)] {
        spans.map { s in
            switch s {
            case .plain(let t): return (t, .plain)
            case .bold(let t): return (t, .bold)
            case .italic(let t): return (t, .italic)
            case .boldItalic(let t): return (t, .boldItalic)
            case .code(let t): return (t, .code)
            }
        }
    }

    @ViewBuilder
    private func view(for m: Merged, valid: Set<Int>) -> some View {
        switch m {
        case .quote(let q):
            ScriptureCard(block: AskAiReply.scriptureFromQuote(q)).padding(.vertical, 0)
        case .block(let b):
            switch b {
            case .paragraph(let spans):
                if let sc = AskAiReply.scriptureFallbackLine(Self.plainText(spans)) {
                    ScriptureCard(block: sc)
                } else {
                    flow(spans, valid: valid)
                }
            case .bullet(let spans):
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text("\u{2022}").font(.inter(17)).foregroundColor(Ember.amberLight)
                    flow(spans, valid: valid)
                }
            case .ordered(let n, let spans):
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text("\(n).").font(.inter(17)).foregroundColor(Ember.amberLight).frame(minWidth: 20, alignment: .trailing)
                    flow(spans, valid: valid)
                }
            case .heading(_, let spans):
                Text(Self.plainText(spans)).font(.inter(19, weight: .semibold)).foregroundColor(Ember.parchment)
            case .code(let raw):
                Text(raw).font(.system(size: 14, design: .monospaced)).foregroundColor(Ember.amberLight)
                    .padding(10).background(Ember.card).clipShape(RoundedRectangle(cornerRadius: 10))
            case .blockquote, .rule:
                EmptyView()
            }
        }
    }

    private func flow(_ spans: [MDSpan], valid: Set<Int>) -> some View {
        ReplyFlow(items: AskAiReply.items(spans: Self.styled(spans), valid: valid, detectChips: detectChips),
                  isFinal: isFinal, selected: selected, onMarker: onMarker)
    }
}
