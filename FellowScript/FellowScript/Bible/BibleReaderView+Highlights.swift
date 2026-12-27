// Bible/BibleReaderView+Highlights.swift -- task 20261227-joined-highlights-fellowship.
// Friends' counts and sheet, verse selection, and passage rows in the reader.

import SwiftUI

/// Everything a verse row needs to draw passages, selection and outlines.
struct VerseRowDecoration: Equatable {
    var inPassage = false
    var joinsPrevious = false
    var joinsNext = false
    /// Gap between two highlighted runs that must not look joined.
    var insetTop = false
    var insetBottom = false
    var outline = false
    var outlineTop = false
    var outlineBottom = false
    var selecting = false
}

extension BibleReaderView {

    var friendsOn: Bool { appState.capabilities.friendHighlightsEnabled }
    var passagesOn: Bool { appState.capabilities.highlightPassagesEnabled }
    private var userId: String { appState.currentUser?.user_id ?? "" }

    /// Highlighted verse -> its run (passages only when the flag is on).
    func chapterRuns() -> [Int: HighlightRun] {
        let prefix = "\(vm.curBook)-\(vm.curChapter)-"
        var out: [Int: HighlightRun] = [:]
        for run in HighlightRun.derive(colors: vm.highlights.filter { $0.key.hasPrefix(prefix) },
                                       passages: passagesOn ? vm.passageIds : [:]) {
            for v in run.verses { out[v] = run }
        }
        return out
    }

    private var outlinedRange: ClosedRange<Int>? {
        if let selection { return selection.range }
        guard friendsOn, let focus = friends.focus else { return nil }
        let active = embedded ? friends.tab == .verse : friends.sheetPresented && friends.tab != .hidden
        return active ? (focus.run ?? focus.verse...focus.verse) : nil
    }

    func decoration(for verse: Int, runs: [Int: HighlightRun]) -> VerseRowDecoration {
        var d = VerseRowDecoration()
        d.selecting = selection != nil
        if passagesOn, let run = runs[verse] {
            d.inPassage = run.isPassage
            d.joinsPrevious = run.start < verse
            d.joinsNext = run.end > verse
            d.insetTop = !d.joinsPrevious && runs[verse - 1] != nil
            d.insetBottom = !d.joinsNext && runs[verse + 1] != nil
        }
        if let range = outlinedRange, range.contains(verse) {
            d.outline = true
            d.outlineTop = verse == range.lowerBound
            d.outlineBottom = verse == range.upperBound
        }
        return d
    }

    var badgeCounts: [Int: Int] {
        friendsOn && showFriendCounts && selection == nil ? friends.counts : [:]
    }

    // MARK: Friends

    func openFriends(verse: Int) {
        friends.focus = FriendVerseFocus(verse: verse)
        friends.tab = .verse
        if embedded {
            appState.pendingHighlightsPanel += 1
        } else {
            friendsDetent = .medium
            friends.sheetPresented = true
            scrollToTopVerse = verse
        }
    }

    func reloadFriends() async {
        guard friendsOn else { return }
        await friends.load(service: appState.service, userId: userId, book: vm.curBook, chapter: vm.curChapter)
    }

    // MARK: Selection

    func beginSelection(verse: Int) {
        if let run = chapterRuns()[verse], run.isPassage {
            selection = VerseSelection(anchor: run.start, upper: run.end, adjusting: true)
        } else {
            selection = VerseSelection(anchor: verse)
        }
        friends.sheetPresented = false
        announceSelection()
    }

    func tapWhileSelecting(_ verse: Int) {
        guard let current = selection else { return }
        selection = current.tapping(verse)
        if (selection?.count ?? 0) > 1 { selectionHintSeen = true }
        announceSelection()
    }

    func extendSelection(to verse: Int) {
        guard var s = selection else { return }
        s.lower = min(s.anchor, verse)
        s.upper = max(s.anchor, verse)
        selection = s
        announceSelection()
    }

    func cancelSelection() {
        if selection != nil { selectionHintSeen = true }
        selection = nil
    }

    private func reference(_ range: ClosedRange<Int>) -> String {
        HighlightRun.label(book: vm.curBook, chapter: vm.curChapter, start: range.lowerBound, end: range.upperBound)
    }

