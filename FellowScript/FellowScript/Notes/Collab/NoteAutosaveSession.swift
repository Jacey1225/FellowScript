// NoteAutosaveSession.swift — autosave for a personal note (design notes 9):
// draft on the device at once, one request in flight, stale writes kept as a copy.

import Foundation
import Combine

/// A note changed or disappeared through autosave or a live session.
struct NoteSyncEvent {
    var noteId: String
    var content: NoteContent? = nil    // nil = deleted
    var groupId: String = ""
    var isPublic: Bool = false
    var revision: Int? = nil
    /// Set when this device made the note.
    var authorUsername: String = ""

    static let name = Notification.Name("fsNoteSynced")
    func post() { NotificationCenter.default.post(name: Self.name, object: nil, userInfo: ["event": self]) }
    static func from(_ note: Notification) -> NoteSyncEvent? { note.userInfo?["event"] as? NoteSyncEvent }
}

final class NoteAutosaveSession: ObservableObject {
    enum Status: Equatable { case blank, saved, saving, offline, notSaved }
    struct Timing {
        var idle: TimeInterval = 2, most: TimeInterval = 15
        var longIdle: TimeInterval = 5, longMost: TimeInterval = 30
        var contentNotice: TimeInterval = 3
    }

    @Published private(set) var status: Status = .blank
    @Published private(set) var banner: String? = nil
    @Published private(set) var weeklyLimited = false
    /// (used, limit) of the refused weekly note limit.
    private(set) var weeklyCounts = (used: 0, limit: 0)
    /// The other device's version, after a conflict.
    @Published var otherVersion: NoteContent? = nil
    @Published private(set) var conflictNotice = false
    @Published private(set) var recovery: NoteRecovery? = nil
    @Published private(set) var accessLost = false
    /// Set when a newer server copy replaced a clean editor's content.
    @Published private(set) var replacedContent: NoteContent? = nil

    private(set) var draft: NoteDraft
    let userId: String
    private let api: NoteSyncAPI
    private let store: NoteDraftStore
    var timing = Timing()
    var charLimit: Int? = nil
    private var originalCount = 0

    private var generation = 0
    private var sentGeneration = 0
    private var inFlight: Task<Void, Never>? = nil
    private var timer: Task<Void, Never>? = nil
    private var noticeTimer: Task<Void, Never>? = nil
    private var firstDirtyAt: Date? = nil
    private var failures = 0
    private var copyKey: String? = nil
    private var firstPayload: NoteContent? = nil
    private var sentContent: NoteContent? = nil
    private(set) var createdHere = false
    private var closed = false

    init(draft: NoteDraft, userId: String, api: NoteSyncAPI, store: NoteDraftStore = .shared) {
        self.draft = draft
        self.userId = userId
        self.api = api
        self.store = store
        originalCount = draft.content.html.unicodeScalars.count
        createdHere = draft.noteId == nil || draft.announcePending
        if draft.unsent { generation = 1; status = .saving }
        else if draft.noteId != nil { status = .saved }
        store.openKeys.insert(draft.key)
    }

    var content: NoteContent { draft.content }
    var isUnsent: Bool { draft.unsent }

    // ── Changes ──────────────────────────────────────────────────────────────

    /// A change the user made. Opening a note never calls this.
    func userChanged(_ content: NoteContent) {
        guard content != draft.content, !accessLost else { return }
        draft.content = content
        markDirty()
    }

    /// "Done" on an untouched prefilled note means "keep this".
    func keepAsIs() {
        guard draft.noteId == nil, !draft.unsent, !draft.content.isEmpty else { return }
        markDirty()
    }

    private func markDirty() {
        generation += 1
        draft.unsent = draft.noteId != nil || !draft.content.isEmpty
        draft.updatedAt = Date()
        if draft.unsent {
            store.save(draft, userId: userId)
            if status != .offline, status != .notSaved { status = .saving }
        } else {
            store.removeDraft(draft.key, userId: userId)
            status = .blank
        }
        noticeTimer?.cancel()
        schedule()
    }

    private func schedule() {
        let long = draft.content.html.unicodeScalars.count > 30_000
        let idle = long ? timing.longIdle : timing.idle
        let most = long ? timing.longMost : timing.most
        let first = firstDirtyAt ?? Date()
        firstDirtyAt = first
        let delay = max(0, min(idle, most - Date().timeIntervalSince(first)))
        after(delay)
    }

