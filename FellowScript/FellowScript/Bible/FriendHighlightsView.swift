// Bible/FriendHighlightsView.swift -- task 20261227-joined-highlights-fellowship.
// Design D2 (Fellowship panel): This verse / Chapter / Hidden. The iPhone sheet
// the verse action sheet's Friends page and the iPad Highlights panel host the
// same content.

import SwiftUI

private enum FellowshipStyle {
    static func semibold(_ s: CGFloat) -> Font { .custom("Geist-SemiBold", size: s, relativeTo: .body) }
    static func regular(_ s: CGFloat) -> Font { .custom("Geist-Regular", size: s, relativeTo: .footnote) }
    static func bold(_ s: CGFloat) -> Font { .custom("Geist-Bold", size: s, relativeTo: .title3) }
}

/// "Send in chat" for one person's run; longer than the server cap sends the verse.
@MainActor
func friendShareDraft(run: HighlightRun, verse: Int, bibleVM: BibleViewModel) -> ChatShareDraft? {
    let range = run.verses.count <= SharedPayload.maxSharedVerses ? run.verses : verse...verse
    let texts = range.compactMap { n in bibleVM.verses.first(where: { $0.num == n })?.text }
    guard texts.count == range.count else { return nil }
    let text = texts.joined(separator: " ")
    let payload: SharedPayload = range.count == 1
        ? .verse(book: run.book, chapter: run.chapter, verse: range.lowerBound, text: text)
        : .passage(book: run.book, chapter: run.chapter, verse: range.lowerBound, verseEnd: range.upperBound, text: text)
    return ChatShareDraft(payload: payload)
}

// MARK: - Tabs

struct FriendPanelTabs: View {
    @Binding var tab: FriendPanelTab
    var body: some View {
        HStack(spacing: 0) {
            ForEach(FriendPanelTab.allCases) { t in
                let active = tab == t
                Button { tab = t } label: {
                    Text(t.rawValue)
                        .font(FellowshipStyle.semibold(13))
                        .lineLimit(1).minimumScaleFactor(0.7)
                        .foregroundColor(active ? Color(hex: "#24170A") : Theme.textSecondary)
                        .frame(maxWidth: .infinity, minHeight: 36)
                        .background { if active { Capsule().fill(Theme.goldGradient) } }
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(active ? .isSelected : [])
            }
        }
        .padding(.horizontal, 4)
        .background(Capsule().fill(Color(hex: "#9A9A9A").opacity(0.10)))
        .overlay(Capsule().stroke(Theme.borderGray, lineWidth: 1))
    }
}

// MARK: - Content

struct FriendHighlightsContent: View {
    @ObservedObject var bibleVM: BibleViewModel
    @ObservedObject var friends: FriendHighlightsModel
    @EnvironmentObject private var appState: AppState
    @AppStorage("fs_show_friend_counts") private var showCounts = true
    /// iPad panel: extra "All my highlights" row on the Chapter tab.
    var onShowAllMine: (() -> Void)? = nil
    /// Sheet only: a card tap drops to the medium detent; Adjust closes the sheet.
    var onCardFocus: (() -> Void)? = nil
    /// Chapter row tapped.
    var onOpenVerse: (Int) -> Void

    @State private var chatShare: ChatShareDraft? = nil
    @State private var removal: ClosedRange<Int>? = nil
    /// The off-sharing card stays until the next open after switching on.
    @State private var showOffCard = false

    private var userId: String { appState.currentUser?.user_id ?? "" }
    private var book: String { bibleVM.curBook }
    private var chapter: Int { bibleVM.curChapter }
    private var grouped: Bool { appState.capabilities.highlightPassagesEnabled }
    private var sharing: HighlightSharingModel { appState.highlightSharing }

    private var myRuns: [HighlightRun] {
        let prefix = "\(book)-\(chapter)-"
        return HighlightRun.derive(colors: bibleVM.highlights.filter { $0.key.hasPrefix(prefix) },
                                   passages: grouped ? bibleVM.passageIds : [:])
    }

