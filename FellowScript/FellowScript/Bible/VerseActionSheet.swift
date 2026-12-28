// Bible/VerseActionSheet.swift -- task 20261227-verse-action-sheet.
// Long-press on a verse opens this bottom sheet (compact form sheet on iPad) with
// every verse interaction. Also holds the long-press / secondary-click recognizers
// and the modifier that presents the sheet and runs follow-on actions.

import SwiftUI
import UIKit
import UIKit.UIGestureRecognizerSubclass

/// The verse a sheet was opened for. Highlight, reaction and passage state are
/// read live from the view model, never snapshotted here.
struct VerseTarget: Identifiable, Equatable {
    let book: String
    let chapter: Int
    let verse: Int
    let text: String
    var id: String { "\(book)-\(chapter)-\(verse)" }
    var reference: String { "\(book) \(chapter):\(verse)" }
}

/// Tile actions. Friends and Ask AI swap to a sub-page; the rest present something
/// of their own and run after the sheet is gone.
enum VerseSheetAction {
    case selectVerses, friends, askAi, addToNote, share, sendInChat, moreReactions
}

// ── Sheet ─────────────────────────────────────────────────────────────────────

struct VerseActionSheet: View {
    let target: VerseTarget
    @ObservedObject var vm: BibleViewModel
    let reactionsOn: Bool
    let passagesOn: Bool
    let friendsOn: Bool
    let askAvailable: Bool
    let sharingOn: Bool
    let run: HighlightRun?
    var onReact: (String) -> Void
    var onRemoveReaction: () -> Void
    var onColor: (String) -> Void
    var onClear: () -> Void
    var onCopy: () -> Void
    var onAction: (VerseSheetAction) -> Void
    var onClose: () -> Void
    var onHeight: (CGFloat) -> Void

    @Environment(\.dynamicTypeSize) private var typeSize
    @ScaledMetric(relativeTo: .title2) private var emojiTarget: CGFloat = 44
    /// One height for all six tiles, with room for a two-line title.
    @ScaledMetric(relativeTo: .footnote) private var tileHeight: CGFloat = 80

