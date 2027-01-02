// NoteSyncController.swift — what NoteEditorView consults: which of the three
// behaviours applies (design notes section 0) and the session behind it.

import SwiftUI
import Combine

enum NoteSyncMode: Equatable {
    case legacy     // today's Cancel/Save
    case autosave   // personal note
    case live       // group note

    static func decide(isReply: Bool, isReadOnly: Bool, groupId: String, isNew: Bool,
                       hasRevision: Bool, liveNotes: Bool, autosave: Bool) -> NoteSyncMode {
        if isReply || isReadOnly { return .legacy }
        if !groupId.isEmpty { return liveNotes ? .live : .legacy }
        // No revision in the read: autosave is off for that note.
        return autosave && (isNew || hasRevision) ? .autosave : .legacy
    }
}

final class NoteSyncController: ObservableObject {
    @Published private(set) var mode: NoteSyncMode = .legacy
    @Published private(set) var live: LiveNoteSession? = nil
    @Published private(set) var autosave: NoteAutosaveSession? = nil
    /// A new group note, until the server holds what was typed.
    @Published private(set) var newDraft: NoteDraft? = nil
    @Published private(set) var createStatus: LiveNoteSession.Status? = nil
    @Published private(set) var createBanner: String? = nil
    @Published private(set) var createAccessLost = false
    @Published private(set) var weeklyCounts: (used: Int, limit: Int)? = nil
    /// The flag turned off under us: fall back to Cancel/Save.
    @Published private(set) var fellBack = false
    private(set) var fallbackNoteId: String? = nil
    /// The server's group-editing setting, if the session ever saw it.
    private(set) var fallbackPublic: Bool? = nil

    let binding = LiveTextBinding()
    let undo = LiveUndoManager()
    private(set) var userId = ""
    private(set) var createdHere = false
    private(set) var isNewNote = false
    private var groupId = ""
    private var started = false
    private var closed = false
    private var creating = false
    private var createTask: Task<Void, Never>? = nil
    private var retryTask: Task<Void, Never>? = nil
    private var watchers: Set<AnyCancellable> = []
    private var api: NoteSyncAPI { NoteSyncEnvironment.api }
    private let store = NoteDraftStore.shared
    /// The editor's current title, body and verses.
    var current: () -> NoteContent = { NoteContent() }