    var body: some View {
        VStack(spacing: 8) {
            FriendPanelTabs(tab: $friends.tab)
            switch friends.tab {
            case .verse:   verseTab
            case .chapter: chapterTab
            case .hidden:  hiddenTab
            }
            if friends.tab != .hidden {
                OffSharingCard(model: sharing, show: $showOffCard)
                countsToggle
            }
        }
        .task(id: userId) {
            await sharing.load(service: appState.service, userId: userId)
            showOffCard = sharing.share == false
        }
        .chatShareSheet(item: $chatShare)
        .alert("Remove highlight from \(removalLabel)?", isPresented: Binding(
            get: { removal != nil }, set: { if !$0 { removal = nil } }
        ), presenting: removal) { range in
            Button("Remove", role: .destructive) {
                bibleVM.persistRemoveRange(range, userId: userId)
            }
            Button("Cancel", role: .cancel) {}
        } message: { range in
            if bibleVM.hasReaction(in: range) { Text("Reactions on these verses are removed too.") }
        }
    }

    private var removalLabel: String {
        removal.map { HighlightRun.label(book: book, chapter: chapter, start: $0.lowerBound, end: $0.upperBound) } ?? ""
    }

    private var countsToggle: some View {
        Toggle(isOn: $showCounts) {
            Text("Show friends\u{2019} counts in the text")
                .font(FellowshipStyle.semibold(14))
                .foregroundColor(Theme.parchment)
        }
        .tint(Theme.gold)
        .padding(.leading, 18).padding(.trailing, 12)
        .frame(minHeight: 56)
        .background(Capsule().fill(Theme.gold.opacity(0.07)))
        .overlay(Capsule().stroke(Theme.borderGold, lineWidth: 1))
        .padding(.top, 4)
        .accessibilityIdentifier("showFriendCountsToggle")
    }

    // MARK: Loading / error

    @ViewBuilder private var loadStatus: some View {
        switch friends.state {
        case .loading, .idle:
            ProgressView().tint(Theme.gold).frame(maxWidth: .infinity).padding(.vertical, 12)
        case .failed:
            VStack(spacing: 4) {
                Text("Couldn't load friends' highlights.")
                    .font(FellowshipStyle.regular(13)).foregroundColor(Theme.error)
                Button("Try again") {
                    Task { await friends.load(service: appState.service, userId: userId, book: book, chapter: chapter) }
                }
                .font(FellowshipStyle.semibold(13)).foregroundColor(Theme.goldLight)
                .frame(minHeight: 44)
            }
            .frame(maxWidth: .infinity)
        case .loaded:
            EmptyView()
        }
    }

    private func emptyText(_ title: String, _ detail: String? = nil) -> some View {
        VStack(spacing: 4) {
            Text(title).font(FellowshipStyle.semibold(14)).foregroundColor(Theme.textSecondary)
            if let detail {
                Text(detail).font(FellowshipStyle.regular(13)).foregroundColor(Theme.textSecondary)
            }
        }
        .multilineTextAlignment(.center)
        .frame(maxWidth: .infinity)
        .padding(.vertical, 20).padding(.horizontal, 12)
    }

    // MARK: This verse

    @ViewBuilder private var verseTab: some View {
        if let verse = friends.focus?.verse {
            let mine = myRuns.first { $0.verses.contains(verse) }
            let others = friends.visibleFriends
                .compactMap { f -> (FSFriendHighlights, FSFriendHighlightVerse)? in
                    f.highlights.first { $0.verse == verse }.map { (f, $0) }
                }
                .sorted { ($0.1.timestamp ?? "") > ($1.1.timestamp ?? "") }
            if let mine { myCard(run: mine, verse: verse) }
            ForEach(others, id: \.0.user_id) { friend, h in friendCard(friend, h, verse: verse) }
            loadStatus
            if friends.state == .loaded, others.isEmpty {
                emptyText("No friends have highlighted this verse.")
            }
        } else {
            emptyText("Tap a count beside a verse to see who highlighted it.")
        }
    }

    private func subtitle(color: String, run: HighlightRun, day: String?) -> some View {
        HStack(spacing: 6) {
            if color.uppercased() != VerseReactionEmoji.neutralColor {
                Circle().fill(Color(hex: color)).frame(width: 9, height: 9).accessibilityHidden(true)
            }
            // The range never truncates; the date goes first.
            HStack(spacing: 3) {
                Text(([HighlightColor.name(color)] + (run.isPassage ? ["\(run.chapter):\(run.start)-\(run.end)"] : []))
                    .joined(separator: " \u{00B7} "))
                    .fixedSize()
                if let day {
                    Text("\u{00B7} \(day)").lineLimit(1).truncationMode(.tail)
                }
            }
        }
        .font(FellowshipStyle.regular(12))
        .foregroundColor(Theme.textSecondary)
    }