    private var verse: Int { target.verse }
    private var highlight: String? { vm.isHighlighted(verse: verse) }
    private var reaction: String? { reactionsOn ? vm.reaction(verse: verse) : nil }
    private var isNeutral: Bool { highlight?.uppercased() == VerseReactionEmoji.neutralColor }
    private var passage: HighlightRun? { passagesOn && run?.isPassage == true ? run : nil }
    private var large: Bool { typeSize.isAccessibilitySize }

    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                OnboardingInlineCoach(place: .sheet)
                // Read before the coach: Close stays VoiceOver's first stop.
                header.accessibilitySortPriority(1)
                if reactionsOn { emojiRow.verseCoachRing(.emojiRow) }
                if let reaction { removeReactionButton(reaction) }
                if passagesOn { selectRow.verseCoachRing(.selectRow) } else { swatches.verseCoachRing(.swatches) }
                actionGrid
            }
            .padding(.horizontal, 20)
            .padding(.top, 20)
            .padding(.bottom, 12)
            .onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { onHeight($0) }
        }
        .scrollBounceBehavior(.basedOnSize)
    }

    private var header: some View {
        HStack(alignment: .top, spacing: 8) {
            VStack(alignment: .leading, spacing: 4) {
                Text(target.reference)
                    .font(.custom("Geist-Bold", size: 17, relativeTo: .headline))
                    .foregroundColor(Theme.parchment)
                Text(target.text)
                    .font(.custom("Geist-Regular", size: 13, relativeTo: .footnote))
                    .foregroundColor(Theme.textSecondary)
                    .lineLimit(large ? 2 : 1)
                if let passage {
                    Text("In passage \(passage.chapter):\(passage.start)-\(passage.end)")
                        .font(.custom("Geist-Regular", size: 12, relativeTo: .caption))
                        .foregroundColor(Theme.goldLight)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isHeader)

            Button(action: onClose) {
                Image(systemName: "xmark")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundColor(Theme.gold)
                    .frame(width: 30, height: 30)
                    .background(Color.white.opacity(0.06), in: Circle())
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Close")
        }
    }

    // MARK: Reactions

    @ViewBuilder private var emojiRow: some View {
        if large {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: emojiTarget), spacing: 8)], spacing: 8) {
                emojiCells
            }
        } else {
            HStack(spacing: 0) { emojiCells }
        }
    }

    @ViewBuilder private var emojiCells: some View {
        ForEach(VerseReactionEmoji.quick, id: \.self) { emoji in
            let selected = reaction == emoji
            Button { onReact(emoji) } label: {
                Text(emoji)
                    .font(.system(.title2))
                    .frame(width: emojiTarget, height: emojiTarget)
                    .background {
                        if selected {
                            Circle().fill(Theme.gold.opacity(0.22))
                                .overlay(Circle().stroke(Theme.gold, lineWidth: 1.5))
                        }
                    }
                    .frame(maxWidth: .infinity, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(VerseReactionEmoji.name(for: emoji))
            .accessibilityAddTraits(selected ? .isSelected : [])
        }
        Button { onAction(.moreReactions) } label: {
            Image(systemName: "plus")
                .font(.system(.body, weight: .semibold))
                .foregroundColor(Theme.gold)
                .frame(maxWidth: .infinity, minHeight: emojiTarget)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("More reactions")
    }

    private func removeReactionButton(_ emoji: String) -> some View {
        Button(action: onRemoveReaction) {
            Text("Remove reaction \(emoji)")
                .font(.custom("Geist-SemiBold", size: 14, relativeTo: .body))
                .foregroundColor(Theme.goldLight)
                .frame(minHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.vertical, -6)
        .accessibilityLabel("Remove reaction from verse \(verse)")
    }

    // MARK: Highlighting

    private var selectRow: some View {
        Button { onAction(.selectVerses) } label: {
            HStack(spacing: 12) {
                Image(systemName: "checklist")
                    .font(.system(size: 20))
                    .foregroundColor(Theme.gold)
                VStack(alignment: .leading, spacing: 2) {
                    Text(passage != nil ? "Adjust Passage" : "Select Verses")
                        .font(.custom("Geist-SemiBold", size: 15, relativeTo: .body))
                        .foregroundColor(Theme.parchment)
                    Text(passage != nil ? "Recolor, resize or remove" : "Highlight one verse or several")
                        .font(.custom("Geist-Regular", size: 12, relativeTo: .caption))
                        .foregroundColor(Theme.textSecondary)
                }
                .multilineTextAlignment(.leading)
                Spacer(minLength: 0)
                Image(systemName: "chevron.right")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundColor(Theme.gold)
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, minHeight: 56)
            .background(Theme.gold.opacity(0.14), in: RoundedRectangle(cornerRadius: Theme.radiusLG))
            .overlay(RoundedRectangle(cornerRadius: Theme.radiusLG).stroke(Theme.borderGold, lineWidth: 1))
            .contentShape(Rectangle())
        }
        .buttonStyle(VersePressStyle())
        .accessibilityIdentifier(passage != nil ? "Adjust Passage" : "Select Verses")
    }

    /// Passages off: there is no selection mode, so the colors live here.
    private var swatches: some View {
        VStack(spacing: 4) {
            if large {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 44), spacing: 8)], spacing: 8) { swatchCells }
            } else {
                HStack(spacing: 0) { swatchCells }
            }
            if highlight != nil, !(isNeutral && reactionsOn) {
                Button(action: onClear) {
                    Text("Clear highlight")
                        .font(.custom("Geist-SemiBold", size: 14, relativeTo: .body))
                        .foregroundColor(Theme.error)
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Clear highlight from verse \(verse)")
            }
        }
    }

    @ViewBuilder private var swatchCells: some View {
        ForEach(Theme.highlightHex, id: \.self) { hex in
            let current = highlight?.uppercased() == hex.uppercased()
            Button { onColor(hex) } label: {
                ZStack {
                    Circle().fill(Color(hex: hex)).frame(width: 30, height: 30)
                    if current {
                        Image(systemName: "checkmark")
                            .font(.system(size: 14, weight: .heavy))
                            .foregroundColor(Theme.ink)
                    }
                }
                .frame(maxWidth: .infinity, minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(HighlightColor.name(hex))
            .accessibilityAddTraits(current ? .isSelected : [])
        }
    }

    // MARK: Action grid

    private struct Tile: Identifiable {
        let title: String
        let symbol: String
        let label: String
        let action: (() -> Void)
        var id: String { title }
    }

    private var tiles: [Tile] {
        var out = [Tile(title: "Add to Note", symbol: "note.text.badge.plus",
                        label: "Add verse \(verse) to note") { onAction(.addToNote) }]
        if askAvailable {
            out.append(Tile(title: "Ask AI", symbol: "sparkles",
                            label: "Ask AI about verse \(verse)") { onAction(.askAi) })
        }
        if friendsOn {
            out.append(Tile(title: "Friends\u{2019} Highlights", symbol: "person.2",
                            label: "Friends\u{2019} Highlights") { onAction(.friends) })
        }
        out.append(Tile(title: "Copy", symbol: "doc.on.doc", label: "Copy verse \(verse)", action: onCopy))
        out.append(Tile(title: "Share", symbol: "square.and.arrow.up",
                        label: "Share verse \(verse)") { onAction(.share) })
        if sharingOn {
            out.append(Tile(title: "Send in Chat", symbol: "paperplane",
                            label: "Send verse \(verse) in chat") { onAction(.sendInChat) })
        }
        return out
    }

    private var actionGrid: some View {
        let items = tiles
        let columns = large ? 1 : (items.count == 4 ? 2 : 3)
        return LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: columns), spacing: 8) {
            ForEach(items) { tile in
                Button(action: tile.action) {
                    tileLabel(tile)
                        .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: Theme.radiusLG))
                        .overlay(RoundedRectangle(cornerRadius: Theme.radiusLG)
                            .stroke(Theme.borderGoldFaint, lineWidth: 1))
                        .contentShape(Rectangle())
                }
                .buttonStyle(VersePressStyle())
                .verseCoachRing(tile.title == "Ask AI" ? .askTile
                                : tile.title.hasPrefix("Friends") ? .friendsTile : nil)
                .accessibilityLabel(tile.label)
                .accessibilityIdentifier(tile.title)
            }
        }
    }

    @ViewBuilder private func tileLabel(_ tile: Tile) -> some View {
        let icon = Image(systemName: tile.symbol)
            .font(.system(size: 20))
            .foregroundColor(Theme.gold)
        let title = Text(tile.title)
            .font(.custom("Geist-Regular", size: 13, relativeTo: .footnote))
            .foregroundColor(Theme.parchment)
        if large {
            HStack(spacing: 12) {
                icon.frame(minWidth: 32)
                title.multilineTextAlignment(.leading)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 16).padding(.vertical, 8)
            .frame(maxWidth: .infinity, minHeight: 52)
        } else {
            VStack(spacing: 6) {
                icon.frame(height: 24)
                title.multilineTextAlignment(.center).lineLimit(2)
            }
            .padding(.horizontal, 4).padding(.vertical, 8)
            .frame(maxWidth: .infinity, minHeight: tileHeight)
        }
    }
}