    private func watch<T: ObservableObject>(_ object: T) where T.ObjectWillChangePublisher == ObservableObjectPublisher {
        object.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }.store(in: &watchers)
    }

    struct Setup {
        var note: FSNote?
        var noteId: String?
        var groupId: String
        var userId: String
        var mode: NoteSyncMode
        var restored: NoteDraft?
        var content: NoteContent
    }

    /// Returns the draft whose text the editor should show instead of the note's.
    @discardableResult
    func start(_ setup: Setup) -> NoteDraft? {
        if started { reopen(); return nil }
        started = true
        userId = setup.userId
        groupId = setup.note?.group_id ?? setup.groupId
        mode = setup.mode
        let noteId = setup.restored?.noteId ?? (setup.note == nil ? nil : setup.noteId)
        isNewNote = noteId == nil
        watch(binding)
        switch mode {
        case .legacy:
            return nil
        case .autosave:
            let saved = setup.restored.flatMap { store.draft($0.key, userId: userId) ?? $0 }
                ?? noteId.flatMap { store.draft(forNote: $0, userId: userId) }
            let draft = saved ?? NoteDraft(key: noteId ?? UUID().uuidString.lowercased(), noteId: noteId,
                                           groupId: "", isPublic: setup.note?.public ?? false,
                                           content: setup.content, revision: setup.note?.revision)
            let session = NoteAutosaveSession(draft: draft, userId: userId, api: api, store: store)
            autosave = session
            createdHere = session.createdHere
            watch(session)
            if session.isUnsent { session.flush() } else { Task { await session.refresh() } }
            return saved
        case .live:
            binding.title = setup.content.title
            binding.verses = setup.content.verses
            if let noteId {
                createdHere = setup.restored?.announcePending ?? false
                if createdHere { newDraft = setup.restored }
                open(noteId: noteId)
                return nil
            }
            createdHere = true
            let saved = setup.restored.flatMap { store.draft($0.key, userId: userId) ?? $0 }
            newDraft = saved ?? NoteDraft(key: UUID().uuidString.lowercased(), groupId: groupId, isPublic: false)
            if let key = newDraft?.key { store.openKeys.insert(key) }
            binding.title = saved?.content.title ?? setup.content.title
            binding.verses = saved?.content.verses ?? setup.content.verses
            if saved?.content.isEmpty == false { Task { await create() } }
            return saved
        }
    }

    private func open(noteId: String) {
        guard let session = NoteSyncEnvironment.liveSession(noteId: noteId, userId: userId) else {
            createStatus = .notSaved
            createBanner = "Live editing couldn't start. Close the note and try again."
            return
        }
        session.editor = binding
        binding.session = session
        binding.pendingSeed = { [weak self] in
            guard let self, self.newDraft?.unsent == true else { return nil }
            let content = self.current()
            let body = self.binding.controller?.textView.map { NoteTextStyling.runs(of: $0.attributedText) } ?? []
            return LiveSeed(title: self.binding.titleView?.text ?? content.title, body: body, verses: content.verses)
        }
        undo.session = session
        live = session
        watch(session)
        session.$ended.sink { [weak self] ended in
            guard ended == .unavailable || ended == .featureOff else { return }
            Task { @MainActor in
                if ended == .featureOff { self?.fallBack() }
                else { self?.createAccessLost = true }
            }
        }.store(in: &watchers)
        // A new note is delivered once the server has acknowledged what was typed.
        session.onDelivered = { [weak self] in self?.delivered() }
        session.start()
        // Restored unsent text is shown and editable before the first sync.
        if session.hasDocument { DispatchQueue.main.async { [weak self] in self?.binding.documentReplaced() } }
    }

    /// Live editing went off for this session: back to Cancel/Save with the text
    /// still in the editor. What the server has not acknowledged stays on disk
    /// until a Save succeeds.
    private func fallBack() {
        guard mode == .live, !closed, let session = live else { return }
        fallbackNoteId = session.noteId
        fallbackPublic = session.everSynced ? session.isPublic : nil
        retryTask?.cancel()
        createStatus = nil
        createBanner = nil
        live = nil
        undo.session = nil
        binding.session = nil
        mode = .legacy
        fellBack = true
    }

    private func delivered() {
        guard var draft = newDraft, draft.unsent, let session = live, session.everSynced, !session.isUnacked else { return }
        draft.unsent = false
        draft.content = NoteContent()
        newDraft = draft
        store.save(draft, userId: userId)
    }

    // ── New group note ───────────────────────────────────────────────────────

    /// A change the user made, in any mode but legacy.
    func changed() {
        switch mode {
        case .legacy: return
        case .autosave: autosave?.userChanged(current())
        case .live:
            guard var draft = newDraft, live?.everSynced != true else { return }
            draft.content = current()
            draft.unsent = !draft.content.isEmpty
            draft.updatedAt = Date()
            newDraft = draft
            guard draft.unsent else { store.removeDraft(draft.key, userId: userId); return }
            store.save(draft, userId: userId)
            if draft.noteId == nil, weeklyCounts == nil {
                createStatus = createStatus == .offline ? .offline : .saving
                Task { await create() }
            }
        }
    }

    /// The first typed character creates the note, empty; the text follows live.
    private func create() async {
        guard !creating, var draft = newDraft, draft.noteId == nil, !draft.content.isEmpty else { return }
        creating = true
        defer { creating = false }
        var write = NoteWrite(content: NoteContent(), groupId: groupId, isPublic: draft.isPublic, userId: userId)
        write.keepsEmptyTitle = true
        do {
            let made = try await api.create(write, clientKey: draft.key, announceLater: true)
            draft = newDraft ?? draft
            draft.noteId = made.id
            draft.announcePending = true
            newDraft = draft
            store.save(draft, userId: userId)
            createStatus = nil
            createBanner = nil
            weeklyCounts = nil
            if !closed { open(noteId: made.id) }
        } catch NoteSyncError.weeklyLimit(let used, let limit) {
            weeklyCounts = (used, limit)
            createStatus = .notSaved
            createBanner = "You've reached this week's free note limit. Your group can't see this note yet. It is kept on this device."
        } catch NoteSyncError.forbidden {
            createAccessLost = true
        } catch NoteSyncError.content(let message) {
            createStatus = .notSaved
            createBanner = message
        } catch NoteSyncError.sessionEnded {
            createStatus = .notSaved
            createBanner = "Sign in again. This draft is kept on your device."
        } catch {
            createStatus = .offline
            createBanner = "You're offline. Your group will see this note once you're back online."
            retryTask?.cancel()
            retryTask = Task { [weak self] in
                try? await Task.sleep(nanoseconds: 5_000_000_000)
                guard !Task.isCancelled else { return }
                await self?.create()
            }
        }
    }

    func setPublic(_ value: Bool) {
        if let live { live.setPublic(value) }
        else if newDraft != nil { newDraft?.isPublic = value }
    }

    var isPublic: Bool { live.map { $0.everSynced ? $0.isPublic : (newDraft?.isPublic ?? $0.isPublic) } ?? newDraft?.isPublic ?? false }
    var isOwner: Bool { createdHere || (live?.isOwner ?? false) }

    // ── State the editor draws ───────────────────────────────────────────────

    /// Typing is allowed: after the first sync, with restored text, or for a new note.
    var editingEnabled: Bool {
        switch mode {
        case .legacy, .autosave: return true
        case .live:
            if createAccessLost { return false }
            if let live { return (live.hasDocument && live.canEdit) || (createdHere && !live.everSynced) }
            return createdHere
        }
    }

    var isUnsent: Bool {
        switch mode {
        case .legacy: return false
        case .autosave: return autosave?.isUnsent ?? false
        case .live: return newDraft?.unsent == true || live?.isUnacked == true
        }
    }

    var accessLost: Bool {
        createAccessLost || autosave?.accessLost == true || live?.ended == .accessLost
    }

    /// The draft to carry across an iPad rotation.
    var stash: NoteDraft? {
        if let autosave { return autosave.draft }
        guard var draft = newDraft else { return nil }
        if live?.everSynced != true { draft.content = current() }
        return draft
    }

    // ── Done, close, discard ─────────────────────────────────────────────────

    /// Flushes for Done. A reason is returned when the editor should ask first.
    func done() async -> (title: String, message: String)? {
        switch mode {
        case .legacy: return nil
        case .autosave:
            guard let autosave else { return nil }
            autosave.keepAsIs()
            await autosave.flush(waiting: 2)
            if autosave.status == .notSaved, autosave.isUnsent {
                return ("Changes not saved", autosave.draft.refusal ?? autosave.banner ?? "")
            }
            return nil
        case .live:
            // A verse prefill the user kept by pressing Done.
            if newDraft?.noteId == nil, createdHere, !current().isEmpty {
                changed()
                await create()
            }
            let end = Date().addingTimeInterval(2)
            while newDraft?.noteId != nil, live?.everSynced != true, Date() < end {
                try? await Task.sleep(nanoseconds: 50_000_000)
            }
            binding.willApplyRemote()
            let all = await live?.flush(waiting: max(0, end.timeIntervalSinceNow)) ?? !isUnsent
            if let refusal = live?.refusal ?? createBanner, !all || createStatus == .notSaved {
                return ("Changes not saved", refusal)
            }
            if !all || isUnsent {
                return ("Not synced yet", "Your changes are kept on this device and will sync when you open this note online.")
            }
            return nil
        }
    }

    func foreground() {
        live?.foregrounded()
        if let autosave {
            if autosave.isUnsent { autosave.flush() } else { Task { await autosave.refresh() } }
        }
        if newDraft?.noteId == nil, weeklyCounts == nil { Task { await create() } }
    }

    func background() {
        binding.willApplyRemote()
        live?.persistNow()
        live?.sendNow()
        autosave?.flush()
    }

    private func reopen() {
        guard closed else { return }
        closed = false
        autosave?.reopen()
        if let key = newDraft?.key { store.openKeys.insert(key) }
        live?.start()
        if live == nil, mode == .live, let noteId = newDraft?.noteId { open(noteId: noteId) }
    }

    /// The editor left the screen. `finalize` is false for an iPad re-mount.
    func close(finalize: Bool) {
        guard !closed, started else { return }
        closed = true
        retryTask?.cancel()
        if let autosave { autosave.close(finalize: finalize); return }
        // After a fallback the draft stays on the device, and shows as one.
        if fellBack, let key = newDraft?.key { store.openKeys.remove(key) }
        guard mode == .live else { return }
        binding.willApplyRemote()
        let session = live
        let group = groupId
        Task { [self] in
            let all = await session?.flush(waiting: 2) ?? false
            session?.stop()
            guard var draft = newDraft else { return }
            // Never created: the draft stays for the background send, unless empty.
            if let noteId = draft.noteId {
                if let session, session.everSynced, session.hasDocument, session.ended != .accessLost {
                    let document = session.document
                    draft.unsent = false
                    draft.content = NoteContent()
                    if all {
                        let content = NoteContent(title: document.title, html: document.body.html, verses: document.verses)
                        NoteSyncEvent(noteId: noteId, content: content, groupId: group, isPublic: session.isPublic).post()
                    }
                }
                store.save(draft, userId: userId)
                if finalize, draft.announcePending, all {
                    if let result = try? await api.finalize(noteId: noteId, userId: userId) {
                        if result == "deleted" { NoteSyncEvent(noteId: noteId).post() }
                        store.removeDraft(draft.key, userId: userId)
                    }
                }
            } else if draft.content.isEmpty {
                store.removeDraft(draft.key, userId: userId)
            }
            store.openKeys.remove(draft.key)
            // Send what is left now; not on a re-mount, where the editor comes back.
            if finalize { NoteSyncCenter.shared.flush() }
        }
        // The list should show an existing note's new text without a reload.
        if let session, session.ended == .accessLost {
            NoteSyncEvent(noteId: session.noteId).post()
        } else if !createdHere, let session, session.everSynced, session.hasDocument {
            let document = session.document
            NoteSyncEvent(noteId: session.noteId, content: NoteContent(title: document.title, html: document.body.html, verses: document.verses),
                          groupId: group, isPublic: session.isPublic).post()
        }
    }

    /// The creator's "Discard note" in the session that made it.
    func discard() async -> Bool {
        retryTask?.cancel()
        if let noteId = newDraft?.noteId {
            live?.stop()
            do { try await api.delete(noteId: noteId, userId: userId) }
            catch NoteSyncError.deleted {}
            catch { live?.start(); return false }
            store.removePending(noteId, userId: userId)
            NoteSyncEvent(noteId: noteId).post()
        }
        if let key = newDraft?.key { store.removeDraft(key, userId: userId); store.openKeys.remove(key) }
        newDraft = nil
        closed = true
        return true
    }
}
