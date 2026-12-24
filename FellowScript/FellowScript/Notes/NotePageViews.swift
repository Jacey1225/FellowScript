// NotePageViews.swift -- the presentational pieces of the "One Passage" note
// viewer (task 20261223-note-viewer-one-passage): page body text, progress bar,
// verse/page meta row and the round toolbar icon. NoteDetailView owns state.

import SwiftUI

private extension Color {
    /// The viewer's reading colour for default-coloured note text.
    static let passageText = Color(hex: "#EFE3C6")
}

/// One page of the note body: heading lines in Geist SemiBold, the lines
/// between them as one selectable Geist block.
struct NotePageBody: View {
    let page: NotePage
    /// Geist's own line height is 1.3 x size; this brings body lines to 30pt.
    @ScaledMetric(relativeTo: .body) private var bodyLeading: CGFloat = 6.5
    @Environment(\.dynamicTypeSize) private var typeSize
    /// Line width, to know whether a verse reference can fit on one line.
    @State private var width: CGFloat = 0

    private struct Block: Identifiable {
        let id: Int
        var heading: Bool
        var lines: [NoteLine]
    }

    private var blocks: [Block] {
        var out: [Block] = []
        for line in page.lines {
            if !line.isHeading, let last = out.last, !last.heading {
                out[out.count - 1].lines.append(line)
            } else {
                out.append(Block(id: out.count, heading: line.isHeading, lines: [line]))
            }
        }
        return out.compactMap { block in
            var b = block
            b.lines = Array(NotePaging.trimmingBlankEdges(block.lines[...]))
            return b.lines.isEmpty ? nil : b
        }
    }

    var body: some View {
        let blocks = self.blocks
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(blocks.enumerated()), id: \.element.id) { index, block in
                if block.heading {
                    Text(Self.attributed(block.lines, heading: true, width: width, typeSize: typeSize))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.top, index > 0 && !blocks[index - 1].heading ? 22 : 0)
                        // 8pt to the body, plus half the body's line leading.
                        .padding(.bottom, 8 + bodyLeading / 2)
                        .accessibilityAddTraits(.isHeader)
                } else {
                    Text(Self.attributed(block.lines, heading: false, width: width, typeSize: typeSize))
                        .lineSpacing(bodyLeading)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
    }

    /// Whether `text` fits one line of `width` at the reader's text size.
    /// An unknown width (0, before layout) counts as fitting.
    static func fits(_ text: String, bold: Bool, heading: Bool, width: CGFloat,
                     typeSize: DynamicTypeSize) -> Bool {
        guard width > 0 else { return true }
        let face = heading ? "Geist-SemiBold" : bold ? "Geist-Bold" : "Geist-Regular"
        let size: CGFloat = heading ? 29 : 17.5
        guard let base = UIFont(name: face, size: size) else { return true }
        let traits = UITraitCollection(preferredContentSizeCategory: UIContentSizeCategory(typeSize))
        let font = UIFontMetrics(forTextStyle: heading ? .title1 : .body)
            .scaledFont(for: base, compatibleWith: traits)
        return (text as NSString).size(withAttributes: [.font: font]).width <= width - 1
    }

    static func attributed(_ lines: [NoteLine], heading: Bool, width: CGFloat = 0,
                           typeSize: DynamicTypeSize = .large) -> AttributedString {
        var out = AttributedString()
        for (i, line) in lines.enumerated() {
            if i > 0 {
                var newline = AttributedString("\n")
                newline.font = font(NoteRun(text: ""), heading: heading)
                out.append(newline)
            }
            let bold = line.runs.contains(where: \.bold)
            let whole = NotePaging.keepingReferencesWhole(line) {
                fits($0, bold: bold, heading: heading, width: width, typeSize: typeSize)
            }
            for run in whole.runs {
                var piece = AttributedString(run.text)
                piece.font = font(run, heading: heading)
                if let color = run.color {
                    piece.foregroundColor = Color(uiColor: color)
                } else {
                    piece.foregroundColor = heading || run.isReference ? Theme.goldLight : .passageText
                }
                if let highlight = run.highlight { piece.backgroundColor = Color(uiColor: highlight) }
                if run.underline { piece.underlineStyle = .single }
                if run.strikethrough { piece.strikethroughStyle = .single }
                out.append(piece)
            }
        }
        return out
    }