    private func after(_ delay: TimeInterval) {
        timer?.cancel()
        timer = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard !Task.isCancelled else { return }
            self?.send()
        }
    }

    // ── Sending ──────────────────────────────────────────────────────────────

    private var overCap: Bool {
        guard let limit = charLimit, limit > 0 else { return false }
        let count = draft.content.html.unicodeScalars.count
        return count > limit && (draft.noteId == nil || count > originalCount)
    }

    private func send(manual: Bool = false) {
        timer?.cancel()
        guard inFlight == nil, draft.unsent, !accessLost, recovery == nil else { return }
        if draft.noteId == nil, draft.content.isEmpty { return }
        // Not retried on each keystroke; Done and the next open try again.
        if weeklyLimited, !manual { return }
        if overCap { refused("Your note is over the character limit. Shorten it to save."); return }
        if status != .offline, status != .notSaved { status = .saving }
        sentGeneration = generation
        firstDirtyAt = nil
        inFlight = Task { [weak self] in
            await self?.perform()
            guard let self else { return }
            self.inFlight = nil
            if self.draft.unsent, self.generation != self.sentGeneration, self.failures == 0, self.status != .notSaved {
                if self.closed { self.send() } else { self.schedule() }
            }
        }
    }

    private func write(_ content: NoteContent) -> NoteWrite {
        NoteWrite(content: content, groupId: draft.groupId, isPublic: draft.isPublic, userId: userId)
    }

    private func perform() async {
        let sending = draft.content
        do {
            if let noteId = draft.noteId {
                sentContent = sending
                let revision = try await api.update(noteId: noteId, write(sending), baseRevision: draft.revision ?? 0)
                if let revision { draft.revision = revision }
                succeeded(sending)
            } else {
                if firstPayload == nil { firstPayload = sending }
                let made = try await api.create(write(sending), clientKey: draft.key, announceLater: true)
                draft.noteId = made.id
                draft.revision = made.revision ?? 0
                draft.announcePending = true
                if made.replayed {
                    // An earlier create got through. Work out what it holds.
                    let copy = try await api.fetch(noteId: made.id, userId: userId)
                    draft.revision = copy.revision ?? draft.revision
                    if copy.content == sending { succeeded(sending) }
                    else if copy.content == firstPayload {
                        let revision = try await api.update(noteId: made.id, write(sending), baseRevision: draft.revision ?? 0)
                        draft.revision = revision ?? draft.revision
                        succeeded(sending)
                    } else { try await keepBoth(copy) }
                } else {
                    succeeded(sending)
                }
            }
        } catch let error as NoteSyncError {
            await handle(error)
        } catch {
            await handle(.offline)
        }
    }

    private func succeeded(_ sent: NoteContent) {
        failures = 0
        banner = nil
        weeklyLimited = false
        draft.refusal = nil
        originalCount = sent.html.unicodeScalars.count
        draft.unsent = draft.content != sent
        store.save(draft, userId: userId)
        status = draft.unsent ? .saving : .saved
        if let noteId = draft.noteId {
            NoteSyncEvent(noteId: noteId, content: sent, groupId: draft.groupId,
                          isPublic: draft.isPublic, revision: draft.revision).post()
        }
    }

    private func refused(_ message: String) {
        draft.refusal = message
        store.save(draft, userId: userId)
        status = .notSaved
        banner = message
    }

    private func handle(_ error: NoteSyncError) async {
        switch error {
        case .conflict:
            guard let noteId = draft.noteId else { return }
            do {
                let copy = try await api.fetch(noteId: noteId, userId: userId)
                if let sent = sentContent, copy.content == sent {
                    // Our own write got through and its answer was lost.
                    draft.revision = copy.revision
                    succeeded(sent)
                } else {
                    try await keepBoth(copy)
                }
            } catch let next as NoteSyncError {
                if case .conflict = next { retry(after: 2) } else { await handle(next) }
            } catch { retry(after: backoff()) }
        case .content(let message):
            status = .notSaved
            draft.refusal = message
            store.save(draft, userId: userId)
            // Wait for a pause, so a half-typed word does not flash the banner.
            noticeTimer?.cancel()
            let wait = timing.contentNotice
            noticeTimer = Task { [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
                guard !Task.isCancelled else { return }
                self?.banner = message
            }
        case .charLimit:
            refused("Your note is over the character limit. Shorten it to save.")
        case let .weeklyLimit(used, limit):
            weeklyCounts = (used, limit)
            weeklyLimited = true
            refused("You've reached this week's free note limit. This draft is kept on your device.")
        case .forbidden:
            lose("You no longer have access to this note.")
            accessLost = true
        case .deleted:
            lose("This note was deleted on another device.")
        case .sessionEnded:
            status = .notSaved
            banner = "Sign in again to save. This draft is kept on your device."
        case .rateLimited(let seconds):
            retry(after: TimeInterval(seconds))
        case .offline:
            failures += 1
            if failures >= 3 {
                status = .offline
                banner = "You're offline. Changes are kept on this device and will save when you reconnect."
            }
            after(backoff())
        }
    }

    private func backoff() -> TimeInterval { min(30, 3 * pow(2, Double(max(0, failures - 1)))) }
    private func retry(after delay: TimeInterval) { failures = max(failures, 1); after(delay) }

    private func lose(_ reason: String) {
        let text = stripped(draft.content)
        let lost = NoteRecovery(noteId: draft.noteId ?? draft.key, title: draft.content.title, text: text, reason: reason)
        if !text.isEmpty { store.save(lost, userId: userId) }
        recovery = lost
        store.removeDraft(draft.key, userId: userId)
        draft.unsent = false
        status = .notSaved
        banner = reason
    }

    private func stripped(_ content: NoteContent) -> String {
        content.html.replacingOccurrences(of: "<br>", with: "\n")
            .replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
            .replacingOccurrences(of: "&lt;", with: "<").replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&quot;", with: "\"").replacingOccurrences(of: "&amp;", with: "&")
    }

    /// The other device's version stays as the original; ours becomes a copy
    /// that the open editor now edits.
    private func keepBoth(_ other: NoteServerCopy) async throws {
        let key = copyKey ?? UUID().uuidString.lowercased()
        copyKey = key
        var mine = draft.content
        mine.title = (mine.title.isEmpty ? "Untitled" : mine.title) + " (copy)"
        sentContent = mine
        let made = try await api.create(write(mine), clientKey: key, announceLater: false)
        let oldKey = draft.key
        var revision = made.revision ?? 0
        if made.replayed { revision = try await api.update(noteId: made.id, write(mine), baseRevision: revision) ?? revision }
        // Keep anything typed while the copy was being made.
        var latest = draft.content
        latest.title = mine.title
        store.removeDraft(oldKey, userId: userId)
        draft.key = key
        draft.noteId = made.id
        draft.revision = revision
        draft.announcePending = false
        draft.content = latest
        createdHere = false
        copyKey = nil
        store.openKeys.remove(oldKey)
        store.openKeys.insert(key)
        otherVersion = other.content
        conflictNotice = true
        replacedContent = latest
        succeeded(mine)
        if draft.unsent { generation += 1 }
    }

    func dismissConflict() { conflictNotice = false; otherVersion = nil }

    // ── Lifecycle ────────────────────────────────────────────────────────────

    /// A clean open editor takes the server's latest text.
    func refresh() async {
        guard let noteId = draft.noteId, !draft.unsent, inFlight == nil else { return }
        let before = generation
        guard let copy = try? await api.fetch(noteId: noteId, userId: userId),
              before == generation, inFlight == nil, let revision = copy.revision,
              revision != draft.revision else { return }
        draft.revision = revision
        draft.content = copy.content
        originalCount = copy.content.html.unicodeScalars.count
        replacedContent = copy.content
        NoteSyncEvent(noteId: noteId, content: copy.content, groupId: draft.groupId,
                      isPublic: draft.isPublic, revision: revision).post()
    }

    /// Sends now (Done, close, background, network return).
    func flush() {
        if draft.unsent { send(manual: true) }
    }

    /// Flush and wait, but never longer than `limit`.
    func flush(waiting limit: TimeInterval) async {
        flush()
        let end = Date().addingTimeInterval(limit)
        while inFlight != nil, Date() < end { try? await Task.sleep(nanoseconds: 50_000_000) }
    }

    /// The editor is gone. `finalize` announces a new note, or removes it if left empty.
    func close(finalize: Bool) {
        guard !closed else { return }
        closed = true
        noticeTimer?.cancel()
        flush()
        Task { [self] in
            while let task = inFlight { await task.value }
            await settle(finalize: finalize)
            store.openKeys.remove(draft.key)
        }
    }

    func reopen() {
        guard closed else { return }
        closed = false
        store.openKeys.insert(draft.key)
        if draft.unsent { schedule() }
    }

    private func settle(finalize: Bool) async {
        timer?.cancel()
        if let noteId = draft.noteId, finalize, draft.announcePending {
            let emptied = draft.content.isEmpty
            // Unsent text keeps the note; the background flush finalizes later.
            if draft.unsent, !emptied { return }
            guard let result = try? await api.finalize(noteId: noteId, userId: userId) else { return }
            draft.announcePending = false
            draft.unsent = false
            if result == "deleted" { NoteSyncEvent(noteId: noteId).post() }
        }
        if !draft.unsent, !draft.announcePending { store.removeDraft(draft.key, userId: userId) }
        else if draft.noteId != nil || !draft.content.isEmpty { store.save(draft, userId: userId) }
        else { store.removeDraft(draft.key, userId: userId) }
    }

    /// Sends one saved draft with no editor open (launch, foreground, network).
    static func flushStored(_ draft: NoteDraft, userId: String, api: NoteSyncAPI, store: NoteDraftStore) async {
        guard !store.openKeys.contains(draft.key) else { return }
        let session = NoteAutosaveSession(draft: draft, userId: userId, api: api, store: store)
        session.send(manual: true)
        while let task = session.inFlight { await task.value }
        session.timer?.cancel()
        session.closed = true
        await session.settle(finalize: true)
        store.openKeys.remove(session.draft.key)
    }
}
