// NoteDraftStore.swift — unsent note text kept on the device, per user, until the
// server confirms it. Survives app kill; never read for another user.

import Foundation

/// What an autosaved note holds, as it is sent to the server.
struct NoteContent: Equatable, Codable {
    var title: String = ""
    var html: String = ""
    var verses: [CollabVerse] = []

    var isEmpty: Bool {
        let text = html.replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
            .replacingOccurrences(of: "&nbsp;", with: " ")
        return title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && verses.isEmpty
    }
}

/// A personal note on autosave, or a brand-new group note not yet created.
struct NoteDraft: Codable, Equatable {
    var key: String                       // client key of a new note; note id otherwise
    var noteId: String? = nil
    var groupId: String = ""
    var isPublic: Bool = false
    var content = NoteContent()
    var revision: Int? = nil
    var unsent = false
    var refusal: String? = nil            // set when the server refused it
    var announcePending = false           // made with announce_later, not finalized
    var updatedAt = Date()
}

/// A live group note's document with changes the server has not acknowledged.
struct LivePending: Codable {
    var noteId: String
    var epoch: String?
    var clientId: UInt32
    var state: String
    var ackedClock: Int
}

/// Text that could not be saved, shown to the user until saved or discarded.
struct NoteRecovery: Codable, Equatable, Identifiable {
    var id: String = UUID().uuidString
    var noteId: String
    var title: String
    var text: String
    var reason: String? = nil
}

final class NoteDraftStore {
    static let shared = NoteDraftStore()
    static let changed = Notification.Name("fsNoteDraftsChanged")

    let root: URL
    /// Drafts with an editor open on them; the background flush leaves these alone.
    var openKeys: Set<String> = []

    init(root: URL? = nil) {
        self.root = root ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("NoteDrafts", isDirectory: true)
    }

    private func safe(_ s: String) -> String { s.replacingOccurrences(of: "[^A-Za-z0-9_-]", with: "_", options: .regularExpression) }

    private func directory(_ userId: String, _ kind: String) -> URL {
        root.appendingPathComponent(safe(userId), isDirectory: true).appendingPathComponent(kind, isDirectory: true)
    }

    private func write<T: Encodable>(_ value: T, _ userId: String, _ kind: String, _ key: String) -> Bool {
        guard !userId.isEmpty else { return false }
        let folder = directory(userId, kind)
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let data = try JSONEncoder().encode(value)
            #if os(iOS)
            try data.write(to: folder.appendingPathComponent(safe(key) + ".json"),
                           options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            #else
            try data.write(to: folder.appendingPathComponent(safe(key) + ".json"), options: .atomic)
            #endif
            return true
        } catch {
            print("[NoteDraftStore] write failed: \((error as NSError).code)")
            return false
        }
    }

    private func read<T: Decodable>(_ type: T.Type, _ url: URL) -> T? {
        (try? Data(contentsOf: url)).flatMap { try? JSONDecoder().decode(T.self, from: $0) }
    }

    private func all<T: Decodable>(_ type: T.Type, _ userId: String, _ kind: String) -> [T] {
        guard !userId.isEmpty else { return [] }
        let files = (try? FileManager.default.contentsOfDirectory(at: directory(userId, kind), includingPropertiesForKeys: nil)) ?? []
        return files.compactMap { read(type, $0) }
    }

    private func remove(_ userId: String, _ kind: String, _ key: String) {
        try? FileManager.default.removeItem(at: directory(userId, kind).appendingPathComponent(safe(key) + ".json"))
    }

    private func announce() { NotificationCenter.default.post(name: Self.changed, object: nil) }

    // Autosave drafts
    func save(_ draft: NoteDraft, userId: String) {
        let before = self.draft(draft.key, userId: userId)
        _ = write(draft, userId, "drafts", draft.key)
        if before?.unsent != draft.unsent || before?.refusal != draft.refusal { announce() }
    }
    func draft(_ key: String, userId: String) -> NoteDraft? {
        guard !userId.isEmpty else { return nil }
        return read(NoteDraft.self, directory(userId, "drafts").appendingPathComponent(safe(key) + ".json"))
    }
    func drafts(userId: String) -> [NoteDraft] { all(NoteDraft.self, userId, "drafts") }
    func draft(forNote noteId: String, userId: String) -> NoteDraft? {
        drafts(userId: userId).first { $0.noteId == noteId }
    }
    func removeDraft(_ key: String, userId: String) { remove(userId, "drafts", key); announce() }

    // Live pending documents
    func savePending(_ pending: LivePending, userId: String) -> Bool {
        let isNew = self.pending(pending.noteId, userId: userId) == nil
        let ok = write(pending, userId, "live", pending.noteId)
        if isNew { announce() }
        return ok
    }
    func pending(_ noteId: String, userId: String) -> LivePending? {
        guard !userId.isEmpty else { return nil }
        return read(LivePending.self, directory(userId, "live").appendingPathComponent(safe(noteId) + ".json"))
    }
    func removePending(_ noteId: String, userId: String) {
        guard pending(noteId, userId: userId) != nil else { return }
        remove(userId, "live", noteId); announce()
    }

    // Recovery
    func save(_ recovery: NoteRecovery, userId: String) { _ = write(recovery, userId, "recovery", recovery.id); announce() }
    func recoveries(userId: String) -> [NoteRecovery] { all(NoteRecovery.self, userId, "recovery") }
    func removeRecovery(_ id: String, userId: String) { remove(userId, "recovery", id); announce() }

    /// Row marker for the notes list: nil, "Not synced" or "Not saved".
    func marker(noteId: String, userId: String) -> String? {
        if let d = draft(forNote: noteId, userId: userId), d.unsent { return d.refusal == nil ? "Not synced" : "Not saved" }
        return pending(noteId, userId: userId) == nil ? nil : "Not synced"
    }

    func removeAll(userId: String) {
        guard !userId.isEmpty else { return }
        try? FileManager.default.removeItem(at: root.appendingPathComponent(safe(userId), isDirectory: true))
        announce()
    }
}
