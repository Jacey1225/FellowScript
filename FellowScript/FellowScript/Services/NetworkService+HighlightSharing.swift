// NetworkService+HighlightSharing.swift -- task 20261227-joined-highlights-fellowship.
// "Share my highlights", friends' highlights for a chapter, joined-passage writes
// and grouped highlight search.
//   GET/PUT /notes/highlight-sharing/{user}
//   GET     /notes/highlight/{user}/friends?book=&chapter=      (flag friend_highlights)
//   POST/DELETE /notes/highlight-passage/{user}                  (flag highlight_passages)

import Foundation

struct FSHighlightSharing: Decodable, Equatable {
    var share_highlights: Bool
    /// false = an existing account that has never answered; show the one-time prompt.
    var asked: Bool
}

struct FSFriendHighlightVerse: Decodable, Equatable {
    let verse: Int
    let color: String
    var emoji: String? = nil
    var timestamp: String? = nil
    var passage_id: String? = nil
}

struct FSFriendHighlights: Decodable, Equatable, Identifiable {
    let user_id: String
    let username: String
    var profile_photo_url: String? = nil
    let highlights: [FSFriendHighlightVerse]
    var id: String { user_id }
}

private struct FriendChapterResponse: Decodable { let friends: [FSFriendHighlights] }
private struct PassageWriteResponse: Decodable { let passage_id: String }

extension FSCapabilities {
    /// Friends' counts, sheet and panel. Fail closed.
    var friendHighlightsEnabled: Bool { isEnabled("friend_highlights") }
    /// Multi-verse selection, passage menu, display and grouped search. Fail closed.
    var highlightPassagesEnabled: Bool { isEnabled("highlight_passages") }
}

extension Notification.Name {
    /// Posted after a block succeeds so cached friend highlights are dropped at once.
    static let fsUserBlocked = Notification.Name("fsUserBlocked")
}

extension NetworkService {
    /// nil when the server predates the setting (404): the UI hides it.
    func fetchHighlightSharing(userId: String) async throws -> FSHighlightSharing? {
        var req = URLRequest(url: url("/notes/highlight-sharing/\(encodeURIComponent(userId))"))
        req.timeoutInterval = Self.requestTimeout
        req.cachePolicy = .reloadIgnoringLocalCacheData
        let (data, response) = try await URLSession.shared.data(for: req)
        if (response as? HTTPURLResponse)?.statusCode == 404 { return nil }
        try throwIfError(response, data)
        return try JSONDecoder().decode(FSHighlightSharing.self, from: data)
    }

    func setHighlightSharing(userId: String, share: Bool) async throws {
        _ = try await checkedRequestRaw("/notes/highlight-sharing/\(encodeURIComponent(userId))",
                                        method: "PUT", jsonObject: ["share_highlights": share])
    }

    func fetchFriendChapterHighlights(userId: String, book: String, chapter: Int) async throws -> [FSFriendHighlights] {
        let data = try await get("/notes/highlight/\(encodeURIComponent(userId))/friends?book=\(encodeURIComponent(book))&chapter=\(chapter)")
        return try JSONDecoder().decode(FriendChapterResponse.self, from: data).friends
    }

    /// Returns the new passage id.
    func saveHighlightPassage(userId: String, book: String, chapter: Int,
                              verseStart: Int, verseEnd: Int, color: String) async throws -> String {
        let data = try await checkedRequestRaw(
            "/notes/highlight-passage/\(encodeURIComponent(userId))", method: "POST",
            jsonObject: ["book": book, "chapter": chapter, "verse_start": verseStart,
                         "verse_end": verseEnd, "color": color])
        return try JSONDecoder().decode(PassageWriteResponse.self, from: data).passage_id
    }

    func removeHighlightPassage(userId: String, book: String, chapter: Int,
                                verseStart: Int, verseEnd: Int) async throws {
        var req = URLRequest(url: url(
            "/notes/highlight-passage/\(encodeURIComponent(userId))?book=\(encodeURIComponent(book))&chapter=\(chapter)&verse_start=\(verseStart)&verse_end=\(verseEnd)"))
        req.httpMethod = "DELETE"
        req.timeoutInterval = Self.requestTimeout
        let (data, response) = try await URLSession.shared.data(for: req)
        try throwIfError(response, data)
    }
}

/// Defaults for conformers without a backend (test doubles): unsupported.
extension DataServiceProtocol {
    func fetchHighlightSharing(userId: String) async throws -> FSHighlightSharing? { nil }
    func setHighlightSharing(userId: String, share: Bool) async throws {
        throw AppError.networkError("Sharing settings aren't available right now.")
    }
    func fetchFriendChapterHighlights(userId: String, book: String, chapter: Int) async throws -> [FSFriendHighlights] {
        throw AppError.networkError("Friends' highlights aren't available right now.")
    }
    func saveHighlightPassage(userId: String, book: String, chapter: Int,
                              verseStart: Int, verseEnd: Int, color: String) async throws -> String {
        throw AppError.networkError("Passages aren't available right now.")
    }
    func removeHighlightPassage(userId: String, book: String, chapter: Int,
                                verseStart: Int, verseEnd: Int) async throws {
        throw AppError.networkError("Passages aren't available right now.")
    }
    func searchHighlightPassages(userId: String, query: String, limit: Int?,
                                 cursorTimestamp: String?, cursorId: String?, cursorKey: String?) async throws -> FSHighlightSearchPage {
        try await searchHighlights(userId: userId, query: query, limit: limit,
                                   cursorTimestamp: cursorTimestamp, cursorId: cursorId, cursorKey: cursorKey)
    }
}