    private func announceSelection() {
        guard let s = selection else { return }
        AccessibilityNotification.Announcement("Selected \(reference(s.range))").post()
    }

    @ViewBuilder var selectionBar: some View {
        if let s = selection {
            let colors = s.range.map { vm.isHighlighted(verse: $0) }
            let single = Set(colors).count == 1 ? colors.first ?? nil : nil
            VerseSelectionBar(
                reference: reference(s.range),
                count: s.count,
                showHint: !selectionHintSeen && s.count == 1,
                currentColor: single,
                canRemove: colors.contains { $0 != nil },
                onCancel: { cancelSelection() },
                onColor: { hex in
                    vm.persistPassage(s.range, color: hex, userId: userId)
                    cancelSelection()
                },
                onRemove: {
                    // One verse needs no confirmation.
                    if s.count == 1 {
                        vm.persistClearHighlight(verse: s.lower, userId: userId)
                        cancelSelection()
                    } else {
                        removalRange = s.range
                    }
                })
        }
    }

    var removalTitle: String {
        "Remove highlight from \(removalRange.map(reference) ?? "")?"
    }

    func confirmRemoval(_ range: ClosedRange<Int>) {
        vm.persistRemoveRange(range, userId: userId)
        cancelSelection()
    }

    // MARK: Context menu

    @ViewBuilder
    func passageMenu(run: HighlightRun) -> some View {
        Menu("Passage \(run.label)") {
            ForEach(Theme.highlightHex, id: \.self) { hex in
                Button { vm.persistPassage(run.verses, color: hex, userId: userId) } label: {
                    Label(HighlightColor.name(hex), systemImage: "circle.fill")
                }
            }
            Divider()
            Button("Adjust Passage", systemImage: "checklist") { beginSelection(verse: run.start) }
            Button("Remove Passage", role: .destructive) { removalRange = run.verses }
        }
    }
}

/// Friends loading, the iPhone sheet and selection lifecycle. A separate modifier
/// keeps the reader body within the type-checker's budget.
struct ReaderHighlightsModifier: ViewModifier {
    let reader: BibleReaderView
    @ObservedObject var vm: BibleViewModel
    @ObservedObject var friends: FriendHighlightsModel
    @ObservedObject var appState: AppState

    func body(content: Content) -> some View {
        content
            .task(id: "\(vm.curBook)-\(vm.curChapter)|\(appState.capabilities.friendHighlightsEnabled)") {
                await reader.reloadFriends()
            }
            .onChange(of: vm.curChapter) { _, _ in reader.cancelSelection() }
            .onChange(of: vm.curBook) { _, _ in reader.cancelSelection() }
            .onChange(of: reader.selection != nil) { _, active in appState.verseSelectionActive = active }
            .onDisappear {
                reader.cancelSelection()
                appState.verseSelectionActive = false
            }
            .onChange(of: friends.adjustRequest) { _, range in
                guard let range else { return }
                friends.adjustRequest = nil
                reader.selection = VerseSelection(anchor: range.lowerBound, upper: range.upperBound, adjusting: true)
            }
            .sheet(isPresented: Binding(
                get: { !reader.embedded && friends.sheetPresented },
                set: { friends.sheetPresented = $0 }
            ), onDismiss: { friends.focus = nil }) {
                FriendHighlightsSheet(bibleVM: vm, friends: friends, detent: reader.$friendsDetent,
                                      scrollToVerse: { reader.scrollToTopVerse = $0 })
                    .environmentObject(appState)
                    .presentationDetents([.medium, .large], selection: reader.$friendsDetent)
                    .presentationBackgroundInteraction(.enabled(upThrough: .medium))
                    .presentationDragIndicator(.visible)
            }
            .alert(reader.removalTitle, isPresented: Binding(
                get: { reader.removalRange != nil }, set: { if !$0 { reader.removalRange = nil } }
            ), presenting: reader.removalRange) { range in
                Button("Remove", role: .destructive) { reader.confirmRemoval(range) }
                Button("Cancel", role: .cancel) {}
            } message: { range in
                if vm.hasReaction(in: range) { Text("Reactions on these verses are removed too.") }
            }
    }
}
