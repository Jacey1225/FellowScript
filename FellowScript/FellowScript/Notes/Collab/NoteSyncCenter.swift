// NoteSyncCenter.swift — app-wide wiring for autosave and live notes: where the
// server is, which user is writing, and sending drafts left on the device.

import SwiftUI
import Network
import Combine

enum NoteSyncEnvironment {
    static var bundleSource: String = {
        Bundle.main.url(forResource: "yjs-bridge.bundle", withExtension: "js")
            .flatMap { try? String(contentsOf: $0, encoding: .utf8) } ?? ""
    }()
    static var wsBase: String { NetworkService.shared.wsBase }
    static var api: NoteSyncAPI = HTTPNoteSyncAPI(
        base: NetworkService.shared.apiBase,
        onResponse: { NetworkService.shared.reportIfSessionEnded($0) })

    /// Renews the TestFlight proof, then asks whether live notes are still on.
    static func recheckLive() async -> Bool? {
        await NetworkService.shared.sendTestFlightProof()
        let capabilities = try? await NetworkService.shared.fetchCapabilities()
        NotificationCenter.default.post(name: gateRechecked, object: nil)
        return capabilities.map { $0.isEnabled("live_notes") }
    }
    static let gateRechecked = Notification.Name("fsNoteGateRechecked")

    static func liveSession(noteId: String, userId: String, persists: Bool = true) -> LiveNoteSession? {
        guard let session = try? LiveNoteSession(noteId: noteId, userId: userId, wsBase: wsBase,
                                                 bundle: bundleSource, persists: persists) else { return nil }
        session.recheckGate = { await NoteSyncEnvironment.recheckLive() }
        session.onSessionEnded = { NotificationCenter.default.post(name: .sessionEndedByServer, object: nil) }
        session.announce = { text in
            // Never interrupts Read Aloud.
            guard UIAccessibility.isVoiceOverRunning else { return }
            UIAccessibility.post(notification: .announcement,
                                 argument: NSAttributedString(string: text, attributes: [.accessibilitySpeechQueueAnnouncement: true]))
        }
        return session
    }
}

final class NoteSyncCenter {
    static let shared = NoteSyncCenter()
    static let networkReturned = Notification.Name("fsNetworkReturned")

    private var monitor: NWPathMonitor? = nil
    private var online = true
    private var userId = ""
    private var flushing = false
    private var autosaveOn = false
    private var liveOn = false

    /// Call on sign-in, launch, foreground and when capabilities arrive. With a
    /// flag off, that kind of draft stays on the device until the user saves it.
    func start(userId: String, autosave: Bool, liveNotes: Bool) {
        self.userId = userId
        autosaveOn = autosave
        liveOn = liveNotes
        if monitor == nil {
            let monitor = NWPathMonitor()
            monitor.pathUpdateHandler = { path in
                let up = path.status == .satisfied
                Task { @MainActor in NoteSyncCenter.shared.network(up) }
            }
            monitor.start(queue: DispatchQueue(label: "note-sync-path"))
            self.monitor = monitor
        }
        flush()
    }

    private func network(_ up: Bool) {
        let returned = up && !online
        online = up
        guard returned else { return }
        NotificationCenter.default.post(name: Self.networkReturned, object: nil)
        flush()
    }

    /// Sends what closed editors left behind, for the signed-in user only.
    func flush() {
        let user = userId
        guard !flushing, !user.isEmpty else { return }
        flushing = true
        Task {
            defer { flushing = false }
            let store = NoteDraftStore.shared
            for draft in store.drafts(userId: user) where (draft.unsent || draft.announcePending) && user == userId {
                if draft.groupId.isEmpty {
                    guard autosaveOn else { continue }
                    await NoteAutosaveSession.flushStored(draft, userId: user, api: NoteSyncEnvironment.api, store: store)
                } else if liveOn {
                    await flushGroupDraft(draft, userId: user, store: store)
                }
            }
        }
    }

    func signedOut() { userId = "" }

    /// A new group note whose editor closed before the server had it all.
    private func flushGroupDraft(_ original: NoteDraft, userId: String, store: NoteDraftStore) async {
        guard !store.openKeys.contains(original.key) else { return }
        var draft = original
        let api = NoteSyncEnvironment.api
        do {
            if draft.noteId == nil {
                guard !draft.content.isEmpty else { store.removeDraft(draft.key, userId: userId); return }
                var write = NoteWrite(content: NoteContent(), groupId: draft.groupId, isPublic: draft.isPublic, userId: userId)
                write.keepsEmptyTitle = true
                let made = try await api.create(write, clientKey: draft.key, announceLater: true)
                draft.noteId = made.id
                draft.announcePending = true
                store.save(draft, userId: userId)
            }
            guard let noteId = draft.noteId else { return }
            if draft.unsent, !draft.content.isEmpty {
                let body = NoteTextStyling.runs(of: htmlToAttributedString(draft.content.html))
                let seed = LiveSeed(title: draft.content.title, body: body, verses: draft.content.verses)
                guard await LiveNoteSession.deliver(seed, noteId: noteId, userId: userId, wsBase: NoteSyncEnvironment.wsBase,
                                                    bundle: NoteSyncEnvironment.bundleSource, store: store,
                                                    recheckGate: { await NoteSyncEnvironment.recheckLive() }) else { return }
                draft.unsent = false
                draft.content = NoteContent(title: draft.content.title)
                store.save(draft, userId: userId)
            }
            // Live edits the server has not acknowledged go first: finalizing
            // before that would remove a note the server still sees as empty.
            if store.pending(noteId, userId: userId) != nil {
                _ = await LiveNoteSession.deliver(LiveSeed(title: "", body: [], verses: []), noteId: noteId,
                                                  userId: userId, wsBase: NoteSyncEnvironment.wsBase,
                                                  bundle: NoteSyncEnvironment.bundleSource, store: store,
                                                  recheckGate: { await NoteSyncEnvironment.recheckLive() })
                if store.pending(noteId, userId: userId) != nil { return }
            }
            let result = try await api.finalize(noteId: noteId, userId: userId)
            if result == "deleted" { NoteSyncEvent(noteId: noteId).post() }
            store.removeDraft(draft.key, userId: userId)
        } catch let error as NoteSyncError {
            if case .forbidden = error {
                store.save(NoteRecovery(noteId: draft.noteId ?? draft.key, title: draft.content.title,
                                        text: draft.content.html.replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression),
                                        reason: "You no longer have access to this group."), userId: userId)
                store.removeDraft(draft.key, userId: userId)
            }
        } catch {}
    }
}