    private func card<C: View>(@ViewBuilder _ content: () -> C) -> some View {
        content()
            .padding(.horizontal, 12).padding(.vertical, 10)
            .frame(maxWidth: .infinity, minHeight: 62, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(Color(hex: "#9A9A9A").opacity(0.14)))
            .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(Theme.borderGray, lineWidth: 1))
    }

    private func nameLine(_ name: String, emoji: String?) -> some View {
        HStack(spacing: 4) {
            Text(name).font(FellowshipStyle.semibold(15)).foregroundColor(Theme.parchment).lineLimit(1)
            if let emoji, !emoji.isEmpty {
                Text(emoji).font(.system(size: 14))
                    .accessibilityLabel("reacted with \(VerseReactionEmoji.name(for: emoji))")
            }
        }
    }

    private func myCard(run: HighlightRun, verse: Int) -> some View {
        card {
            HStack(spacing: 12) {
                AvatarView(initial: String(appState.currentUser?.username.prefix(1) ?? "Y").uppercased(),
                           photoURL: appState.currentUser?.profile_photo_url, diameter: 36,
                           fillColor: Theme.gold, textColor: Theme.ink)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    nameLine("You", emoji: bibleVM.reactions["\(book)-\(chapter)-\(verse)"])
                    subtitle(color: run.color, run: run, day: sharing.share == false ? "Only you" : nil)
                }
                Spacer(minLength: 0)
                Menu { myActions(run: run, verse: verse) } label: {
                    Image(systemName: "ellipsis")
                        .foregroundColor(Theme.goldLight)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel("Your highlight options")
            }
        }
    }

    @ViewBuilder private func myActions(run: HighlightRun, verse: Int) -> some View {
        if run.isPassage && grouped {
            Menu("Change color") {
                Menu("This verse") {
                    swatches { bibleVM.persistHighlight(verse: verse, color: $0, userId: userId) }
                }
                Menu("Whole passage") {
                    swatches { bibleVM.persistPassage(run.verses, color: $0, userId: userId) }
                }
            }
            Button("Remove this verse", role: .destructive) {
                bibleVM.persistClearHighlight(verse: verse, userId: userId)
            }
            Button("Remove passage", role: .destructive) { removal = run.verses }
            Button("Adjust Passage") {
                friends.sheetPresented = false
                friends.adjustRequest = run.verses
            }
        } else {
            Menu("Change color") {
                swatches { bibleVM.persistHighlight(verse: verse, color: $0, userId: userId) }
            }
            Button("Remove highlight", role: .destructive) {
                bibleVM.persistClearHighlight(verse: verse, userId: userId)
            }
        }
    }

    private func swatches(_ pick: @escaping (String) -> Void) -> some View {
        ForEach(Theme.highlightHex, id: \.self) { hex in
            Button { pick(hex) } label: { Label(HighlightColor.name(hex), systemImage: "circle.fill") }
        }
    }