    private static func font(_ run: NoteRun, heading: Bool) -> Font {
        // The heading style itself stands for bold; headings stay upright.
        if heading { return .custom("Geist-SemiBold", size: 29, relativeTo: .title) }
        let face: String
        switch (run.bold, run.italic) {
        case (true, true):   face = "Geist-BoldItalic"
        case (true, false):  face = "Geist-Bold"
        case (false, true):  face = "Geist-Italic"
        case (false, false): face = "Geist-Regular"
        }
        return .custom(face, size: 17.5, relativeTo: .body)
    }
}

/// Attached-verse capsule (leading) and "n of N" (trailing).
struct NoteMetaRow: View {
    let verseTag: String?
    let page: Int
    let pageCount: Int
    /// Page 1 wraps a long tag; later pages keep it to one line.
    let wraps: Bool

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            if let verseTag {
                HStack(spacing: 8) {
                    Image(systemName: "book")
                    Text(NotePaging.keepingReferencesWhole(NoteLine(runs: [NoteRun(text: verseTag)])).text)
                        .lineLimit(wraps ? nil : 1)
                        .truncationMode(.tail)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .font(.interScaled(13, weight: .semibold, relativeTo: .footnote))
                .foregroundColor(Theme.goldLight)
                .padding(.horizontal, 14)
                .padding(.vertical, 6)
                .frame(minHeight: 32)
                .overlay(RoundedRectangle(cornerRadius: 16).stroke(Theme.gold.opacity(0.45), lineWidth: 1))
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Attached verses: \(verseTag)")
            }
            Spacer(minLength: 0)
            if pageCount > 1 {
                Text("\(page) of \(pageCount)")
                    .font(.interScaled(12, weight: .semibold, relativeTo: .caption))
                    .foregroundColor(Color(hex: "#C9BBA0"))
                    .fixedSize()
                    .accessibilityLabel("Page \(page) of \(pageCount)")
            }
        }
        .dynamicTypeSize(...DynamicTypeSize.accessibility1)
    }
}

/// Segmented up to 16 pages, one continuous bar above that.
struct NoteProgressBar: View {
    let page: Int
    let pageCount: Int
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private let rest = Color(hex: "#F5EAD0").opacity(0.18)

    var body: some View {
        Group {
            if pageCount <= 16 {
                HStack(spacing: pageCount <= 8 ? 8 : 4) {
                    ForEach(1...max(pageCount, 1), id: \.self) { i in
                        RoundedRectangle(cornerRadius: 2).fill(i <= page ? Theme.goldLight : rest)
                    }
                }
            } else {
                GeometryReader { geo in
                    ZStack(alignment: .leading) {
                        RoundedRectangle(cornerRadius: 2).fill(rest)
                        RoundedRectangle(cornerRadius: 2).fill(Theme.goldLight)
                            .frame(width: geo.size.width * CGFloat(page) / CGFloat(pageCount))
                    }
                }
            }
        }
        .frame(height: 4)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.25), value: page)
        .accessibilityHidden(true)
    }
}

/// 44pt round toolbar button face.
struct NoteRoundIcon: View {
    let symbol: String
    var solid = false

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: 17, weight: .semibold))
            .foregroundColor(solid ? Theme.ink : Theme.goldLight)
            .frame(width: 44, height: 44)
            .background(Circle().fill(solid ? Theme.gold : Theme.gold.opacity(0.10)))
            .overlay(Circle().stroke(Theme.gold.opacity(solid ? 0 : 0.32), lineWidth: 1))
            .contentShape(Circle())
    }
}
