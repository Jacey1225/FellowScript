// SOURCE: frontend/src/pages/Reader.jsx, hooks/useBible.js, hooks/useHighlights.js,
//         hooks/useBookmarks.js, components/BibleNavigator.jsx, components/HighlightPicker.jsx,
//         global.css (.bib-nav-*, .verse-span, .vnum, .chapter-card)
// KEY STATE: curBook, curChapter, verses, highlights, bookmarks, fontSize, selectedVerse
// INTERACTIONS: book/chapter picker sheet, font size cycle, bookmark popover,
//               long-press verse → action sheet (highlight, copy, add to note, share);
//               "Add to Note" opens a new-note editor sheet prefilled with the verse
// DEPENDENCY: Theme.swift, Models.swift, AppState.swift

import SwiftUI
import Combine

// ── ViewModel ─────────────────────────────────────────────────────────────────
@MainActor
final class BibleViewModel: ObservableObject {

    var service: DataServiceProtocol = MockDataService.shared

    @Published var books:       [String]  = []
    @Published var curBook:     String    = "John"
    @Published var curChapter:  Int       = 1
    @Published var verses:      [(num: Int, text: String)] = []
    @Published var highlights:  [String: String]  = [:]  // "Book-ch-vs" → hex color
    @Published var reactions:   [String: String]  = [:]  // "Book-ch-vs" → emoji (task 20261009-verse-reactions)
    @Published var bookmarks:   [String: String]  = [:]  // "Book-ch" → label
    @Published var isLoading    = true
    @Published var loadError    = false
    @Published var saveError:   String? = nil
    @Published var passageIds:  [String: String]  = [:]  // "Book-ch-vs" → passage_id (task 20261227)
    /// Friends' highlights for the chapter on screen (memory only).
    let friendHighlights = FriendHighlightsModel()
    /// Keys a range write/remove just changed, so the Notes list can follow.
    var onRangeChanged: (([String]) -> Void)?

    // Cached chapter counts per book
    var chapterCounts: [String: Int] = [:]

    // In-memory bible data: [book: [chapterStr]] where index 0 may be a preamble
    private var bibleData: [String: [String]] = [:]