    private func friendCard(_ friend: FSFriendHighlights, _ h: FSFriendHighlightVerse, verse: Int) -> some View {
        let run = FriendHighlightsModel.runs(of: friend, book: book, chapter: chapter, grouped: grouped)
            .first { $0.verses.contains(verse) }
            ?? HighlightRun(book: book, chapter: chapter, start: verse, end: verse, color: h.color, passageId: nil)
        let day = FriendHighlightsModel.dayLabel(h.timestamp)
        return card {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 12) {
                    friendIdentity(friend, h, run: run, day: day, verse: verse)
                    Spacer(minLength: 0)
                    sendButton(run: run, verse: verse)
                }
                HStack(spacing: 12) {
                    friendIdentity(friend, h, run: run, day: nil, verse: verse)
                    Spacer(minLength: 0)
                    sendButton(run: run, verse: verse)
                }
                VStack(alignment: .leading, spacing: 6) {
                    friendIdentity(friend, h, run: run, day: day, verse: verse)
                    sendButton(run: run, verse: verse)
                }
            }
        }
        .contextMenu { Button("Hide \(friend.username)\u{2019}s highlights") { friends.hide(friend) } }
        .accessibilityAction(named: "Hide \(friend.username)\u{2019}s highlights") { friends.hide(friend) }
    }

    private func friendIdentity(_ friend: FSFriendHighlights, _ h: FSFriendHighlightVerse,
                                run: HighlightRun, day: String?, verse: Int) -> some View {
        Button {
            if friends.focus?.friendId == friend.user_id {
                friends.focus = FriendVerseFocus(verse: verse)
            } else {
                friends.focus = FriendVerseFocus(verse: verse, run: run.verses, friendId: friend.user_id)
                onCardFocus?()
            }
        } label: {
            HStack(spacing: 12) {
                AvatarView(initial: String(friend.username.prefix(1)).uppercased(),
                           photoURL: friend.profile_photo_url, diameter: 36)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    nameLine(friend.username, emoji: h.emoji)
                    subtitle(color: h.color, run: run, day: day)
                }
            }
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityHint("Outlines these verses in the reader")
    }

    @ViewBuilder private func sendButton(run: HighlightRun, verse: Int) -> some View {
        if appState.capabilities.sharedObjectsEnabled {
            let tooLong = run.verses.count > SharedPayload.maxSharedVerses
            Button { chatShare = friendShareDraft(run: run, verse: verse, bibleVM: bibleVM) } label: {
                Label(tooLong ? "Send this verse" : "Send in chat", systemImage: "paperplane")
                    .font(FellowshipStyle.semibold(12))
                    .foregroundColor(Theme.goldLight)
                    .fixedSize()
                    .padding(.horizontal, 12).frame(minHeight: 32)
                    .background(Capsule().fill(Theme.gold.opacity(0.12)))
                    .overlay(Capsule().stroke(Theme.borderGold, lineWidth: 1))
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
    }

    // MARK: Chapter

    struct ChapterRow: Identifiable {
        let id: String
        let run: HighlightRun
        let name: String
        let friend: FSFriendHighlights?
        let emojis: [String]
    }

    private var chapterRows: [ChapterRow] { Self.chapterRows(bibleVM: bibleVM, friends: friends, grouped: grouped) }

    /// One row per person per run: by first verse, then you, then name.
    static func chapterRows(bibleVM: BibleViewModel, friends: FriendHighlightsModel, grouped: Bool) -> [ChapterRow] {
        let book = bibleVM.curBook, chapter = bibleVM.curChapter
        let prefix = "\(book)-\(chapter)-"
        var rows = HighlightRun.derive(colors: bibleVM.highlights.filter { $0.key.hasPrefix(prefix) },
                                       passages: grouped ? bibleVM.passageIds : [:]).map { run in
            ChapterRow(id: "me|\(run.id)", run: run, name: "You", friend: nil,
                       emojis: run.keys.compactMap { bibleVM.reactions[$0] })
        }
        for f in friends.visibleFriends {
            for run in FriendHighlightsModel.runs(of: f, book: book, chapter: chapter, grouped: grouped) {
                rows.append(ChapterRow(
                    id: "\(f.user_id)|\(run.id)", run: run, name: f.username, friend: f,
                    emojis: f.highlights.filter { run.verses.contains($0.verse) }
                        .sorted { $0.verse < $1.verse }.compactMap(\.emoji)))
            }
        }
        return rows.sorted {
            if $0.run.start != $1.run.start { return $0.run.start < $1.run.start }
            if ($0.friend == nil) != ($1.friend == nil) { return $0.friend == nil }
            return $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
        }
    }

    @ViewBuilder private var chapterTab: some View {
        let rows = chapterRows
        loadStatus
        ForEach(rows) { row in chapterRow(row) }
        if friends.state == .loaded, rows.isEmpty {
            emptyText("No highlights in this chapter yet.", "Long-press a verse to highlight it.")
        }
        if let onShowAllMine {
            Button(action: onShowAllMine) {
                HStack {
                    Text("All my highlights").font(FellowshipStyle.semibold(14))
                    Spacer()
                    Image(systemName: "chevron.right").font(.caption)
                }
                .foregroundColor(Theme.goldLight)
                .padding(.horizontal, 14).frame(minHeight: 48)
                .background(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(Theme.borderGoldDim, lineWidth: 1))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
    }

    private func chapterRow(_ row: ChapterRow) -> some View {
        Button { onOpenVerse(row.run.start) } label: {
            HStack(spacing: 10) {
                if row.run.color.uppercased() != VerseReactionEmoji.neutralColor || row.emojis.isEmpty {
                    Circle().fill(Color(hex: row.run.color)).frame(width: 9, height: 9).accessibilityHidden(true)
                }
                Text(row.run.label).font(.verseRef(Theme.fontBody)).foregroundColor(Theme.goldLight)
                if let first = row.emojis.first {
                    Text(first).font(.system(size: 14))
                    if row.emojis.count > 1 {
                        Text("+\(row.emojis.count - 1)").font(FellowshipStyle.regular(11)).foregroundColor(Theme.textSecondary)
                    }
                }
                Spacer(minLength: 8)
                Text(row.name).font(FellowshipStyle.regular(12)).foregroundColor(Theme.gold).lineLimit(1)
            }
            .padding(.horizontal, 14).frame(minHeight: 48)
            .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Theme.cardGlassGray))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .contextMenu {
            if let f = row.friend { Button("Hide \(f.username)\u{2019}s highlights") { friends.hide(f) } }
        }
        .accessibilityLabel("\(row.run.spokenLabel), \(HighlightColor.name(row.run.color)), \(row.name)")
        .accessibilityActions {
            if let f = row.friend { Button("Hide \(f.username)\u{2019}s highlights") { friends.hide(f) } }
        }
    }

    // MARK: Hidden

    @ViewBuilder private var hiddenTab: some View {
        if friends.hidden.isEmpty {
            emptyText("No hidden friends", "Touch and hold a friend to hide their highlights from this device.")
        } else {
            ForEach(friends.hidden) { h in
                card {
                    HStack(spacing: 12) {
                        AvatarView(initial: String(h.username.prefix(1)).uppercased(), diameter: 36)
                            .accessibilityHidden(true)
                        Text(h.username).font(FellowshipStyle.semibold(15)).foregroundColor(Theme.parchment).lineLimit(1)
                        Spacer(minLength: 0)
                        Button("Unhide") { friends.unhide(h.id) }
                            .font(FellowshipStyle.semibold(13)).foregroundColor(Theme.goldLight)
                            .frame(minWidth: 44, minHeight: 44)
                            .accessibilityLabel("Unhide \(h.username)")
                    }
                }
            }
        }
    }
}

/// "Your highlights are private." with the same toggle as Account.
private struct OffSharingCard: View {
    @ObservedObject var model: HighlightSharingModel
    @Binding var show: Bool

    var body: some View {
        if show, model.supported {
            VStack(alignment: .leading, spacing: 4) {
                if model.share != true {
                    Text("Your highlights are private.")
                        .font(FellowshipStyle.semibold(14)).foregroundColor(Theme.parchment)
                }
                HighlightSharingRow(model: model)
            }
            .padding(14)
            .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(Theme.cardGlassGray))
            .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(Theme.borderGoldDim, lineWidth: 1))
        }
    }
}