private struct VersePressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.opacity(configuration.isPressed ? 0.7 : 1)
    }
}

// ── Long-press and secondary click ────────────────────────────────────────────

/// UIKit's long-press coexists with scrolling: movement over 10pt fails it and
/// the scroll view wins. It also reports an early "pressing" state for feedback,
/// and it recognizes at the threshold, not on release.
final class VerseLongPressRecognizer: UILongPressGestureRecognizer {
    var onPressing: ((Bool) -> Void)?
    private var feedback: DispatchWorkItem?
    private var origin: CGPoint = .zero

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        super.touchesBegan(touches, with: event)
        origin = location(in: nil)
        let item = DispatchWorkItem { [weak self] in self?.onPressing?(true) }
        feedback?.cancel()
        feedback = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12, execute: item)
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) {
        super.touchesMoved(touches, with: event)
        let p = location(in: nil)
        if state == .possible, hypot(p.x - origin.x, p.y - origin.y) > allowableMovement { endFeedback() }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
        super.touchesEnded(touches, with: event)
        endFeedback()
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) {
        super.touchesCancelled(touches, with: event)
        endFeedback()
    }

    override func reset() {
        super.reset()
        endFeedback()
    }

    private func endFeedback() {
        feedback?.cancel()
        feedback = nil
        onPressing?(false)
    }
}

struct VerseLongPressGesture: UIGestureRecognizerRepresentable {
    var isEnabled: Bool
    var onPressing: (Bool) -> Void
    var onOpen: () -> Void

    func makeUIGestureRecognizer(context: Context) -> VerseLongPressRecognizer {
        let r = VerseLongPressRecognizer()
        r.minimumPressDuration = 0.45
        r.allowableMovement = 10
        r.onPressing = onPressing
        r.isEnabled = isEnabled
        return r
    }

