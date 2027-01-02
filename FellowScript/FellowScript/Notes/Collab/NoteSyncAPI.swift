// NoteSyncAPI.swift — the REST calls autosave uses (protocol doc section 9).
// They keep the status code, which the plain `saveNote` path throws away.

import Foundation

enum NoteSyncError: Error, Equatable {
    case conflict(revision: Int)
    case content(String)
    case charLimit
    case weeklyLimit(used: Int, limit: Int)
    case forbidden
    case deleted
    case sessionEnded
    case rateLimited(seconds: Int)
    case offline
}

struct NoteWriteResult: Equatable {
    var id: String
    var revision: Int?
    var replayed = false
}

/// A note as the server holds it.
struct NoteServerCopy: Equatable {
    var content: NoteContent
    var revision: Int?
}

struct NoteWrite {
    var content: NoteContent
    var groupId: String
    var isPublic: Bool
    var userId: String

    /// A new live group note keeps an empty title empty.
    var keepsEmptyTitle = false

    var body: [String: Any] {
        [
            "user": userId,
            // The server and released apps expect a title.
            "title": content.title.isEmpty && !keepsEmptyTitle ? "Untitled" : content.title,
            "text": content.html,
            "public": isPublic,
            "group_id": groupId,
            "is_reply": false,
            "timestamp": ISO8601DateFormatter().string(from: Date()),
            "verses": content.verses.map { [$0.book, $0.chapter, $0.verse] as [Any] },
            "replies": [Any](),
        ]
    }
}

protocol NoteSyncAPI {
    func create(_ write: NoteWrite, clientKey: String, announceLater: Bool) async throws -> NoteWriteResult
    func update(noteId: String, _ write: NoteWrite, baseRevision: Int) async throws -> Int?
    func fetch(noteId: String, userId: String) async throws -> NoteServerCopy
    func finalize(noteId: String, userId: String) async throws -> String
    func delete(noteId: String, userId: String) async throws
}

struct HTTPNoteSyncAPI: NoteSyncAPI {
    var base = "https://fellowscript.com/api"
    var session: URLSession = .shared
    /// Lets the app route a 401 into its session-ended handling.
    var onResponse: (HTTPURLResponse) -> Void = { _ in }

    private func send(_ method: String, _ path: String, _ body: [String: Any]? = nil) async throws -> [String: Any] {
        var request = URLRequest(url: URL(string: base + path)!)
        request.httpMethod = method
        request.timeoutInterval = 30
        if let body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        let data: Data, response: URLResponse
        do { (data, response) = try await session.data(for: request) }
        catch { throw NoteSyncError.offline }
        guard let http = response as? HTTPURLResponse else { throw NoteSyncError.offline }
        let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        guard http.statusCode >= 400 else { return object }
        onResponse(http)
        throw Self.error(status: http.statusCode, body: object,
                         retryAfter: http.value(forHTTPHeaderField: "Retry-After"))
    }

    static func error(status: Int, body: [String: Any], retryAfter: String?) -> NoteSyncError {
        let detail = body["detail"] as? [String: Any]
        switch status {
        case 401: return .sessionEnded
        case 403:
            switch detail?["resource"] as? String {
            case "notes": return .weeklyLimit(used: detail?["used"] as? Int ?? 0, limit: detail?["limit"] as? Int ?? 0)
            case .some: return .charLimit
            case .none: return .forbidden
            }
        case 404: return .deleted
        case 409: return .conflict(revision: detail?["revision"] as? Int ?? 0)
        case 422: return .content(body["detail"] as? String ?? "This text can't be saved.")
        case 429: return .rateLimited(seconds: retryAfter.flatMap { Int($0) } ?? 30)
        default: return .offline
        }
    }

    private func encode(_ s: String) -> String {
        s.addingPercentEncoding(withAllowedCharacters: .alphanumerics.union(CharacterSet(charactersIn: "-_"))) ?? s
    }

    func create(_ write: NoteWrite, clientKey: String, announceLater: Bool) async throws -> NoteWriteResult {
        var body = write.body
        body["client_key"] = clientKey
        if announceLater { body["announce_later"] = true }
        let out = try await send("POST", "/notes/\(write.userId)", body)
        guard let id = out["id"] as? String else { throw NoteSyncError.offline }
        return NoteWriteResult(id: id, revision: out["revision"] as? Int, replayed: out["replayed"] as? Bool ?? false)
    }

    func update(noteId: String, _ write: NoteWrite, baseRevision: Int) async throws -> Int? {
        var body = write.body
        body["base_revision"] = baseRevision
        let out = try await send("PUT", "/notes/\(write.userId)?note_id=\(encode(noteId))", body)
        return out["revision"] as? Int
    }

    func fetch(noteId: String, userId: String) async throws -> NoteServerCopy {
        let out = try await send("GET", "/notes/\(userId)/note/\(encode(noteId))")
        if out["error"] != nil { throw NoteSyncError.deleted }
        let verses = (out["verses"] as? [[Any]] ?? []).compactMap { v -> CollabVerse? in
            guard v.count >= 3 else { return nil }
            let number = { (x: Any) in (x as? Int) ?? (x as? String).flatMap { Int($0) } ?? 0 }
            return CollabVerse(book: "\(v[0])", chapter: number(v[1]), verse: number(v[2]))
        }
        let title = out["title"] as? String ?? ""
        return NoteServerCopy(content: NoteContent(title: title == "Untitled" ? "" : title,
                                                   html: out["text"] as? String ?? "", verses: verses),
                              revision: out["revision"] as? Int)
    }

    func finalize(noteId: String, userId: String) async throws -> String {
        try await send("POST", "/notes/\(userId)/note/\(encode(noteId))/finalize")["result"] as? String ?? ""
    }

    func delete(noteId: String, userId: String) async throws {
        _ = try await send("DELETE", "/notes/\(userId)?note_id=\(encode(noteId))")
    }
}