// MARK: - iPhone sheet

struct FriendHighlightsSheet: View {
    @ObservedObject var bibleVM: BibleViewModel
    @ObservedObject var friends: FriendHighlightsModel
    @Binding var detent: PresentationDetent
    var scrollToVerse: (Int) -> Void
    /// Set when shown as a sub-page of the verse action sheet.
    var onBack: (() -> Void)? = nil
    var onClose: (() -> Void)? = nil

    private var verse: Int? { friends.focus?.verse }

    private var title: String {
        if friends.tab == .verse, let verse { return "\(bibleVM.curBook) \(bibleVM.curChapter):\(verse)" }
        return "\(bibleVM.curBook) \(bibleVM.curChapter)"
    }

    @EnvironmentObject private var appState: AppState

    /// Height of the soft fade over the list's bottom edge, so a row cut off by
    /// the detent reads as "more below". The content's bottom padding exceeds
    /// it, so the last item is fully clear when scrolled to the end.
    private static let bottomFade: CGFloat = 56

    private var countLine: String {
        let grouped = appState.capabilities.highlightPassagesEnabled
        let n: Int
        if friends.tab == .hidden {
            n = friends.hidden.count
            return "\(n) HIDDEN"
        } else if friends.tab == .verse, let verse {
            n = (friends.counts[verse] ?? 0)
                + (bibleVM.highlights["\(bibleVM.curBook)-\(bibleVM.curChapter)-\(verse)"] == nil ? 0 : 1)
        } else {
            n = FriendHighlightsContent.chapterRows(bibleVM: bibleVM, friends: friends, grouped: grouped).count
        }
        return "\(n) HIGHLIGHT\(n == 1 ? "" : "S")"
    }

