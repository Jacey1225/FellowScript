// LiveNoteReader.swift — keeps the read-only note page current (design notes 4):
// at most about once a second, and not while Read Aloud is playing.

import SwiftUI
import Combine

final class LiveNoteReader: ObservableObject {
    /// The note as it is now; nil until something newer than the opened copy exists.
    @Published private(set) var note: FSNote? = nil
    @Published private(set) var session: LiveNoteSession? = nil
    @Published private(set) var accessLost = false

    var holds: () -> Bool = { false }
    private var original = FSNote()
    private var held = false
    private var watchers: Set<AnyCancellable> = []

    func start(_ note: FSNote, userId: String, live: Bool) {
        original = note
        if watchers.isEmpty {
            NotificationCenter.default.publisher(for: NoteSyncEvent.name)
                .compactMap { NoteSyncEvent.from($0) }
                .sink { [weak self] event in self?.synced(event) }
                .store(in: &watchers)
        }
        guard live, !note.group_id.isEmpty, !note.is_reply, !userId.isEmpty else { return }
        if let session { session.start(); return }
        guard let session = NoteSyncEnvironment.liveSession(noteId: note.id, userId: userId, persists: false) else { return }
        self.session = session
        session.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }.store(in: &watchers)
        session.$version.dropFirst()
            .throttle(for: .seconds(1), scheduler: DispatchQueue.main, latest: true)
            .sink { [weak self] _ in self?.apply() }
            .store(in: &watchers)
        session.$ended.sink { [weak self] ended in
            if ended == .featureOff { Task { @MainActor in self?.turnOff() } }
            guard ended == .accessLost, let self else { return }
            self.accessLost = true
            self.note = nil
            NoteSyncEvent(noteId: self.original.id).post()
        }.store(in: &watchers)
        session.start()
    }

    func stop() { session?.stop() }

    /// Live editing is off: keep showing the note as last read, without presence.
    func turnOff() {
        session?.stop()
        session = nil
    }

    /// Read Aloud stopped.
    func resume() { if held { apply() } }

    private func apply() {
        guard let session, session.everSynced, session.hasDocument, !accessLost else { return }
        if holds() { held = true; return }
        held = false
        let document = session.document
        var next = note ?? original
        next.title = document.title
        next.text = document.body.html
        next.public = session.isPublic
        next.verses = document.verses.map { [.string($0.book), .int($0.chapter), .int($0.verse)] }
        note = next
    }

    private func synced(_ event: NoteSyncEvent) {
        guard event.noteId == original.id, session?.everSynced != true, let content = event.content else { return }
        var next = note ?? original
        next.title = content.title
        next.text = content.html
        next.revision = event.revision ?? next.revision
        next.verses = content.verses.map { [.string($0.book), .int($0.chapter), .int($0.verse)] }
        note = next
    }
}