    func updateUIGestureRecognizer(_ r: VerseLongPressRecognizer, context: Context) {
        r.onPressing = onPressing
        r.isEnabled = isEnabled
    }

    func handleUIGestureRecognizerAction(_ r: VerseLongPressRecognizer, context: Context) {
        if r.state == .began { onOpen() }
    }
}

/// Trackpad or mouse secondary click, which the system context menu used to allow.
struct VerseSecondaryClickGesture: UIGestureRecognizerRepresentable {
    var isEnabled: Bool
    var onOpen: () -> Void

    func makeUIGestureRecognizer(context: Context) -> UITapGestureRecognizer {
        let r = UITapGestureRecognizer()
        r.buttonMaskRequired = .secondary
        r.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.indirectPointer.rawValue)]
        r.isEnabled = isEnabled
        return r
    }

    func updateUIGestureRecognizer(_ r: UITapGestureRecognizer, context: Context) { r.isEnabled = isEnabled }

    func handleUIGestureRecognizerAction(_ r: UITapGestureRecognizer, context: Context) {
        if r.state == .ended { onOpen() }
    }
}

// ── Reader glue ───────────────────────────────────────────────────────────────

extension BibleReaderView {

    /// Opens the sheet for a verse. An open friends sheet closes first: the two
    /// are never stacked.
    func openVerseSheet(verse: Int, text: String, page: VerseSheetPage = .actions) {
        guard selection == nil, verseSheet == nil else { return }
        pressedVerse = nil
        verseSheetPage = page
        verseSheetExpanded = false
        verseAskVM = page == .ask ? makeVerseAskViewModel(verse: verse, text: text) : nil
        let target = VerseTarget(book: vm.curBook, chapter: vm.curChapter, verse: verse, text: text)
        pendingVerseAction = nil
        if !embedded && friends.sheetPresented {
            verseAfterFriends = target
            friends.sheetPresented = false
        } else {
            verseSheet = target
        }
    }

    func presentVerseAfterFriends() {
        guard let target = verseAfterFriends else { return }
        verseAfterFriends = nil
        if target.book == vm.curBook && target.chapter == vm.curChapter { verseSheet = target }
    }

    func dropVerseSheet() {
        verseSheet = nil
        pendingVerseAction = nil
        verseAfterFriends = nil
        pressedVerse = nil
        verseAskVM?.cancel()
    }

    // MARK: Sub-pages

    func showFriendsPage(verse: Int) {
        friends.focus = FriendVerseFocus(verse: verse)
        friends.tab = .verse
        friendsDetent = .medium
        verseSheetPage = .friends
        if !embedded { scrollToTopVerse = verse }
    }

    func showAskPage(_ target: VerseTarget) {
        // Kept while the sheet is open, so Back then Ask AI shows the same answer.
        if verseAskVM == nil { verseAskVM = makeVerseAskViewModel(verse: target.verse, text: target.text) }
        if verseAskVM != nil { verseSheetPage = .ask }
    }

    /// Back from a sub-page (the only caller).
    func showVerseActions() {
        if verseSheetPage != .actions { OnboardingEngine.shared.report(.verseSubPageReturned) }
        if verseSheetPage == .friends { friends.focus = nil }
        verseAskVM?.stopInFlight()
        verseSheetPage = .actions
    }

    /// What the walkthrough's verse cards should treat as up. A pending action
    /// that opens something else counts, so the reader card does not flash.
    var versePresentation: VersePresentation {
        if selection != nil || pendingVerseAction?.0 == .selectVerses { return .selection }
        if verseSheet != nil {
            switch verseSheetPage {
            case .actions: return .sheet
            case .friends: return friendsOn ? .friendsPage : .sheet
            case .ask:     return .askPage
            }
        }
        if moreReactionsVerse != nil || pendingVerseAction?.0 == .moreReactions { return .sheet }
        return .closed
    }

    var verseTargetInPassage: Bool {
        guard passagesOn, let target = verseSheet else { return false }
        return chapterRuns()[target.verse]?.isPassage == true
    }

    /// The sheet is gone: end the conversation and drop the friends outline.
    private func endVerseSheetPages() {
        verseAskVM?.cancel()
        verseAskVM = nil
        if verseSheetPage == .friends && !friends.sheetPresented { friends.focus = nil }
        verseSheetPage = .actions
    }

