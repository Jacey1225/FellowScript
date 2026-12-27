// Bible/FriendHighlightsModel.swift -- task 20261227-joined-highlights-fellowship.
// Friends' highlights for the chapter on screen, shared by the reader, the iPhone
// Fellowship sheet and the iPad Highlights panel. Memory only. Hidden friends are
// a device-local viewer preference (not a block). A failed load is shown as an
// error, never as "nobody highlighted".

import SwiftUI
import Combine

struct FSHiddenHighlighter: Codable, Equatable, Identifiable {
    let id: String
    let username: String
}

enum FriendPanelTab: String, CaseIterable, Identifiable {
    case verse = "This verse"
    case chapter = "Chapter"
    case hidden = "Hidden"
    var id: String { rawValue }
}

/// What the reader outlines while the sheet or panel is focused on a verse.
struct FriendVerseFocus: Equatable {
    var verse: Int
    /// A friend's whole run (card tapped); nil outlines only the verse.
    var run: ClosedRange<Int>? = nil
    var friendId: String? = nil
}

@MainActor
final class FriendHighlightsModel: ObservableObject {
    enum LoadState: Equatable { case idle, loading, loaded, failed }

    @Published private(set) var friends: [FSFriendHighlights] = []
    @Published private(set) var state: LoadState = .idle
    @Published private(set) var hidden: [FSHiddenHighlighter] = []
    @Published private(set) var chapterKey = ""
    @Published var tab: FriendPanelTab = .chapter
    @Published var focus: FriendVerseFocus? = nil
    @Published var sheetPresented = false
    /// "Adjust Passage" chosen in the sheet/panel; the reader consumes it.
    @Published var adjustRequest: ClosedRange<Int>? = nil

    private var userId = ""
    private var generation = 0
    private var blockObserver: AnyCancellable?
    private var defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        blockObserver = NotificationCenter.default.publisher(for: .fsUserBlocked)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] note in
                guard let id = note.object as? String else { return }
                self?.friends.removeAll { $0.user_id == id }
            }
    }

    private var hiddenKey: String { "fs_hidden_highlighters_\(userId)" }

    private func configure(userId: String) {
        guard userId != self.userId else { return }
        clear()
        self.userId = userId
        hidden = defaults.data(forKey: hiddenKey)
            .flatMap { try? JSONDecoder().decode([FSHiddenHighlighter].self, from: $0) } ?? []
    }

    func clear() {
        generation += 1
        friends = []
        state = .idle
        chapterKey = ""
        focus = nil
        sheetPresented = false
        adjustRequest = nil
    }

    /// Refetches the chapter. A different chapter drops the old data first; a
    /// stale response is discarded.
    func load(service: DataServiceProtocol, userId: String, book: String, chapter: Int) async {
        configure(userId: userId)
        guard !userId.isEmpty else { return }
        let key = "\(book)-\(chapter)"
        if key != chapterKey {
            if !chapterKey.isEmpty, tab == .verse { tab = .chapter }
            friends = []
            focus = nil
            chapterKey = key
            state = .loading
        } else if state != .loaded {
            state = .loading
        }
        generation += 1
        let gen = generation
        do {
            let result = try await service.fetchFriendChapterHighlights(userId: userId, book: book, chapter: chapter)
            guard gen == generation else { return }
            friends = result
            state = .loaded
        } catch {
            guard gen == generation, !Task.isCancelled else { return }
            friends = []
            state = .failed
        }
    }

    var visibleFriends: [FSFriendHighlights] {
        let ids = Set(hidden.map(\.id))
        return friends.filter { !ids.contains($0.user_id) }
    }

    /// Distinct visible friends per verse (hidden excluded; the viewer never counts).
    var counts: [Int: Int] {
        var out: [Int: Int] = [:]
        for f in visibleFriends {
            for v in Set(f.highlights.map(\.verse)) { out[v, default: 0] += 1 }
        }
        return out
    }

    func hide(_ friend: FSFriendHighlights) {
        guard !hidden.contains(where: { $0.id == friend.user_id }) else { return }
        hidden.append(FSHiddenHighlighter(id: friend.user_id, username: friend.username))
        if focus?.friendId == friend.user_id { focus?.run = nil; focus?.friendId = nil }
        persistHidden()
    }

    func unhide(_ id: String) {
        hidden.removeAll { $0.id == id }
        persistHidden()
    }

    private func persistHidden() {
        defaults.set(try? JSONEncoder().encode(hidden), forKey: hiddenKey)
    }

    static func runs(of friend: FSFriendHighlights, book: String, chapter: Int, grouped: Bool) -> [HighlightRun] {
        var colors: [String: String] = [:]
        var passages: [String: String] = [:]
        for h in friend.highlights {
            let key = "\(book)-\(chapter)-\(h.verse)"
            colors[key] = h.color
            if grouped, let p = h.passage_id { passages[key] = p }
        }
        return HighlightRun.derive(colors: colors, passages: passages)
    }

    /// "Today", "Yesterday", weekday, "Last week", else "Mar 4".
    static func dayLabel(_ timestamp: String?, now: Date = Date()) -> String? {
        guard let timestamp, timestamp.count >= 10 else { return nil }
        let parser = DateFormatter()
        parser.locale = Locale(identifier: "en_US_POSIX")
        parser.dateFormat = "yyyy-MM-dd"
        guard let day = parser.date(from: String(timestamp.prefix(10))) else { return nil }
        let cal = Calendar.current
        let days = cal.dateComponents([.day], from: day, to: cal.startOfDay(for: now)).day ?? 0
        if days <= 0 { return "Today" }
        if days == 1 { return "Yesterday" }
        let out = DateFormatter()
        out.locale = Locale(identifier: "en_US_POSIX")
        if days < 7 { out.dateFormat = "EEEE"; return out.string(from: day) }
        if days < 14 { return "Last week" }
        out.dateFormat = "MMM d"
        return out.string(from: day)
    }
}