    // Hoisted to `static let` (optimization #8) -- these patterns are
    // compile-time constants, but were previously recompiled on every
    // parseVerses() call (every chapter navigation), which is meaningfully
    // more expensive than matching for a short chapter string.
    //
    // subsequentVerseRegex's lookahead character class (task
    // 20260908-bible-verse-boundary-parsing): a fresh full-corpus scan of
    // bible.json against the prior `[A-Za-z]`-only class found 1,842 verse
    // numbers across 553 chapters (51/66 books) that were never split off
    // from the preceding verse's text because the verse's own text opens
    // with punctuation rather than a letter -- overwhelmingly a curly
    // opening double quote (“, quoted speech), plus smaller counts of a
    // curly opening single quote (‘, quote nested inside quoted speech) and
    // an opening parenthesis (. The same scan also turned up 2 real
    // instances of a verse opening with a double square bracket (Mark
    // 16:9["Now...", John 7:53["They went...) -- both are the Bible's two
    // well-known disputed/bracketed "longer ending" passages, not noise, so
    // `[` is included too. Kept in sync with
    // `api/backend/interactions/bible_text.py`'s `_VERSE_SPLIT_RE` (which
    // already carries an equivalent class) and with the two web-frontend
    // copies below.
    private static let firstVerseRegex = try! NSRegularExpression(pattern: #"^\s*\d+:(\d+)\s*"#)
    private static let subsequentVerseRegex = try! NSRegularExpression(pattern: #"(?<!\d)(\d+)(?=[A-Za-z“‘(\[])"#)

    init() {
        #if DEBUG
        // Screenshot / UI-test data for task 20261227 lives in Exodus 3.
        if ProcessInfo.processInfo.arguments.contains("UI-TESTING-HIGHLIGHTS") {
            curBook = "Exodus"; curChapter = 3
            return
        }
        #endif
        // Restore last position
        if let saved = UserDefaults.standard.data(forKey: "fs_bible_pos"),
           let pos = try? JSONDecoder().decode([String: String].self, from: saved) {
            curBook    = pos["book"]    ?? "John"
            curChapter = Int(pos["chapter"] ?? "1") ?? 1
        }
    }

    // Guards against a duplicate fetch when this instance is shared between
    // StartupCoordinator (which calls load() once up front to gate the
    // startup loading screen) and this screen's own `.task` (which also
    // calls load() the first time BibleReaderView is lazily mounted).
    private var hasLoadedOnce = false

    // Separate guard for the 4.2MB bible.json decode (Critical C2 fix, task
    // 20260904-compliance-performance-fixes). Deliberately independent of
    // hasLoadedOnce above: load() below runs from StartupCoordinator's
    // startup race on every cold launch and must stay cheap (just the
    // highlights/bookmarks network fetch), while the actual bible.json
    // parse must fire exactly once, and only the first time this screen's
    // own `.task` runs — i.e. the first time the Bible tab is actually
    // opened, never at launch.
    private var hasLoadedBibleContent = false

    // Startup-critical path: called both by StartupCoordinator's readiness
    // race (every cold launch) and by this screen's own `.task` (guarded by
    // hasLoadedOnce so the second call is a no-op). Loads only the
    // lightweight per-user data (highlights/bookmarks) — NOT bible.json.
    // The 4.2MB translation content is loaded lazily; see loadBibleContent().
    func load(service: DataServiceProtocol, userId: String) async {
        guard !hasLoadedOnce else { return }
        hasLoadedOnce = true
        self.service = service
        await loadUserData(userId: userId)
    }

    // True lazy load of the bundled bible.json (4.2MB): deliberately NOT
    // called anywhere in StartupCoordinator — only BibleReaderView's own
    // `.task` calls this, so the decode cost is paid the first time the
    // Bible tab is actually opened, not at cold launch. The heavy
    // Data(contentsOf:)+JSONDecoder work runs in a detached background
    // Task; this method (and BibleViewModel itself) stays @MainActor, and
    // only hops back to it to assign the decoded result to the published
    // bibleData/books properties.
    func loadBibleContent() async {
        guard !hasLoadedBibleContent else { return }
        hasLoadedBibleContent = true

        guard let url = Bundle.main.url(forResource: "bible", withExtension: "json") else {
            loadMockContent()
            return
        }

        let decoded: [String: [String]]?
        do {
            decoded = try await Task.detached(priority: .userInitiated) {
                let data = try Data(contentsOf: url)
                return try JSONDecoder().decode([String: [String]].self, from: data)
            }.value
        } catch {
            decoded = nil
        }

        if let decoded {
            bibleData = decoded
            books = Array(decoded.keys).sorted()
            isLoading = false
            setChapter(curChapter)
        } else {
            loadMockContent()
        }
    }

    private func loadUserData(userId: String) async {
        // Emoji-capable fetch (task 20261009-verse-reactions); on failure the
        // existing cached highlights/reactions are kept untouched.
        if let hl = try? await service.fetchHighlightsWithReactions(userId: userId) {
            highlights = hl.mapValues(\.color)
            reactions  = hl.compactMapValues(\.emoji)
            passageIds = hl.compactMapValues(\.passageId)
        }
        if let bm = try? await service.fetchBookmarks(userId: userId)   { bookmarks  = bm }
    }

    func persistHighlight(verse: Int, color: String, userId: String) {
        let book = curBook, chapter = curChapter
        let key = "\(book)-\(chapter)-\(verse)"
        let previous = highlights[key]
        let previousReaction = reactions[key]
        let previousPassage = passageIds[key]
        if previous != color { passageIds.removeValue(forKey: key) }   // a new color leaves the passage
        setHighlight(verse: verse, color: color)   // optimistic
        reactions.removeValue(forKey: key)          // a plain highlight clears the emoji server-side
        Task {
            do {
                // saveHighlight now uses checkedRequestRaw (throws on 4xx/5xx)
                // instead of the unchecked requestRaw, so a rejected write
                // (expired session, free-tier limit, etc.) is observable here
                // rather than silently looking like it succeeded.
                try await service.saveHighlight(userId: userId, book: book, chapter: chapter, verse: verse, color: color)
                // Onboarding: the highlight is saved server-side.
                OnboardingEngine.shared.report(.highlightSaved)
            } catch {
                if let previous { highlights[key] = previous } else { highlights.removeValue(forKey: key) }
                if let previousReaction { reactions[key] = previousReaction }
                passageIds[key] = previousPassage
                saveError = error.localizedDescription
                OnboardingEngine.shared.reportFailure(.highlightSaved, message: "We couldn't save that highlight. Try again.")
            }
        }
    }

    /// Reacts to a verse with `emoji`. Choosing the verse's current emoji again
    /// removes the reaction (toggle). Keeps an existing highlight color; with no
    /// color the server stores its neutral default.
    func persistReaction(verse: Int, emoji: String, userId: String) {
        let key = "\(curBook)-\(curChapter)-\(verse)"
        if reactions[key] == emoji {
            persistRemoveReaction(verse: verse, userId: userId)
            return
        }
        let book = curBook, chapter = curChapter
        let previous = highlights[key]
        let previousReaction = reactions[key]
        let color = previous.flatMap { $0.uppercased() == VerseReactionEmoji.neutralColor ? nil : $0 }
        highlights[key] = color ?? VerseReactionEmoji.neutralColor   // optimistic
        reactions[key] = emoji
        Task {
            do {
                try await service.saveVerseReaction(userId: userId, book: book, chapter: chapter, verse: verse,
                                                    color: color, emoji: emoji)
                OnboardingEngine.shared.report(.highlightSaved)
            } catch {
                if let previous { highlights[key] = previous } else { highlights.removeValue(forKey: key) }
                if let previousReaction { reactions[key] = previousReaction } else { reactions.removeValue(forKey: key) }
                saveError = error.localizedDescription
                OnboardingEngine.shared.reportFailure(.highlightSaved, message: "We couldn't save that reaction. Try again.")
            }
        }
    }

    /// Removes only the emoji. A verse that also had a real highlight color keeps
    /// it (re-saved as a plain highlight); an emoji-only verse is cleared entirely.
    func persistRemoveReaction(verse: Int, userId: String) {
        let key = "\(curBook)-\(curChapter)-\(verse)"
        guard let previousReaction = reactions[key] else { return }
        let book = curBook, chapter = curChapter
        let previous = highlights[key]
        reactions.removeValue(forKey: key)   // optimistic
        let keptColor = previous.flatMap { $0.uppercased() == VerseReactionEmoji.neutralColor ? nil : $0 }
        if keptColor == nil { highlights.removeValue(forKey: key) }
        Task {
            do {
                if let keptColor {
                    try await service.saveHighlight(userId: userId, book: book, chapter: chapter, verse: verse, color: keptColor)
                } else {
                    try await service.clearHighlight(userId: userId, key: key)
                }
            } catch {
                reactions[key] = previousReaction
                if let previous { highlights[key] = previous }
                saveError = error.localizedDescription
            }
        }
    }

    func persistClearHighlight(verse: Int, userId: String) {
        let book = curBook, chapter = curChapter
        let key = "\(book)-\(chapter)-\(verse)"
        let previous = highlights[key]
        let previousReaction = reactions[key]
        let previousPassage = passageIds.removeValue(forKey: key)
        clearHighlight(verse: verse)   // optimistic (also drops any emoji: one row per verse)
        reactions.removeValue(forKey: key)
        Task {
            do {
                try await service.clearHighlight(userId: userId, key: key)
            } catch {
                if let previous { highlights[key] = previous }
                if let previousReaction { reactions[key] = previousReaction }
                passageIds[key] = previousPassage
                saveError = error.localizedDescription
            }
        }
    }

    func hasReaction(in range: ClosedRange<Int>) -> Bool {
        range.contains { reactions["\(curBook)-\(curChapter)-\($0)"] != nil }
    }

    /// Highlights a verse range as one passage. Atomic on the server, so a
    /// failure reverts every verse together. Emoji stay on their verses.
    func persistPassage(_ range: ClosedRange<Int>, color: String, userId: String) {
        let book = curBook, chapter = curChapter
        let before = (highlights, passageIds)
        let provisional = "local-\(UUID().uuidString)"
        passageIds = HighlightRun.passagesAfterWrite(book: book, chapter: chapter, range: range, color: color,
                                                     id: provisional, colors: highlights, passages: passageIds)
        let keys = range.map { "\(book)-\(chapter)-\($0)" }
        for key in keys { highlights[key] = color }
        Task {
            do {
                let id = try await service.saveHighlightPassage(userId: userId, book: book, chapter: chapter,
                                                                verseStart: range.lowerBound,
                                                                verseEnd: range.upperBound, color: color)
                let changed = passageIds.filter { $0.value == provisional }.map(\.key)
                for key in changed { passageIds[key] = id }
                onRangeChanged?(changed)
                OnboardingEngine.shared.report(.highlightSaved)
            } catch {
                revert(keys: Set(keys).union(passageIds.filter { $0.value == provisional }.keys),
                       highlights: before.0, passages: before.1)
                saveError = error.localizedDescription
                OnboardingEngine.shared.reportFailure(.highlightSaved, message: "We couldn't save that highlight. Try again.")
            }
        }
    }

    func persistRemoveRange(_ range: ClosedRange<Int>, userId: String) {
        let book = curBook, chapter = curChapter
        let before = (highlights, passageIds, reactions)
        let keys = range.map { "\(book)-\(chapter)-\($0)" }
        for key in keys {
            highlights.removeValue(forKey: key)
            passageIds.removeValue(forKey: key)
            reactions.removeValue(forKey: key)
        }
        Task {
            do {
                try await service.removeHighlightPassage(userId: userId, book: book, chapter: chapter,
                                                         verseStart: range.lowerBound, verseEnd: range.upperBound)
                onRangeChanged?(keys)
            } catch {
                revert(keys: Set(keys), highlights: before.0, passages: before.1)
                for key in keys { reactions[key] = before.2[key] }
                saveError = error.localizedDescription
            }
        }
    }

    private func revert(keys: Set<String>, highlights old: [String: String], passages: [String: String]) {
        for key in keys {
            highlights[key] = old[key]
            passageIds[key] = passages[key]
        }
    }

    func persistToggleBookmark(userId: String) {
        let key = "\(curBook)-\(curChapter)"
        let book = curBook, chapter = curChapter
        if isBookmarked() {
            let previousLabel = bookmarks[key]
            bookmarks.removeValue(forKey: key)   // optimistic
            Task {
                do {
                    try await service.removeBookmark(userId: userId, key: key)
                } catch {
                    if let previousLabel { bookmarks[key] = previousLabel }
                    saveError = error.localizedDescription
                }
            }
        } else {
            bookmarks[key] = ""   // optimistic
            Task {
                do {
                    // saveBookmark now uses checkedRequestRaw — same rationale
                    // as persistHighlight above.
                    try await service.saveBookmark(userId: userId, book: book, chapter: chapter, label: "")
                } catch {
                    bookmarks.removeValue(forKey: key)
                    saveError = error.localizedDescription
                }
            }
        }
    }

    private func loadMockContent() {
        // Mock verse data for John 1 so UI is always populated
        books = BibleData.bookNames
        chapterCounts = BibleData.sampleChapterCounts
        verses = BibleData.johnChapterOne
        isLoading = false
    }

    /// Text of one verse from the bundled Bible, without touching the reading
    /// position (task 20261011-ios-share-notes-highlights). nil if the content
    /// isn't loaded or the reference doesn't exist.
    func verseText(book: String, chapter: Int, verse: Int) -> String? {
        guard let raw = bibleData[book], !raw.isEmpty else { return nil }
        let chList = raw.count == 1 ? raw : Array(raw.dropFirst())
        let idx = chapter - 1
        guard idx >= 0, idx < chList.count else { return nil }
        return parseVerses(chList[idx]).first(where: { $0.num == verse })?.text
    }

    /// verseText, loading the bundled Bible first if the Bible tab hasn't yet. If a
    /// load is already in flight elsewhere, waits briefly for it rather than failing.
    func verseTextLoadingIfNeeded(book: String, chapter: Int, verse: Int) async -> String? {
        if bibleData.isEmpty { await loadBibleContent() }
        var tries = 0
        while bibleData.isEmpty && tries < 15 {
            try? await Task.sleep(nanoseconds: 200_000_000)
            tries += 1
        }
        return verseText(book: book, chapter: chapter, verse: verse)
    }

    func setBook(_ book: String) {
        curBook    = book
        curChapter = 1
        setChapter(1)
        savePosition()
    }

    func setChapter(_ ch: Int) {
        curChapter = ch
        if let raw = bibleData[curBook], !raw.isEmpty {
            // Index 0 is a preamble when there are multiple entries; chapters are 1-based
            let chList = raw.count == 1 ? raw : Array(raw.dropFirst())
            let idx    = ch - 1
            verses = (idx >= 0 && idx < chList.count) ? parseVerses(chList[idx]) : BibleData.fallbackVerses
        } else {
            verses = ch == 1 && curBook == "John" ? BibleData.johnChapterOne : BibleData.fallbackVerses
        }
        savePosition()
    }

    func chapters(for book: String) -> Int {
        if let c = chapterCounts[book] { return c }
        guard let raw = bibleData[book], !raw.isEmpty else { return 1 }
        return raw.count == 1 ? 1 : raw.count - 1
    }

    func nextChapter() {
        let total = chapters(for: curBook)
        if curChapter < total {
            setChapter(curChapter + 1)
        } else {
            let bookList = BibleData.bookNames
            if let idx = bookList.firstIndex(of: curBook), idx + 1 < bookList.count {
                setBook(bookList[idx + 1])
            }
        }
    }

    func prevChapter() {
        if curChapter > 1 {
            setChapter(curChapter - 1)
        } else {
            let bookList = BibleData.bookNames
            if let idx = bookList.firstIndex(of: curBook), idx > 0 {
                let prev = bookList[idx - 1]
                curBook  = prev
                setChapter(chapters(for: prev))
            }
        }
    }

    func isHighlighted(verse: Int) -> String? {
        return highlights["\(curBook)-\(curChapter)-\(verse)"]
    }

    func reaction(verse: Int) -> String? {
        reactions["\(curBook)-\(curChapter)-\(verse)"]
    }

    func isBookmarked() -> Bool {
        return bookmarks["\(curBook)-\(curChapter)"] != nil
    }

    func toggleBookmark(label: String = "") {
        let key = "\(curBook)-\(curChapter)"
        if bookmarks[key] != nil {
            bookmarks.removeValue(forKey: key)
        } else {
            bookmarks[key] = label
        }
    }

    func setHighlight(verse: Int, color: String) {
        highlights["\(curBook)-\(curChapter)-\(verse)"] = color
    }

    func clearHighlight(verse: Int) {
        highlights.removeValue(forKey: "\(curBook)-\(curChapter)-\(verse)")
    }

    // Chapter string format from bible.json: "1:1 verse text2next verse HEAD:: Section3more..."
    // First verse: "chN:vN text", subsequent: "N[A-Za-z“‘(\[]", section headers: "HEAD:: ..."
    private func parseVerses(_ chStr: String) -> [(num: Int, text: String)] {
        // Strip footnote markers [N] and section headers HEAD::...
        var text = chStr
            .replacingOccurrences(of: #"\[\d+\]"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"HEAD::[^0-9]*"#, with: " ", options: .regularExpression)

        let ns  = text as NSString
        let len = ns.length
        // (verseNum, numStart, textStart): numStart = where digits begin, textStart = after digits
        var entries: [(num: Int, numStart: Int, textStart: Int)] = []

        // First verse: "chapter:verse " at the start of the string
        if let m = Self.firstVerseRegex.firstMatch(in: text, range: NSRange(location: 0, length: len)) {
            let vNum = Int(ns.substring(with: m.range(at: 1))) ?? 1
            entries.append((vNum, m.range.location, NSMaxRange(m.range)))
        }

        // Subsequent verses: a digit sequence not preceded by a digit, immediately before a letter
        let searchFrom = entries.first?.textStart ?? 0
        let range = NSRange(location: searchFrom, length: len - searchFrom)
        for m in Self.subsequentVerseRegex.matches(in: text, range: range) {
            let vNum = Int(ns.substring(with: m.range(at: 1))) ?? 0
            if vNum > 0 { entries.append((vNum, m.range.location, NSMaxRange(m.range))) }
        }

        guard !entries.isEmpty else { return BibleData.fallbackVerses }

        return entries.enumerated().map { i, entry in
            let end   = i + 1 < entries.count ? entries[i + 1].numStart : len
            let vText = ns.substring(with: NSRange(location: entry.textStart, length: max(0, end - entry.textStart)))
                .trimmingCharacters(in: .whitespaces)
            return (entry.num, vText)
        }
    }

    private func savePosition() {
        if let data = try? JSONEncoder().encode(["book": curBook, "chapter": String(curChapter)]) {
            UserDefaults.standard.set(data, forKey: "fs_bible_pos")
        }
    }
}

// Identifiable payload for the "Add to Note" sheet (sheet(item:) needs it).
struct VerseNoteDraft: Identifiable {
    let id = UUID()
    let book: String
    let chapter: Int
    let verse: Int
    let text: String
}

// ── Main Reader View ──────────────────────────────────────────────────────────
struct BibleReaderView: View {
    @EnvironmentObject var appState: AppState
    @StateObject var vm: BibleViewModel
    @State private var bibleReadSignal: BibleReadSignal?

    // Required (no default): a bare `BibleViewModel()` default expression is
    // evaluated as MainActor-isolated under this project's default actor
    // isolation, but this init itself must stay usable from a nonisolated
    // context, so it can't carry that default safely. ContentView.mainTabView
    // is the only call site and always passes StartupCoordinator's shared
    // instance so this screen's `.task` sees already-loaded (or in-flight)
    // data instead of firing a second fetch (see BibleViewModel.hasLoadedOnce).
    // `notesVM` is StartupCoordinator's shared NotesViewModel (the same
    // instance NotesListView uses) so a note created from "Add to Note"
    // lands in the one notes cache -- no divergent copy.
    init(vm: BibleViewModel, notesVM: NotesViewModel, embedded: Bool = false) {
        _vm = StateObject(wrappedValue: vm)
        _friends = ObservedObject(wrappedValue: vm.friendHighlights)
        self.notesVM = notesVM
        self.embedded = embedded
    }

    /// iPad workspace: hosted in the Bible panel. Hides the system nav bar,
    /// shows the toolbar as in-body pills (Genesis / A A / Bookmarks) and a
    /// roman-numeral chapter heading. Phone call site leaves this false.
    let embedded: Bool

    @ObservedObject var friends: FriendHighlightsModel
    @AppStorage("fs_show_friend_counts") var showFriendCounts = true
    @AppStorage("fs_selection_hint_seen") var selectionHintSeen = false
    @State var selection: VerseSelection? = nil
    @State var removalRange: ClosedRange<Int>? = nil
    @State var friendsDetent: PresentationDetent = .medium
    /// Verse to bring to the top of the page (above the friends sheet).
    @State var scrollToTopVerse: Int? = nil
    @ScaledMetric(relativeTo: .body) private var badgeRowHeight: CGFloat = 58

    private let notesVM: NotesViewModel

    // Reduce Motion (task 20260831-interaction-polish-conventions, preference
    // profile Q14.3) — read by the tap-outside-to-dismiss animation below.
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    // Task 20260914-dictation-tts: shared app-level TTS service (mirrors
    // AccountView's `@ObservedObject var store = StoreKitManager.shared`
    // singleton-consumption pattern). One shared instance across this screen
    // and NoteDetailView is what makes starting playback on one screen stop
    // the other's in-flight speech (architecture step 2).
    @ObservedObject private var speechController = SpeechController.shared
    private static let dictationSource = "bible-chapter"
    private var isSpeakingChapter: Bool { speechController.isSpeaking(for: Self.dictationSource) }

    @AppStorage("bibleReaderFontSizeIndex") private var fontSizeIndex: Int = 1
    @State private var showNavSheet      = false
    @State private var showBookmarks     = false
    @State private var selectedVerse:    Int? = nil
    @State private var showHighlightFor: Int? = nil
    @State var moreReactionsVerse: Int? = nil   // verse whose full reaction picker sheet is open
    // Task 20261227-verse-action-sheet: the long-press sheet (Bible/VerseActionSheet.swift).
    @State var verseSheet: VerseTarget? = nil
    @State var pendingVerseAction: (VerseSheetAction, VerseTarget)? = nil
    @State var verseAfterFriends: VerseTarget? = nil   // waiting for the friends sheet to close
    @State var verseSheetHeight: CGFloat = 440
    @State var verseSheetPage: VerseSheetPage = .actions
    @State var verseSheetExpanded = false              // action grid dragged to large
    @State var verseAskVM: VerseAskViewModel? = nil    // lives as long as the sheet
    /// For the sheet's pages, which live outside this file.
    var readerVM: BibleViewModel { vm }
    @State var pressedVerse: Int? = nil
    @State var addToNoteTarget:  VerseNoteDraft? = nil
    @State var sharePayload:     SharePayload? = nil   // task 20261011-ios-share-notes-highlights
    @State var chatShare:        ChatShareDraft? = nil // task 20261012-share-verses-notes-in-chat
    @State private var pendingScrollVerse: Int? = nil
    @State var verseFrames = VerseFrameStore()
    @Environment(\.floatingTabBarReserve) var tabBarReserve
    var verseRefPrefix: String { "\(vm.curBook) \(vm.curChapter)" }
    @State private var contentOpacity:   Double = 1

    private var fontSize: CGFloat { Theme.bibleFontSizes[min(fontSizeIndex, Theme.bibleFontSizes.count - 1)] }

    /// Applies and clears `appState.pendingBibleNav` (book/chapter + scroll to verse).
    private func consumePendingBibleNav() {
        guard let t = appState.pendingBibleNav else { return }
        vm.setBook(t.book)
        vm.setChapter(t.chapter)
        pendingScrollVerse = t.verse
        appState.pendingBibleNav = nil
    }

    // iPad workspace toolbar (screenshot 1): "Genesis 1 v" pill, "A A" font-size
    // pill (gold fill), "Bookmarks N" pill, read-aloud toggle. Same actions as
    // the phone nav-bar toolbar below.
    private var embeddedToolbar: some View {
        HStack(spacing: 8) {
            Button {
                withAnimation(reduceMotion ? nil : .spring(response: 0.3, dampingFraction: 0.9)) { showNavSheet.toggle() }
            } label: {
                HStack(spacing: 6) {
                    Text("\(vm.curBook) \u{00B7} \(vm.curChapter)")
                        .font(.inter(Theme.fontSM, weight: .semibold)).foregroundColor(Theme.parchment)
                    Image(systemName: "chevron.down").font(.caption2).foregroundColor(Theme.goldLight)
                }
                .padding(.horizontal, 14).frame(minHeight: 36)
                .overlay { Capsule().stroke(Theme.borderGold, lineWidth: 1) }
            }
            .buttonStyle(.plain)
            .onboardingAnchor(.chapterTitle)
            .accessibilityLabel("Navigate to book and chapter")

            Button(action: cycleFontSize) {
                HStack(spacing: 2) {
                    Text("A").font(.inter(Theme.fontXS, weight: .bold))
                    Text("A").font(.inter(Theme.fontBody, weight: .bold))
                }
                .foregroundColor(Theme.ink)
                .padding(.horizontal, 14).frame(minHeight: 36)
                .background(Capsule().fill(Theme.goldGradient))
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Change font size: current \(Theme.bibleFontLabels[fontSizeIndex])")

            Menu {
                Button {
                    vm.persistToggleBookmark(userId: appState.currentUser?.user_id ?? "")
                } label: {
                    Label(vm.isBookmarked() ? "Remove Bookmark" : "Add Bookmark",
                          systemImage: vm.isBookmarked() ? "bookmark.slash" : "bookmark")
                }
                Menu("View Bookmarks") {
                    if vm.bookmarks.isEmpty {
                        Text("No bookmarks yet")
                    } else {
                        ForEach(vm.bookmarks.keys.sorted().map { FSBookmark.from(key: $0, label: vm.bookmarks[$0] ?? "") }, id: \.id) { bm in
                            Button("\(bm.book) \(bm.chapter)") { vm.setBook(bm.book); vm.setChapter(bm.chapter) }
                        }
                    }
                }
            } label: {
                HStack(spacing: 6) {
                    Text("Bookmarks").font(.inter(Theme.fontSM, weight: .semibold))
                    if !vm.bookmarks.isEmpty {
                        Text("\(vm.bookmarks.count)").font(.inter(Theme.fontXS, weight: .bold)).foregroundColor(Theme.goldLight)
                    }
                }
                .foregroundColor(Theme.parchment)
                .padding(.horizontal, 14).frame(minHeight: 36)
                .overlay { Capsule().stroke(Theme.borderGold, lineWidth: 1) }
            }
            .accessibilityLabel("Bookmark options")

            Spacer(minLength: 0)

            Button(action: toggleDictation) {
                Image(systemName: isSpeakingChapter ? "speaker.wave.2.fill" : "speaker.wave.2")
                    .foregroundColor(isSpeakingChapter ? Theme.gold : Theme.parchment)
                    .frame(width: 44, height: 44)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(isSpeakingChapter ? "Stop reading" : "Read chapter aloud")
        }
        .padding(.horizontal, 12)
        .padding(.bottom, 4)
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
            if embedded { embeddedToolbar }
            ZStack(alignment: .top) {
                if !embedded {
                Theme.bgPage.ignoresSafeArea()

                // Warm bloom ground (shared visual language with
                // Notes/Chat/Account — task 20260830-bible-reader-live-fix).
                // Identical literal values to NotesListView.swift/
                // ChatThreadView.swift/ChatRootView.swift/AccountView.swift;
                // this was the one primary screen still shipping a flat
                // `Theme.bgPage` fill with no bloom layer, confirmed live
                // against the on-device screenshot the user attached.
                RadialGradient(colors: [Color(hex: "#D4922A").opacity(0.20), .clear],
                               center: UnitPoint(x: 0.12, y: 0.16), startRadius: 10, endRadius: 380)
                    .ignoresSafeArea()
                RadialGradient(colors: [Color(hex: "#B8761D").opacity(0.12), .clear],
                               center: UnitPoint(x: 0.92, y: 0.60), startRadius: 10, endRadius: 340)
                    .ignoresSafeArea()
                }

                if vm.isLoading {
                    ProgressView()
                        .tint(Theme.gold)
                } else {
                    // Task 20260923-bible-tap-nav-not-working: the previous
                    // `.background(chapterTapZones)` wiring (task
                    // 20260923-bible-tap-chapter-nav) never actually worked at
                    // runtime — confirmed live in Simulator that tapping
                    // either edge zone did nothing. Root cause: ScrollView is
                    // backed by a real, interactive UIScrollView that spans
                    // its own full frame; UIKit's front-to-back hit-testing
                    // hands ANY touch within that frame to the UIScrollView
                    // itself before a sibling view attached *behind* it via
                    // `.background()` ever gets a look — not just where
                    // verse content happens to be visually absent, but
                    // everywhere in the zone, which is why the feature was
                    // totally non-functional rather than just an edge case.
                    //
                    // Fix: attach tap detection directly to the ScrollView
                    // itself via `.gesture(...)` (not `.background()`/
                    // `.overlay()`), computing left/right/neutral zone
                    // membership from the tap's own x-coordinate (needs the
                    // available width, hence the wrapping GeometryReader).
                    // SwiftUI's default gesture-disambiguation rule gives a
                    // descendant view's own gesture priority over an
                    // ancestor's `.gesture(...)` at the same touch point, so
                    // at the time of this fix VerseRow's own `.onTapGesture`
                    // (tap-to-select) won over this gesture anywhere a verse
                    // row was rendered — taps only actually changed chapter
                    // in true empty space within a zone.
                    //
                    // Task 20260924-bible-verse-tap-select-removal: that
                    // `.onTapGesture` has since been removed from VerseRow's
                    // call site below (it was reported to conflict with
                    // tap-to-navigate, which is exactly the priority
                    // ordering documented above), so taps inside either
                    // zone's horizontal band — including where a verse row
                    // renders — now reach this gesture and change chapter,
                    // confirmed live in Simulator. Long-press is VerseRow's own
                    // UIKit recognizer (VerseLongPressGesture), which opens the
                    // verse action sheet independently of this tap gesture.
                    GeometryReader { geo in
                        ScrollViewReader { proxy in
                            ScrollView(.vertical, showsIndicators: false) {
                                LazyVStack(alignment: .leading, spacing: 0) {
                                    // Book label + chapter heading (mirrors card-book-label / card-title)
                                    VStack(alignment: .leading, spacing: Theme.spacingXS) {
                                        Text(vm.curBook.uppercased())
                                            .font(.inter(Theme.fontXXS))
                                            .tracking(5)
                                            .foregroundColor(Theme.goldDim)
                                        Text("Chapter \(embedded ? WorkspaceLayout.roman(vm.curChapter) : String(vm.curChapter))")
                                            .font(.playfair(embedded ? WorkspaceLayout.chapterHeadingSize : Theme.fontDisplayXL))
                                            .foregroundColor(Theme.bibleText)
                                        if embedded {
                                            Rectangle().fill(Theme.borderGoldDim).frame(height: 1)
                                                .padding(.top, Theme.spacingSM)
                                                .accessibilityHidden(true)
                                        }
                                    }
                                    .id("chapterTop")
                                    .padding(.horizontal, Theme.spacingLG)
                                    .padding(.top, Theme.spacingMD)
                                    .padding(.bottom, Theme.spacingLG)

                                    // Verse list
                                    let runs = chapterRuns()
                                    let counts = badgeCounts
                                    ForEach(vm.verses, id: \.num) { v in
                                        verseRow(v, runs: runs, friendCount: counts[v.num] ?? 0)
                                    }
                                }
                                // End-of-chapter room: the last lines scroll fully above the floating tab bar.
                                .padding(.bottom, (friends.sheetPresented || verseSheet != nil) && !embedded ? geo.size.height * 0.7
                                         : max(60, tabBarReserve + 28))
                                .frame(maxWidth: embedded ? WorkspaceLayout.bibleColumnMaxWidth : .infinity, alignment: .leading)
                                .frame(maxWidth: .infinity, alignment: .leading)
                            }
                            .onChange(of: vm.curChapter) { _, _ in
                                proxy.scrollTo("chapterTop", anchor: .top)
                                // Task 20260914-dictation-tts: a chapter switch
                                // mid-speech must not keep reading the old
                                // chapter's text under the new chapter's UI (spec
                                // acceptance criteria) — stop rather than
                                // auto-restart for the new chapter, matching
                                // design step 1's "no separate interrupted visual
                                // state, same transition back to idle as a
                                // manual toggle-stop" note.
                                speechController.stop()
                            }
                            .onChange(of: vm.curBook) { _, _ in
                                proxy.scrollTo("chapterTop", anchor: .top)
                                // Covers switching book while staying on the same
                                // chapter number (e.g. chapter 1 → chapter 1 of a
                                // different book) — vm.curChapter's own onChange
                                // above wouldn't fire in that case since the
                                // value itself didn't change, but the underlying
                                // verse text did.
                                speechController.stop()
                            }
                            .onChange(of: pendingScrollVerse) { _, verse in
                                guard let v = verse else { return }
                                DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                                    withAnimation { proxy.scrollTo(v, anchor: .center) }
                                    selectedVerse      = v
                                    pendingScrollVerse = nil
                                }
                            }
                            .onChange(of: scrollToTopVerse) { _, verse in
                                guard let v = verse else { return }
                                DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
                                    withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.25)) {
                                        proxy.scrollTo(v, anchor: .top)
                                    }
                                    scrollToTopVerse = nil
                                }
                            }
                            .gesture(chapterTapGesture(width: geo.size.width))
                        }
                        .overlay { if selection == nil { chapterTapZoneAccessibilityMarkers(width: geo.size.width) } }
                    }
                    .opacity(contentOpacity)
                    .safeAreaInset(edge: .bottom, spacing: 0) { selectionBar }
                }

                // Drop-down nav overlay — slides in from top. Closing was
                // previously driven solely by re-tapping the nav-bar pill
                // button or by selecting a chapter below; task
                // 20260831-interaction-polish-conventions adds this app's
                // shared tap-outside-to-dismiss convention as a third way to
                // close it (the audit's sole ZStack-based custom overlay —
                // see Theme.swift's TapOutsideDismissCatcher). The catcher is
                // placed immediately BEFORE BibleNavDropdown in this same
                // ZStack so it sits behind the panel in z-order: taps on the
                // panel's own opaque/blurred content still land on the
                // panel, and only a tap elsewhere on screen reaches this
                // catcher.
                if showNavSheet {
                    TapOutsideDismissCatcher {
                        showNavSheet = false
                    }
                    .zIndex(9)

                    BibleNavDropdown(
                        books:      vm.books.isEmpty ? BibleData.bookNames : vm.books,
                        curBook:    vm.curBook,
                        curChapter: vm.curChapter,
                        chapters:   { vm.chapters(for: $0) },
                        onSelect:   { book, ch in
                            vm.setBook(book)
                            vm.setChapter(ch)
                            // Onboarding: the reader really moved to the chosen chapter.
                            OnboardingEngine.shared.report(.chapterNavigated)
                            withAnimation(reduceMotion ? nil : .spring(response: 0.3, dampingFraction: 0.9)) {
                                showNavSheet = false
                            }
                        }
                    )
                    .transition(.move(edge: .top).combined(with: .opacity))
                    .zIndex(10)
                }
            }
            // The keyboard (Ask AI in the verse sheet) must never resize the page.
            .ignoresSafeArea(.keyboard)
            // Reduce Motion (preference profile Q14.3): task
            // 20260831-interaction-polish-conventions made this panel
            // dismissible by a new gesture (tap outside), so its open/close
            // animation now honors the system Reduce Motion setting rather
            // than always spring-animating — none of this screen's other
            // pre-existing `withAnimation` calls are touched here, only the
            // ones this task's new interaction actually drives.
            .animation(reduceMotion ? nil : .spring(response: 0.3, dampingFraction: 0.9), value: showNavSheet)
            .onChange(of: showNavSheet) { _, open in if open { OnboardingEngine.shared.report(.chapterMenuOpened) } }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar(embedded ? .hidden : .visible, for: .navigationBar)
            .containerBackground(embedded ? Color.clear : Theme.bgPage, for: .navigation)
            .toolbar {
                // .sharedBackgroundVisibility(.hidden) (task
                // 20260830-bible-reader-live-fix): confirmed live (Simulator
                // screenshot, pixel-sampled) that iOS 26 wraps each toolbar
                // item's content in its own automatic Liquid Glass capsule
                // chrome regardless of what the item draws — same mechanism
                // already diagnosed and fixed for NoteDetailView's
                // Close/Edit pills (task 20260829-note-detail-toolbar-visual-fix,
                // see NotesListView.swift:1091-1105). On the leading pill this
                // produced a genuine nested double-capsule (system chrome
                // outside, this view's own `.background(Theme.gold.opacity(0.10))`
                // capsule inside); on the trailing group it was the sole
                // visible outline, since the font-size/bookmark buttons draw
                // no background of their own. Applying the modifier to the
                // `ToolbarItemGroup` as a whole (rather than splitting it
                // into two separate `ToolbarItem`s) was confirmed live to
                // remove the chrome from both children without disturbing
                // the bookmark `Menu`'s tap/presentation behavior — no
                // precedent existed either way since this is the only
                // `ToolbarItemGroup` in the codebase, so this was resolved by
                // testing rather than assumption.
                ToolbarItem(placement: .navigationBarLeading) {
                    // Book/chapter pill button (mirrors nav-pill-btn in global.css).
                    // Doubles as the panel's open/close toggle — same button opens
                    // and closes BibleNavDropdown; there is no separate in-panel
                    // close control (see BibleNavDropdown.header).
                    Button(action: {
                        withAnimation(.spring(response: 0.3, dampingFraction: 0.9)) {
                            showNavSheet.toggle()
                        }
                    }) {
                        HStack(spacing: 4) {
                            Text("\(vm.curBook) \(vm.curChapter)")
                                .font(.inter(Theme.fontSM))
                                .foregroundColor(Theme.parchment)
                            Image(systemName: "chevron.down")
                                .font(.caption2)
                                .foregroundColor(Theme.gold)
                        }
                        .padding(.horizontal, Theme.spacingMD)
                        .padding(.vertical, 6)
                        .background(Theme.gold.opacity(0.10))
                        .clipShape(Capsule())
                    }
                    .onboardingAnchor(.chapterTitle)
                    .accessibilityLabel("Navigate to book and chapter")
                }
                .suppressAutomaticGlassChrome()
                ToolbarItemGroup(placement: .navigationBarTrailing) {
                    // Font size cycle (Small → Medium → Large → X-Large → loop)
                    Button(action: cycleFontSize) {
                        Image(systemName: "textformat.size")
                            .foregroundColor(Theme.gold)
                    }
                    .accessibilityLabel("Change font size: current \(Theme.bibleFontLabels[fontSizeIndex])")

                    // Bookmark menu
                    Menu {
                        Button(action: {
                            vm.persistToggleBookmark(userId: appState.currentUser?.user_id ?? "")
                        }) {
                            Label(vm.isBookmarked() ? "Remove Bookmark" : "Add Bookmark",
                                  systemImage: vm.isBookmarked() ? "bookmark.slash" : "bookmark")
                        }
                        Menu("View Bookmarks") {
                            if vm.bookmarks.isEmpty {
                                Text("No bookmarks yet")
                            } else {
                                let sorted = vm.bookmarks.keys.sorted()
                                    .map { FSBookmark.from(key: $0, label: vm.bookmarks[$0] ?? "") }
                                ForEach(sorted, id: \.id) { bm in
                                    Button("\(bm.book) \(bm.chapter)") {
                                        vm.setBook(bm.book)
                                        vm.setChapter(bm.chapter)
                                    }
                                }
                            }
                        }
                    } label: {
                        Image(systemName: vm.isBookmarked() ? "bookmark.fill" : "bookmark")
                            .foregroundColor(vm.isBookmarked() ? Theme.gold : Theme.parchment)
                    }
                    .accessibilityLabel("Bookmark options")

                    // Dictation / read-aloud (task 20260914-dictation-tts).
                    // Appended last, after the bookmark Menu, per design step
                    // 1's spec — reading order becomes font-size → bookmark →
                    // dictate, least disruptive to the existing layout.
                    // Plain Image(systemName:) idiom matching the two buttons
                    // above (no pill/background — this screen's toolbar has
                    // no pill idiom of its own); toggle-color pattern mirrors
                    // the bookmark button (parchment idle / gold speaking)
                    // rather than the font-size button's static gold, since
                    // dictation, like bookmark, is a two-state toggle, not a
                    // cycling control.
                    Button(action: toggleDictation) {
                        Image(systemName: isSpeakingChapter ? "speaker.wave.2.fill" : "speaker.wave.2")
                            .symbolEffect(.variableColor.iterative, isActive: isSpeakingChapter && !reduceMotion)
                            .contentTransition(reduceMotion ? .identity : .symbolEffect(.replace))
                            .foregroundColor(isSpeakingChapter ? Theme.gold : Theme.parchment)
                    }
                    .accessibilityLabel(isSpeakingChapter ? "Stop reading" : "Read chapter aloud")
                }
                .suppressAutomaticGlassChrome()
            }
            }
        }
        // No pull-to-refresh on this screen (task
        // 20260831-interaction-polish-conventions audit, resolving the
        // spec's open question on refresh applicability): the verse content
        // itself comes from a bundled bible.json in the app bundle, not a
        // network-synced feed with a "new data since cache" concept — an
        // overscroll here would just re-render the same static chapter text.
        // The only network-synced data on this screen (highlights,
        // bookmarks) already updates optimistically on every write via
        // vm.persistHighlight/persistToggleBookmark, with no batch "reload"
        // a pull gesture would meaningfully trigger. No keyboard-dismiss
        // wiring either — this screen has no text input of its own.
        .modifier(ReaderHighlightsModifier(reader: self, vm: vm, friends: friends, appState: appState))
        .modifier(VerseActionSheetModifier(reader: self, vm: vm))
        // Task 20261228: one-time verse-menu offer, docked above the tab bar.
        .modifier(VerseTourOfferDock(embedded: embedded, hidden: verseSheet != nil || selection != nil))
        .task {
            vm.onRangeChanged = { [weak vm, weak notesVM] keys in
                guard let vm else { return }
                notesVM?.mirrorHighlights(keys, colors: vm.highlights, passages: vm.passageIds)
            }
            if let uid = appState.currentUser?.user_id {
                await vm.load(service: appState.service, userId: uid)
            }
            // Lazy bible.json decode (Critical C2): this is the one and only
            // trigger point for it — deliberately not part of vm.load() above
            // or StartupCoordinator's preload race, so the 4.2MB parse only
            // happens once this screen (the Bible tab) has actually appeared.
            await vm.loadBibleContent()
            // A pendingBibleNav set before this tab was first mounted (TabView
            // lazy-mounts) never triggers the onChange below, so consume it
            // here once the chapter content (and its ScrollViewReader) exists.
            if appState.pendingBibleNav != nil {
                try? await Task.sleep(nanoseconds: 250_000_000)
                consumePendingBibleNav()
            }
        }
        // Task 20261114-activity-calendar: after a short hold on one chapter, tell
        // the server "read the Bible today" (day only, no chapter sent). The id
        // restarts the hold on every chapter change; leaving the screen cancels it.
        .task(id: "\(vm.curBook)-\(vm.curChapter)") {
            if bibleReadSignal == nil, let net = appState.service as? NetworkService {
                bibleReadSignal = BibleReadSignal { try await net.recordBibleDay() }
            }
            await bibleReadSignal?.chapterHeld()
        }
        // Task 20260914-dictation-tts: stops playback when this screen
        // itself leaves the view hierarchy — fires on every tab switch away
        // from the Bible tab (this screen's own `.task`-once/hasLoadedOnce
        // guard above already relies on onAppear/onDisappear firing on each
        // tab switch, not just first mount, so this is the same mechanism
        // ChatThreadView.swift's onDisappear cleanup uses).
        .onDisappear {
            speechController.stop()
        }
        .onChange(of: appState.pendingBibleNav) { _, target in
            guard target != nil else { return }
            consumePendingBibleNav()
        }
        // Share sheet for the action sheet / VoiceOver Share verse action.
        .shareSheet(item: $sharePayload)
        .chatShareSheet(item: $chatShare)
        // "Add to Note": new-note editor prefilled with the chosen verse.
        // Saves through the shared NotesViewModel (same path as NotesListView);
        // on failure the editor stays open with the inline error / upgrade
        // prompt and nothing is cached locally.
        .sheet(item: $addToNoteTarget) { draft in
            NoteEditorView(
                note: nil,
                noteId: nil,
                isReadOnly: false,
                initialVerse: VerseRef(book: draft.book, chapter: draft.chapter, verse: draft.verse),
                initialBodyHTML: VerseNotePrefill.html(book: draft.book, chapter: draft.chapter,
                                                       verse: draft.verse, text: draft.text)
            ) { saved in
                let uid = appState.currentUser?.user_id ?? ""
                let ok = await notesVM.saveNote(saved, editingId: nil, userId: uid,
                                                authorUsername: appState.currentUser?.username ?? "")
                if ok { return nil }
                return notesVM.failedSaveMessage()
            }
        }
        // Full 10-emoji picker (task 20261009-verse-reactions), opened from "More reactions".
        .sheet(isPresented: Binding(
            get: { moreReactionsVerse != nil },
            set: { if !$0 { moreReactionsVerse = nil } }
        )) {
            if let verse = moreReactionsVerse {
                ReactionPickerSheet(emojis: VerseReactionEmoji.allEmoji,
                                    selected: selectedReactionSet(verse)) { react(verse: verse, emoji: $0) }
                    .presentationDetents([.medium])
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .fsOpenSubscriptionPlans)) { _ in
            // An open note editor with a draft stays (it shows the Account over itself).
            if !appState.unsavedNoteEditorActive { addToNoteTarget = nil }
        }
        .alert("Save Failed", isPresented: Binding(
            get: { vm.saveError != nil },
            set: { if !$0 { vm.saveError = nil } }
        )) {
            Button("OK") { vm.saveError = nil }
        } message: {
            Text(vm.saveError ?? "")
        }
    }

    // Task 20260914-dictation-tts: speaks the current book/chapter's verse
    // text only — vm.verses is already scoped to the currently-displayed
    // chapter (see BibleViewModel.setChapter), never the whole book.
    // Verses are concatenated in order with a space so consecutive verses
    // don't run together without a pause; per-verse numbers/highlighting
    // are visual-only and intentionally not spoken (out of scope — no
    // verse-by-verse tracked playback per the intake spec).
    private func toggleDictation() {
        let text = vm.verses.map(\.text).joined(separator: " ")
        speechController.toggle(text, source: Self.dictationSource)
    }

    /// Verse reactions are shown only when the `verse_reactions` flag is on (capabilities).
    var reactionsOn: Bool { appState.capabilities.isEnabled(VerseReactionEmoji.flagName) }

    private func selectedReactionSet(_ verse: Int) -> Set<String> {
        vm.reaction(verse: verse).map { [$0] } ?? []
    }

    func react(verse: Int, emoji: String) {
        vm.persistReaction(verse: verse, emoji: emoji, userId: appState.currentUser?.user_id ?? "")
    }

    private func verseAccessibilityLabel(_ num: Int, _ text: String, run: HighlightRun? = nil) -> String {
        var label = "Verse \(num): \(text)"
        if reactionsOn, let emoji = vm.reaction(verse: num) {
            label += ", reacted with \(VerseReactionEmoji.name(for: emoji))"
        } else if vm.isHighlighted(verse: num) != nil {
            label += ", highlighted"
        }
        if passagesOn, let run, run.isPassage {
            label += ", part of passage \(run.book) \(run.chapter):\(run.start) to \(run.end)"
        }
        return label
    }

    @ViewBuilder
    private func verseRow(_ v: (num: Int, text: String), runs: [Int: HighlightRun], friendCount: Int) -> some View {
        let run = runs[v.num]
        VerseRow(
            num:           v.num,
            text:          v.text,
            fontSize:      fontSize,
            highlightHex:  vm.isHighlighted(verse: v.num),
            isSelected:    selection == nil ? selectedVerse == v.num : selection?.range.contains(v.num) == true,
            reactionEmoji: reactionsOn ? vm.reaction(verse: v.num) : nil,
            inlineFill:    embedded,
            decoration:    decoration(for: v.num, runs: runs),
            minHeight:     friendCount > 0 ? badgeRowHeight * max(1, fontSize / 17) : 0
        )
        .onboardingAnchor(v.num == vm.verses.first?.num ? .bibleVerses : nil)
        .background { VerseFrameProbe(verse: v.num, store: verseFrames) }
        .id(v.num)
        // Task 20260924-bible-verse-tap-select-removal: outside selection mode a
        // row has no tap gesture of its own, so taps reach the chapter-tap zones.
        // This one is enabled only while selecting verses.
        .contentShape(Rectangle())
        .gesture(TapGesture().onEnded { tapWhileSelecting(v.num) },
                 including: selection == nil ? .subviews : .all)
        // Long-press (and secondary click) opens the action sheet; off while selecting.
        .gesture(VerseLongPressGesture(
            isEnabled: selection == nil,
            onPressing: { down in
                if down { pressedVerse = v.num } else if pressedVerse == v.num { pressedVerse = nil }
            },
            onOpen: {
                UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                openVerseSheet(verse: v.num, text: v.text)
            }))
        .gesture(VerseSecondaryClickGesture(isEnabled: selection == nil) {
            openVerseSheet(verse: v.num, text: v.text)
        })
        .overlay {
            RoundedRectangle(cornerRadius: Theme.radius)
                .fill(Theme.gold.opacity(pressedVerse == v.num ? 0.12 : 0))
                .animation(reduceMotion ? nil : .easeOut(duration: 0.2), value: pressedVerse)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
        // Gold outline marks the verse the action sheet belongs to.
        .overlay {
            if verseSheet?.verse == v.num && verseSheetPage != .friends {
                RoundedRectangle(cornerRadius: Theme.radius)
                    .stroke(Theme.goldLight, lineWidth: 2)
                    .padding(.horizontal, Theme.spacingSM)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
        .accessibilityLabel(verseAccessibilityLabel(v.num, v.text, run: run))
        .accessibilityValue(selection.map { $0.range.contains(v.num) ? "selected" : "not selected" } ?? "")
        .accessibilityActions { verseAccessibilityActions(v, run: run) }
        // Above the row so it wins over the edge chapter-tap gesture.
        .overlay(alignment: .topLeading) {
            if friendCount > 0 {
                FriendCountBadge(count: friendCount, verse: v.num) { openFriends(verse: v.num) }
                    .offset(x: 2, y: fontSize * 2.05 - 12)
            }
        }
    }

    /// VoiceOver row actions: everything the action sheet offers, plus opening it.
    @ViewBuilder
    private func verseAccessibilityActions(_ v: (num: Int, text: String), run: HighlightRun?) -> some View {
        if selection != nil {
            Button("Extend selection to verse \(v.num)") { extendSelection(to: v.num) }
        } else {
            Button("Verse actions") { openVerseSheet(verse: v.num, text: v.text) }
            if friendsOn {
                Button("Friends' highlights for verse \(v.num)") { openFriends(verse: v.num) }
            }
            if passagesOn {
                if run?.isPassage == true {
                    Button("Adjust passage from verse \(v.num)") { beginSelection(verse: v.num) }
                } else {
                    Button("Select verses from \(v.num)") { beginSelection(verse: v.num) }
                }
            } else {
                ForEach(Theme.highlightHex, id: \.self) { hex in
                    Button("Highlight verse \(v.num) \(HighlightColor.name(hex).lowercased())") {
                        vm.persistHighlight(verse: v.num, color: hex, userId: appState.currentUser?.user_id ?? "")
                    }
                }
                if vm.isHighlighted(verse: v.num) != nil {
                    Button("Clear highlight from verse \(v.num)") {
                        vm.persistClearHighlight(verse: v.num, userId: appState.currentUser?.user_id ?? "")
                    }
                }
            }
            Button("Copy verse \(v.num)") { copyVerse(text: v.text) }
            Button("Add verse \(v.num) to note") { addVerseToNote(verse: v.num, text: v.text) }
            Button("Share verse \(v.num)") { shareVerse(verse: v.num, text: v.text) }
            if verseAskAvailable {
                Button("Ask AI about verse \(v.num)") { openVerseSheet(verse: v.num, text: v.text, page: .ask) }
            }
            if appState.capabilities.sharedObjectsEnabled {
                Button("Send verse \(v.num) in chat") { sendVerseInChat(verse: v.num, text: v.text) }
            }
            if reactionsOn {
                reactionAccessibilityActions(
                    emojis: VerseReactionEmoji.quick,
                    selected: selectedReactionSet(v.num),
                    onPick: { react(verse: v.num, emoji: $0) },
                    onMore: { moreReactionsVerse = v.num })
                if vm.reaction(verse: v.num) != nil {
                    Button("Remove reaction from verse \(v.num)") {
                        vm.persistRemoveReaction(verse: v.num, userId: appState.currentUser?.user_id ?? "")
                    }
                }
            }
        }
    }

    func copyVerse(text: String) {
        UIPasteboard.general.string = text
        UINotificationFeedbackGenerator().notificationOccurred(.success)
    }

    func addVerseToNote(verse: Int, text: String) {
        let draft = VerseNoteDraft(book: vm.curBook, chapter: vm.curChapter, verse: verse, text: text)
        // iPad workspace: edit inline in the Notes panel; iPhone keeps the sheet.
        if embedded { appState.pendingNoteDraft = draft } else { addToNoteTarget = draft }
    }

    /// Opens the recipient picker; the server rebuilds the verse text (WEB) on send.
    func sendVerseInChat(verse: Int, text: String) {
        chatShare = ChatShareDraft(payload: .verse(book: vm.curBook, chapter: vm.curChapter, verse: verse, text: text))
    }

    /// Opens the share sheet with reference + verse text + a link that opens the verse.
    func shareVerse(verse: Int, text: String) {
        sharePayload = SharePayloads.verse(book: vm.curBook, chapter: vm.curChapter, verse: verse, text: text)
    }

    private func cycleFontSize() {
        fontSizeIndex = (fontSizeIndex + 1) % Theme.bibleFontSizes.count
    }

    private func changeChapter(forward: Bool) {
        withAnimation(.easeInOut(duration: 0.12)) { contentOpacity = 0 }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) {
            if forward { vm.nextChapter() } else { vm.prevChapter() }
            withAnimation(.easeInOut(duration: 0.18)) { contentOpacity = 1 }
        }
    }

    // Task 20260923-bible-tap-chapter-nav: replaced the previous
    // DragGesture(minimumDistance: 30, ...) swipe with left/right tap
    // zones, reusing changeChapter(forward:) unchanged (same
    // .easeInOut cross-fade, same nextChapter()/prevChapter() boundary
    // logic). Originally laid down as a `.background` of the verse
    // ScrollView — task 20260923-bible-tap-nav-not-working found that
    // wiring never actually worked (see the comment above this screen's
    // `body` GeometryReader for the root cause) and replaced it with the
    // `.gesture(...)`-on-the-ScrollView-itself approach below.
    //
    // Zone width: 30% of `width` per edge, leaving a 40% neutral middle
    // band that intentionally triggers no chapter change at all — this
    // is where verse text is most likely to sit, so a near-miss verse
    // tap doesn't fall through and misfire a chapter change. Confirmed
    // live in Simulator (iPhone 16 / iPhone SE widths) that 30% per
    // side is a comfortable page-turn target without needing to aim at
    // the literal screen edge, and that the reading column's own
    // margins (Theme.spacingLG) keep the neutral band clear of verse
    // text at the smallest supported width too.
    //
    // Explicitly guarded by `!showNavSheet`: TapOutsideDismissCatcher
    // already renders above this ZStack layer (zIndex 9) and, being a
    // full-screen sibling rather than something attached behind another
    // interactive view, correctly intercepts those taps first regardless
    // — but this mirrors the old DragGesture's own
    // `guard !showNavSheet else { return }` so the
    // no-chapter-change-under-the-open-dropdown behavior stays explicit
    // rather than incidental.
    private func chapterTapGesture(width: CGFloat) -> some Gesture {
        SpatialTapGesture()
            .onEnded { value in
                // A long-press that opened the verse sheet must not also turn the page on release.
                guard !showNavSheet, selection == nil, verseSheet == nil, verseAfterFriends == nil,
                      width > 0 else { return }
                let x = value.location.x
                if x < width * 0.3 {
                    changeChapter(forward: false)
                } else if x > width * 0.7 {
                    changeChapter(forward: true)
                }
                // Middle 40% is the intentional neutral band above — no
                // chapter change.
            }
    }

    // Q14.1/Q14.2 (accessibility): these zones aren't a VoiceOver user's
    // primary path to navigate chapters — BibleNavDropdown (the
    // book/chapter picker) already satisfies that — but each zone still
    // carries its own label/hint/button trait rather than being a
    // silent gesture-only region, matching the original tap-zone design.
    //
    // `.allowsHitTesting(false)` on the whole HStack keeps these markers
    // fully transparent to real touches, so they can never re-introduce
    // the background-behind-ScrollView bug above (touches pass straight
    // through to whatever's underneath, chapterTapGesture included) and
    // never shadow VerseRow's own tap/long-press either. VoiceOver still
    // finds them: it navigates by the accessibility tree's frame/action
    // metadata rather than by UIKit touch hit-testing, so it isn't
    // subject to the same front-to-back rule that broke real touches —
    // confirmed by this project's TapOutsideDismissCatcher precedent
    // (Theme.swift), which is also `.accessibilityHidden` yet coexists
    // fine, and by `.accessibilityAction` being the documented way to
    // wire a VoiceOver double-tap to a view that carries no gesture of
    // its own.
    private func chapterTapZoneAccessibilityMarkers(width: CGFloat) -> some View {
        HStack(spacing: 0) {
            Color.clear
                .frame(width: width * 0.3)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Previous chapter")
                .accessibilityHint("Goes back to the previous chapter")
                .accessibilityAddTraits(.isButton)
                .accessibilityAction { changeChapter(forward: false) }

            Color.clear
                .frame(maxWidth: .infinity)

            Color.clear
                .frame(width: width * 0.3)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Next chapter")
                .accessibilityHint("Advances to the next chapter")
                .accessibilityAddTraits(.isButton)
                .accessibilityAction { changeChapter(forward: true) }
        }
        .allowsHitTesting(false)
    }
}

// ── Verse row ─────────────────────────────────────────────────────────────────
struct VerseRow: View {
    let num:          Int
    let text:         String
    let fontSize:     CGFloat
    let highlightHex: String?
    let isSelected:   Bool
    var reactionEmoji: String? = nil
    /// iPad/embedded only: paint the highlight as an inline, text-hugging fill
    /// (continuous across wrapped lines, square edges) instead of a row band.
    var inlineFill: Bool = false
    /// Passage joining, selection and focus outline (task 20261227).
    var decoration = VerseRowDecoration()
    /// Room for the friends' count badge on one-line verses.
    var minHeight: CGFloat = 0

    @ScaledMetric(relativeTo: .body) private var badgeSize: CGFloat = 20
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var badgeShown = false

    /// Highlight hex to paint inline (iPad path only); nil otherwise.
    private var inlineHex: String? {
        guard inlineFill, let hex = highlightHex,
              !(reactionEmoji != nil && hex.uppercased() == VerseReactionEmoji.neutralColor) else { return nil }
        return hex
    }

    private var verseText: AttributedString {
        var a = AttributedString(text)
        if let hex = inlineHex { a.backgroundColor = Color(hex: hex).opacity(0.22) }
        return a
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 4) {
            // Verse number (mirrors .vnum in CSS)
            Text("\(num)")
                .font(.inter(fontSize * 0.60, weight: .semibold))
                .foregroundColor(Theme.gold)
                .baselineOffset(6)
                .frame(minWidth: 24, alignment: .trailing)
                .accessibilityHidden(true)

            // Verse text
            Text(verseText)
                .font(.inter(fontSize))
                .foregroundColor(Theme.bibleText)
                .lineSpacing(fontSize * (inlineHex != nil ? 0.30 : 0.55))
                .frame(maxWidth: .infinity, alignment: .leading)

            // Reaction badge (task 20261009-verse-reactions): decorative; the
            // spoken label is on the row and removal is via the menu.
            if let emoji = reactionEmoji {
                Text(emoji)
                    .font(.system(size: badgeSize))
                    .scaleEffect(reduceMotion || badgeShown ? 1 : 0.8)
                    .accessibilityHidden(true)
                    .onAppear {
                        if reduceMotion { badgeShown = true }
                        else { withAnimation(.easeOut(duration: 0.18)) { badgeShown = true } }
                    }
                    .onDisappear { badgeShown = false }
            }
        }
        .padding(.horizontal, Theme.spacingLG)
        .padding(.vertical, 6)
        .frame(minHeight: minHeight > 0 ? minHeight : nil, alignment: .top)
        .background {
            // Emoji-only reactions store the neutral grey sentinel; never tint it.
            if inlineHex == nil, let hex = highlightHex,
               !(reactionEmoji != nil && hex.uppercased() == VerseReactionEmoji.neutralColor) {
                // iPhone row band: one passage reads as one rounded block.
                let top: CGFloat = decoration.inPassage && !decoration.joinsPrevious ? 10 : 0
                let bottom: CGFloat = decoration.inPassage && !decoration.joinsNext ? 10 : 0
                UnevenRoundedRectangle(topLeadingRadius: top, bottomLeadingRadius: bottom,
                                       bottomTrailingRadius: bottom, topTrailingRadius: top)
                    .fill(Color(hex: hex).opacity(0.28))
                    .padding(.top, decoration.insetTop ? 2 : 0)
                    .padding(.bottom, decoration.insetBottom ? 2 : 0)
            } else if isSelected && inlineHex == nil {
                Theme.gold.opacity(0.10)
            }
        }
        // iPad inline fill: a continuous bar marks the joined shape.
        .overlay(alignment: .leading) {
            if inlineHex != nil, decoration.inPassage, let hex = highlightHex {
                let top: CGFloat = decoration.joinsPrevious ? 0 : 1.5
                let bottom: CGFloat = decoration.joinsNext ? 0 : 1.5
                UnevenRoundedRectangle(topLeadingRadius: top, bottomLeadingRadius: bottom,
                                       bottomTrailingRadius: bottom, topTrailingRadius: top)
                    .fill(Color(hex: hex))
                    .frame(width: 3)
                    .padding(.top, decoration.joinsPrevious ? 0 : 8)
                    .padding(.bottom, decoration.joinsNext ? 0 : 8)
                    .padding(.leading, 5)
                    .accessibilityHidden(true)
            }
        }
        .overlay {
            if decoration.outline {
                RunOutline(top: decoration.outlineTop, bottom: decoration.outlineBottom)
                    .stroke(Theme.goldLight.opacity(0.75), lineWidth: 1.5)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
    }
}

// ── Drop-down nav overlay (replaces sheet — slides in from top) ───────────────
// Concept B — single-column drill-down: Step 1 is a full-width OT/NT-grouped
// book list with a testament pill jump; tapping a book advances (local
// @State, never a NavigationStack push, so back/close stay predictable and
// never fight the hardware/system back gesture) to Step 2, a full-width
// chapter grid for that book. Only a chapter tap calls `onSelect` and closes
// the panel — matching the prior two-pane behavior where a book tap alone
// never selected a passage. See design-notes.md §3.
struct BibleNavDropdown: View {
    let books:      [String]
    let curBook:    String
    let curChapter: Int
    let chapters:   (String) -> Int
    let onSelect:   (String, Int) -> Void

    private enum Step {
        case bookList
        case chapterGrid(String)
    }

    private enum Testament: Equatable {
        case old, new
    }

    @State private var step: Step = .bookList
    @State private var activeTestament: Testament

    init(books: [String], curBook: String, curChapter: Int,
         chapters: @escaping (String) -> Int,
         onSelect: @escaping (String, Int) -> Void) {
        self.books      = books
        self.curBook    = curBook
        self.curChapter = curChapter
        self.chapters   = chapters
        self.onSelect   = onSelect
        _activeTestament = State(initialValue: BibleData.oldTestament.contains(curBook) ? .old : .new)
    }

    var body: some View {
        VStack(spacing: 0) {
            // Step 1 (book list) has no header bar at all (task 20260830-
            // bible-nav-select-passage-removal): the panel opens directly
            // into the OT/NT toggle/book list, flush against the panel's
            // rounded top edge, with no "Select Passage" label, no empty
            // chrome strip, and no divider standing in for it. Step 2 keeps
            // its "‹ Back  <Book>" header + divider exactly as shipped.
            switch step {
            case .bookList:
                bookListStep
            case .chapterGrid(let book):
                header(for: book)
                Divider().background(Theme.borderGoldFaint)
                chapterGridStep(for: book)
            }
        }
        // Translucent, strongly-blurred panel (task 20260830-bible-nav-dropdown-
        // blur, replacing the prior opaque Theme.widgetBg fill): `.ultraThinMaterial`
        // gives a real backdrop blur of the verse content scrolled behind the
        // open panel -- confirmed live as the material with the most visible,
        // clearly-blurred-not-opaque signal of the options tried here (an
        // earlier `.regularMaterial` pass, and this same `.ultraThinMaterial`
        // layered under too strong a tint, both measured as reading fully
        // opaque live via pixel-correlation against real scrolled verse
        // content -- see this task's testing-gate bounce history). `Theme.
        // panelGlassTint` sits in front of it, at a low 0.14 opacity (down
        // from an initial 0.35 that, live-measured, compounded with
        // `.ultraThinMaterial`'s own dark-mode opacity into a near-fully-
        // opaque composite -- correlation with the true backdrop was
        // measured at -0.20, i.e. none), so the result still lands in the
        // app's warm dark tone (not the material's default cool grey) and
        // gives a small opacity floor for the panel's own text, without
        // swallowing the material's blur signal. This is the *only* blur
        // layer in the panel — the two inner-step backgrounds below are
        // dropped to `.clear` rather than stacking a second blur, per this
        // codebase's documented "second stacked blur reads muddy" precedent
        // (20260826-glass-verse-selector-messages).
        .background(Theme.panelGlassTint)
        .background(.ultraThinMaterial)
        .clipShape(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
        )
        .shadow(color: .black.opacity(0.55), radius: 24, x: 0, y: 10)
        .padding(.horizontal, 0)
        .frame(maxHeight: 430)
    }

    // ── Header bar — "‹ Back  <Book>" on Step 2 only. Step 1 (book list) has
    // no header bar (see body: task 20260830-bible-nav-select-passage-
    // removal removed the "Select Passage" label along with the bar itself,
    // rather than just blanking its text). No in-panel close control: the
    // nav-bar pill button that opened the panel is also what closes it
    // (BibleReaderView's toolbar Button), so this header only needs to carry
    // Step 2's back-navigation chrome.
    @ViewBuilder
    private func header(for book: String) -> some View {
        // Book name is truly centered via ZStack overlay (rather than
        // a leading Back + trailing Spacer, which would skew it left
        // by roughly half the Back button's width) now that there's
        // no trailing "x" to balance against on the other side.
        ZStack {
            Text(book)
                .font(.inter(Theme.fontSM))
                .foregroundColor(Theme.goldLight)

            HStack {
                Button(action: {
                    withAnimation(.easeOut(duration: 0.18)) { step = .bookList }
                }) {
                    HStack(spacing: 2) {
                        Image(systemName: "chevron.left")
                            .font(.subheadline.weight(.semibold))
                        Text("Back")
                            .font(.inter(Theme.fontSM))
                    }
                    .foregroundColor(Theme.goldLight)
                    .frame(minHeight: 44)
                }
                .accessibilityLabel("Back to book list")
                Spacer()
            }
        }
        .padding(.horizontal, Theme.spacingMD)
        .padding(.vertical, Theme.spacingSM)
        // Header gets its own near-opaque chrome strip (Theme.widgetBg,
        // task 20260830-bible-nav-dropdown-blur second pass) rather than
        // inheriting the outer panel's translucent .ultraThinMaterial +
        // low-opacity Theme.panelGlassTint. Once the outer panel's tint was
        // lowered (0.35 -> 0.14) to actually fix the "reads fully opaque"
        // defect, a worst-case check (real backdrop content -- e.g. a
        // bright highlighted verse -- scrolled directly behind the header)
        // showed goldLight header/back/book-name text could drop as low as
        // ~3.5-3.8:1, back under the AA floor, since that text has no solid
        // backing of its own. Rather than raising the whole panel's tint
        // again (which is what caused the original opacity bug), this gives
        // just the header row a small solid strip -- the same "chrome bar
        // stays solid, scrollable content stays glass" split iOS itself
        // uses for translucent nav bars -- so header legibility no longer
        // depends on whatever's scrolled behind the panel, while the book
        // list / chapter grid below keeps the genuine, live-verified
        // translucent blur.
        .background(Theme.widgetBg)
    }

    // ── Step 1 — full-width, scrollable, OT/NT-grouped book list ─────────────
    private var bookListStep: some View {
        ScrollViewReader { proxy in
            VStack(spacing: 0) {
                testamentToggle { testament in
                    let target = testament == .old ? BibleData.oldTestament.first : BibleData.newTestament.first
                    if let target {
                        withAnimation { proxy.scrollTo(target, anchor: .top) }
                    }
                }
                .padding(.horizontal, Theme.spacingMD)
                .padding(.top, Theme.spacingSM)
                .padding(.bottom, Theme.spacingXS)

                ScrollView(.vertical, showsIndicators: false) {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        sectionLabel("Old Testament")
                        ForEach(BibleData.oldTestament, id: \.self) { bookRow($0) }
                        sectionLabel("New Testament")
                        ForEach(BibleData.newTestament, id: \.self) { bookRow($0) }
                    }
                }
                // Always re-centers on curBook (not whatever was last drilled
                // into) — fires on first appear and again whenever Step 1
                // re-shows after backing out of Step 2, per design-notes.md §3.
                .onAppear { proxy.scrollTo(curBook, anchor: .center) }
            }
        }
        // Dropped from Theme.islandBg to .clear: this step is layered on top
        // of the outer panel's new translucent/blurred background (see
        // body's .background(Theme.panelGlassTint)/.ultraThinMaterial above);
        // keeping an opaque fill here would re-obscure the blurred backdrop
        // for this step's entire visible area.
        .background(Color.clear)
    }

    // ── OT/NT pill segmented control — scroll-jump only, not a filter, modeled
    // on ChatRootView.scopeToggle / NotesListView.toggleSegment (design-notes.md §1).
    private func testamentToggle(onJump: @escaping (Testament) -> Void) -> some View {
        HStack(spacing: 4) {
            testamentSegment(.old, "Old Testament", onJump: onJump)
            testamentSegment(.new, "New Testament", onJump: onJump)
        }
        .padding(5)
        .background(
            Capsule().fill(Theme.parchment.opacity(0.07))
                .overlay(Capsule().stroke(Theme.parchment.opacity(0.13), lineWidth: 1))
        )
    }

    private func testamentSegment(_ testament: Testament, _ label: String, onJump: @escaping (Testament) -> Void) -> some View {
        let isActive = activeTestament == testament
        return Button(action: {
            withAnimation(.spring(response: 0.28, dampingFraction: 0.85)) { activeTestament = testament }
            onJump(testament)
        }) {
            Text(label)
                .font(.system(size: 14.5, weight: .heavy))
                .foregroundColor(isActive ? Color(hex: "#24170A") : Theme.textSecondary)
                .frame(maxWidth: .infinity, minHeight: 44)
                .background(
                    isActive
                        ? LinearGradient(colors: [Color(hex: "#D4922A"), Color(hex: "#EDAB3C")], startPoint: .leading, endPoint: .trailing)
                        : LinearGradient(colors: [.clear, .clear], startPoint: .leading, endPoint: .trailing)
                )
                .clipShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
        .accessibilityAddTraits(isActive ? .isSelected : [])
    }

    @ViewBuilder
    private func sectionLabel(_ title: String) -> some View {
        Text(title)
            .font(.inter(Theme.fontXXS)).tracking(3)
            .textCase(.uppercase)
            .foregroundColor(Theme.gold.opacity(0.45))
            .padding(.horizontal, Theme.spacingMD)
            .padding(.top, Theme.spacingMD)
            .padding(.bottom, Theme.spacingXS)
    }

    // Full-width row — trailing chevron signals drill-down; tapping advances
    // to Step 2 for this book and does NOT call onSelect (matching current
    // behavior where a book tap alone never selects a passage).
    @ViewBuilder
    private func bookRow(_ book: String) -> some View {
        let isCurrent = curBook == book
        Button(action: {
            withAnimation(.easeOut(duration: 0.18)) { step = .chapterGrid(book) }
        }) {
            HStack(spacing: Theme.spacingSM) {
                // isCurrent text/star: dark ink-on-solid-gold (task 20260830-
                // bible-nav-dropdown-blur) rather than the prior gold-text-on-
                // faint-gold-tint -- that combo's contrast depended on sitting
                // over a near-opaque near-black panel; against this panel's
                // new translucent/blurred background, gold-on-gold(0.16) can
                // dip well below AA whenever bright content is behind it.
                // Reuses this same file's existing dark-ink-on-gold-gradient
                // pattern (testamentSegment's isActive segment, above) so
                // legibility here no longer depends on the backdrop at all.
                Text(book)
                    .font(.inter(Theme.fontBody))
                    .foregroundColor(isCurrent ? Color(hex: "#24170A") : Theme.parchment.opacity(0.85))
                Spacer()
                if isCurrent {
                    Image(systemName: "star.fill")
                        .font(.caption2)
                        .foregroundColor(Color(hex: "#24170A"))
                }
                Image(systemName: "chevron.right")
                    .font(.caption)
                    .foregroundColor(Theme.parchment.opacity(0.35))
            }
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .padding(.horizontal, Theme.spacingMD)
            .padding(.vertical, 7)
            .background(isCurrent ? Theme.gold.opacity(0.85) : Color.clear)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .id(book)
        .accessibilityLabel(isCurrent ? "\(book), current book" : book)
        .accessibilityAddTraits(isCurrent ? .isSelected : [])
    }

    // ── Step 2 — full-width chapter grid for the drilled-into book ───────────
    @ViewBuilder
    private func chapterGridStep(for book: String) -> some View {
        let count = max(1, chapters(book))
        ScrollView(.vertical, showsIndicators: false) {
            VStack(alignment: .leading, spacing: Theme.spacingSM) {
                Text("\(book.uppercased()) — \(count) CHAPTER\(count == 1 ? "" : "S")")
                    .font(.inter(Theme.fontXXS)).tracking(4)
                    .foregroundColor(Theme.gold.opacity(0.55))
                    .padding(.bottom, Theme.spacingXS)

                // Full-width step grows column count from the old fixed
                // 2-pane 4-column grid to 5, per design-notes.md §3.
                LazyVGrid(
                    columns: Array(repeating: .init(.flexible(), spacing: 10), count: 5),
                    spacing: 10
                ) {
                    ForEach(1...count, id: \.self) { ch in
                        let isActive = book == curBook && ch == curChapter
                        Button(action: { onSelect(book, ch) }) {
                            // Same dark-ink-on-solid-gold swap as bookRow's
                            // isCurrent treatment above, for the same reason:
                            // gold-on-gold(0.20) loses too much contrast once
                            // this panel is a translucent/blurred surface
                            // instead of a near-opaque one.
                            Text("\(ch)")
                                .font(.inter(Theme.fontHeading))
                                .foregroundColor(isActive ? Color(hex: "#24170A") : Theme.parchment.opacity(0.85))
                                .frame(maxWidth: .infinity, minHeight: 44)
                                .background(isActive ? Theme.gold.opacity(0.85) : Color.clear)
                                .clipShape(RoundedRectangle(cornerRadius: Theme.radiusSM))
                        }
                        .accessibilityLabel(isActive ? "Chapter \(ch), current chapter" : "Chapter \(ch)")
                        .accessibilityAddTraits(isActive ? .isSelected : [])
                    }
                }
            }
            .padding(Theme.spacingMD)
        }
        // Dropped from Theme.widgetBg to .clear — same reasoning as
        // bookListStep above: avoid re-opaquing over the outer panel's
        // translucent/blurred background.
        .background(Color.clear)
    }
}

// ── Static Bible content for mock ────────────────────────────────────────────
enum BibleData {
    static let johnChapterOne: [(num: Int, text: String)] = [
        (1,  "In the beginning was the Word, and the Word was with God, and the Word was God."),
        (2,  "He was in the beginning with God."),
        (3,  "All things were made through him, and without him was not any thing made that was made."),
        (4,  "In him was life, and the life was the light of men."),
        (5,  "The light shines in the darkness, and the darkness has not overcome it."),
        (6,  "There was a man sent from God, whose name was John."),
        (7,  "He came as a witness, to bear witness about the light, that all might believe through him."),
        (8,  "He was not the light, but came to bear witness about the light."),
        (9,  "The true light, which gives light to everyone, was coming into the world."),
        (10, "He was in the world, and the world was made through him, yet the world did not know him."),
        (11, "He came to his own, and his own people did not receive him."),
        (12, "But to all who did receive him, who believed in his name, he gave the right to become children of God,"),
        (13, "who were born, not of blood nor of the will of the flesh nor of the will of man, but of God."),
        (14, "And the Word became flesh and dwelt among us, and we have seen his glory, glory as of the only Son from the Father, full of grace and truth."),
        (15, "John bore witness about him, and cried out, \"This was he of whom I said, 'He who comes after me ranks before me, because he was before me.'\""),
        (16, "For from his fullness we have all received, grace upon grace."),
        (17, "For the law was given through Moses; grace and truth came through Jesus Christ."),
        (18, "No one has ever seen God; the only God, who is at the Father's side, he has made him known."),
    ]

    static let fallbackVerses: [(num: Int, text: String)] = [
        (1, "Select a chapter to begin reading."),
    ]

    static let sampleChapterCounts: [String: Int] = [
        "Genesis": 50, "Exodus": 40, "Leviticus": 27, "Numbers": 36, "Deuteronomy": 34,
        "Joshua": 24, "Judges": 21, "Ruth": 4, "1 Samuel": 31, "2 Samuel": 24,
        "1 Kings": 22, "2 Kings": 25, "Psalms": 150, "Proverbs": 31,
        "Isaiah": 66, "Jeremiah": 52, "Matthew": 28, "Mark": 16,
        "Luke": 24, "John": 21, "Acts": 28, "Romans": 16,
        "1 Corinthians": 16, "2 Corinthians": 13, "Galatians": 6, "Ephesians": 6,
        "Philippians": 4, "Colossians": 4, "Revelation": 22,
    ]

    static let oldTestament = [
        "Genesis","Exodus","Leviticus","Numbers","Deuteronomy",
        "Joshua","Judges","Ruth","1 Samuel","2 Samuel",
        "1 Kings","2 Kings","1 Chronicles","2 Chronicles",
        "Ezra","Nehemiah","Esther","Job","Psalms","Proverbs",
        "Ecclesiastes","Song of Solomon","Isaiah","Jeremiah","Lamentations",
        "Ezekiel","Daniel","Hosea","Joel","Amos","Obadiah","Jonah",
        "Micah","Nahum","Habakkuk","Zephaniah","Haggai","Zechariah","Malachi",
    ]

    static let newTestament = [
        "Matthew","Mark","Luke","John","Acts","Romans",
        "1 Corinthians","2 Corinthians","Galatians","Ephesians","Philippians","Colossians",
        "1 Thessalonians","2 Thessalonians","1 Timothy","2 Timothy","Titus","Philemon",
        "Hebrews","James","1 Peter","2 Peter","1 John","2 John","3 John","Jude","Revelation",
    ]

    static let bookNames = oldTestament + newTestament
}