    /// Phone only: brings the target verse to the top if the sheet would cover it.
    func revealVerseAboveSheet() {
        guard !embedded, let target = verseSheet,
              let frame = verseFrames.frame(verse: target.verse),
              let windowHeight = verseFrames.windowHeight(verse: target.verse),
              UIDevice.current.userInterfaceIdiom == .phone else { return }
        if frame.maxY > windowHeight - verseSheetHeight - 40 { scrollToTopVerse = target.verse }
    }

    /// Stores the action and closes the sheet; `onDismiss` runs it, so nothing is
    /// presented on top of a sheet that is still going away.
    private func finishVerseSheet(_ action: VerseSheetAction?, _ target: VerseTarget) {
        pendingVerseAction = action.map { ($0, target) }
        verseSheet = nil
    }

    func runPendingVerseAction() {
        endVerseSheetPages()
        guard let (action, target) = pendingVerseAction else { return }
        pendingVerseAction = nil
        guard target.book == vm.curBook, target.chapter == vm.curChapter else { return }
        switch action {
        case .selectVerses:  beginSelection(verse: target.verse)
        case .friends, .askAi: break   // sub-pages, handled without dismissing
        case .addToNote:     addVerseToNote(verse: target.verse, text: target.text)
        case .share:         shareVerse(verse: target.verse, text: target.text)
        case .sendInChat:    sendVerseInChat(verse: target.verse, text: target.text)
        case .moreReactions: moreReactionsVerse = target.verse
        }
    }

    func verseActionSheet(_ target: VerseTarget) -> some View {
        let userId = appState.currentUser?.user_id ?? ""
        return VerseActionSheet(
            target: target,
            vm: vm,
            reactionsOn: reactionsOn,
            passagesOn: passagesOn,
            friendsOn: friendsOn,
            askAvailable: verseAskAvailable,
            sharingOn: appState.capabilities.sharedObjectsEnabled,
            run: chapterRuns()[target.verse],
            onReact: { emoji in
                react(verse: target.verse, emoji: emoji)
                finishVerseSheet(nil, target)
            },
            onRemoveReaction: {
                vm.persistRemoveReaction(verse: target.verse, userId: userId)
                finishVerseSheet(nil, target)
            },
            onColor: { hex in
                vm.persistHighlight(verse: target.verse, color: hex, userId: userId)
                finishVerseSheet(nil, target)
            },
            onClear: {
                vm.persistClearHighlight(verse: target.verse, userId: userId)
                finishVerseSheet(nil, target)
            },
            onCopy: {
                copyVerse(text: target.text)
                finishVerseSheet(nil, target)
            },
            onAction: { action in
                switch action {
                case .friends: showFriendsPage(verse: target.verse)
                case .askAi:   showAskPage(target)
                default:       finishVerseSheet(action, target)
                }
            },
            onClose: { finishVerseSheet(nil, target) },
            onHeight: { verseSheetHeight = $0 })
    }
}

/// The sheet and its lifecycle. A separate modifier keeps the reader body within
/// the type-checker's budget.
struct VerseActionSheetModifier: ViewModifier {
    let reader: BibleReaderView
    @ObservedObject var vm: BibleViewModel

    func body(content: Content) -> some View {
        content
            .sheet(item: reader.$verseSheet, onDismiss: { reader.runPendingVerseAction() }) { target in
                VerseSheetHost(reader: reader, target: target, page: reader.$verseSheetPage,
                               expanded: reader.$verseSheetExpanded, friendsDetent: reader.$friendsDetent)
                    .onAppear {
                        OnboardingEngine.shared.report(.verseSheetOpened)
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { reader.revealVerseAboveSheet() }
                    }
            }
            .onReceive(OnboardingEngine.shared.verseMenuClose) { _ in
                reader.dropVerseSheet()
                reader.cancelSelection()
            }
            .onChange(of: vm.curChapter) { _, _ in reader.dropVerseSheet() }
            .onChange(of: vm.curBook) { _, _ in reader.dropVerseSheet() }
            .onChange(of: reader.versePresentation, initial: true) { _, p in
                OnboardingEngine.shared.updateVersePresentation(p, inPassage: reader.verseTargetInPassage)
            }
            .onDisappear {
                reader.dropVerseSheet()
                OnboardingEngine.shared.updateVersePresentation(.closed, inPassage: false)
            }
    }
}
