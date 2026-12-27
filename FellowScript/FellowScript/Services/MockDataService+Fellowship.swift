// MockDataService+Fellowship.swift -- task 20261227-joined-highlights-fellowship.
// Test-only fixtures behind the UI-TESTING-HIGHLIGHTS launch argument (add
// UI-TESTING-HIGHLIGHTS-PROMPT for an account that hasn't answered the sharing
// question). Without the argument nothing changes.

import Foundation

extension MockDataService {
    static var isUITestingHighlights: Bool {
        ProcessInfo.processInfo.arguments.contains("UI-TESTING-HIGHLIGHTS")
    }

    static var fellowshipCapabilities: FSCapabilities {
        var features = ["friend_highlights": true, "highlight_passages": true, "chat_shared_objects": true]
        // Task 20261227-verse-action-sheet: opt-in extras for the sheet's variants.
        let args = ProcessInfo.processInfo.arguments
        if args.contains("UI-TESTING-VERSE-SHEET") {
            features["verse_reactions"] = true
            features["ask_ai_default_agent"] = true
        }
        if args.contains("UI-TESTING-PASSAGES-OFF") { features["highlight_passages"] = false }
        return FSCapabilities(features: features, exploreLink: nil, termsCurrent: true)
    }

    /// Exodus 3: verse 2 single, verses 4-6 one passage, verse 8 single.
    static let fellowshipOwnHighlights: [String: FSVerseHighlight] = [
        "Exodus-3-2": FSVerseHighlight(color: "#F5E642"),
        "Exodus-3-4": FSVerseHighlight(color: "#6DBF7E", passageId: "mine-1"),
        "Exodus-3-5": FSVerseHighlight(color: "#6DBF7E", passageId: "mine-1"),
        "Exodus-3-6": FSVerseHighlight(color: "#6DBF7E", emoji: "\u{1F64F}", passageId: "mine-1"),
        "Exodus-3-8": FSVerseHighlight(color: "#7EB8E0"),
    ]

    static var fellowshipFriends: [FSFriendHighlights] {
        let fmt = DateFormatter()
        fmt.locale = Locale(identifier: "en_US_POSIX")
        fmt.dateFormat = "yyyy-MM-dd HH:mm:ss"
        func ago(_ days: Int) -> String { fmt.string(from: Date().addingTimeInterval(-Double(days) * 86_400)) }
        func v(_ verse: Int, _ color: String, _ days: Int, emoji: String? = nil, passage: String? = nil) -> FSFriendHighlightVerse {
            FSFriendHighlightVerse(verse: verse, color: color, emoji: emoji, timestamp: ago(days), passage_id: passage)
        }
        return [
            FSFriendHighlights(user_id: "friend-maya", username: "Maya", highlights: [
                v(2, "#B07EE0", 2, emoji: "\u{1F525}", passage: "m1"),
                v(3, "#B07EE0", 2, passage: "m1"), v(4, "#B07EE0", 2, passage: "m1")]),
            FSFriendHighlights(user_id: "friend-jonah", username: "Jonah", highlights: [
                v(2, "#F5E642", 3), v(5, "#F5E642", 3, emoji: "\u{2764}\u{FE0F}")]),
            FSFriendHighlights(user_id: "friend-priya", username: "Priya", highlights: [v(2, "#7EB8E0", 9)]),
        ]
    }

    func fetchHighlightsWithReactions(userId: String) async throws -> [String: FSVerseHighlight] {
        if Self.isUITestingHighlights { return Self.fellowshipOwnHighlights }
        return try await fetchHighlights(userId: userId).mapValues { FSVerseHighlight(color: $0) }
    }

    func saveVerseReaction(userId: String, book: String, chapter: Int, verse: Int, color: String?, emoji: String) async throws {
        guard Self.isUITestingHighlights else { throw AppError.networkError("Reactions aren't available right now.") }
    }

    func fetchHighlightSharing(userId: String) async throws -> FSHighlightSharing? {
        let unanswered = ProcessInfo.processInfo.arguments.contains("UI-TESTING-HIGHLIGHTS-PROMPT")
        return FSHighlightSharing(share_highlights: !unanswered, asked: !unanswered)
    }

    func setHighlightSharing(userId: String, share: Bool) async throws {}

    func fetchFriendChapterHighlights(userId: String, book: String, chapter: Int) async throws -> [FSFriendHighlights] {
        Self.isUITestingHighlights && book == "Exodus" && chapter == 3 ? Self.fellowshipFriends : []
    }

    func saveHighlightPassage(userId: String, book: String, chapter: Int,
                              verseStart: Int, verseEnd: Int, color: String) async throws -> String {
        UUID().uuidString
    }

    func removeHighlightPassage(userId: String, book: String, chapter: Int,
                                verseStart: Int, verseEnd: Int) async throws {}

    func searchHighlightPassages(userId: String, query: String, limit: Int?,
                                 cursorTimestamp: String?, cursorId: String?, cursorKey: String?) async throws -> FSHighlightSearchPage {
        guard Self.isUITestingHighlights else { throw FSHighlightSearchError.failed("Highlight search isn't available right now.") }
        let row = FSHighlightSearchResult(
            owner_id: userId, owner_username: nil, is_self: true, key: "Exodus-3-4", book: "Exodus", chapter: 3, verse: 4,
            color: "#6DBF7E", verse_text: "When Yahweh saw that he came over to see, God called to him out of the middle of the bush, and said, \u{201C}Moses! Moses!\u{201D}",
            timestamp: nil, verse_end: 6, passage_id: "mine-1",
            emojis: [FSPassageEmoji(verse: 6, emoji: "\u{1F64F}")])
        return FSHighlightSearchPage(results: [row], hasMore: false, cursorTimestamp: nil, cursorId: nil, cursorKey: nil)
    }
}