    var body: some View {
        VStack(spacing: 0) {
            VerseSheetPageHeader(title: title, subtitle: countLine, onBack: onBack,
                                 closeLabel: onBack == nil ? "Close highlights" : "Close",
                                 onClose: { if let onClose { onClose() } else { friends.sheetPresented = false } })
            if onBack != nil {
                OnboardingInlineCoach(place: .subPage)
                    .padding(.horizontal, 20).padding(.bottom, 8)
            }

            ScrollView {
                FriendHighlightsContent(
                    bibleVM: bibleVM, friends: friends,
                    onCardFocus: {
                        detent = .medium
                        if let v = friends.focus?.run?.lowerBound { scrollToVerse(v) }
                    },
                    onOpenVerse: { v in
                        friends.focus = FriendVerseFocus(verse: v)
                        friends.tab = .verse
                        scrollToVerse(v)
                    })
                .padding(.horizontal, 20)
                .padding(.bottom, Self.bottomFade + 8)
            }
            // Masks the rows only; the warm bloom behind them is untouched.
            .mask {
                VStack(spacing: 0) {
                    Color.black
                    LinearGradient(colors: [.black, .clear], startPoint: .top, endPoint: .bottom)
                        .frame(height: Self.bottomFade)
                }
                .ignoresSafeArea(edges: .bottom)
            }
        }
        .warmBloomBackground()
        .preferredColorScheme(.dark)
        .alert("Save Failed", isPresented: Binding(
            get: { bibleVM.saveError != nil }, set: { if !$0 { bibleVM.saveError = nil } }
        )) {
            Button("OK") { bibleVM.saveError = nil }
        } message: {
            Text(bibleVM.saveError ?? "")
        }
    }
}

// MARK: - iPad panel

struct FriendHighlightsPanel: View {
    @ObservedObject var bibleVM: BibleViewModel
    @ObservedObject var friends: FriendHighlightsModel
    var onShowAllMine: () -> Void
    @EnvironmentObject private var appState: AppState

    private var userId: String { appState.currentUser?.user_id ?? "" }

    var body: some View {
        VStack(spacing: 8) {
            if friends.tab == .verse, let verse = friends.focus?.verse {
                HStack {
                    Button { friends.focus = nil; friends.tab = .chapter } label: {
                        Image(systemName: "chevron.left")
                            .foregroundColor(Theme.goldLight)
                            .frame(width: 44, height: 44)
                            .background(Circle().fill(Theme.gold.opacity(0.12)))
                            .overlay(Circle().stroke(Theme.borderGold, lineWidth: 1))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Back to chapter")
                    Spacer()
                    Label("\(bibleVM.curBook) \(bibleVM.curChapter):\(verse)", systemImage: "book")
                        .font(FellowshipStyle.semibold(13)).foregroundColor(Theme.goldLight)
                        .padding(.horizontal, 14).frame(minHeight: 34)
                        .overlay(Capsule().stroke(Theme.borderGold, lineWidth: 1))
                    Spacer()
                    let total = (friends.counts[verse] ?? 0)
                        + (bibleVM.highlights["\(bibleVM.curBook)-\(bibleVM.curChapter)-\(verse)"] == nil ? 0 : 1)
                    Text("\(total)")
                        .font(FellowshipStyle.semibold(12)).foregroundColor(Theme.textSecondary)
                        .frame(width: 44)
                        .accessibilityLabel("\(total) highlights")
                }
                .padding(.horizontal, 14)
            }
            ScrollView {
                FriendHighlightsContent(
                    bibleVM: bibleVM, friends: friends, onShowAllMine: onShowAllMine,
                    onOpenVerse: { v in
                        appState.pendingBibleNav = BibleNavTarget(book: bibleVM.curBook, chapter: bibleVM.curChapter, verse: v)
                        friends.focus = FriendVerseFocus(verse: v)
                        friends.tab = .verse
                    })
                .padding(.horizontal, 14)
                .padding(.bottom, 24)
            }
        }
        .task(id: "\(userId)|\(bibleVM.curBook)-\(bibleVM.curChapter)") {
            await friends.load(service: appState.service, userId: userId,
                               book: bibleVM.curBook, chapter: bibleVM.curChapter)
        }
    }
}
