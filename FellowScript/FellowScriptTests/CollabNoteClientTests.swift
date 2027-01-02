// CollabNoteClientTests.swift — task 20270101-collab-note-editing, testing gate.
// The iOS live-note and autosave logic with no server: caret movement through
// remote edits, convergence of two yjs documents, the UITextView binding,
// own-edits-only undo, and autosave's create, conflict and offline handling.

import XCTest
import UIKit
@testable import FellowScript

/// Records what autosave sends and answers from a small in-memory server.
private final class FakeSyncAPI: NoteSyncAPI {
    var creates: [(key: String, content: NoteContent)] = []
    var updates: [(id: String, content: NoteContent)] = []
    var finalized: [String] = []
    var notes: [String: (content: NoteContent, revision: Int)] = [:]
    var offline = false
    private var keys: [String: String] = [:]

    func create(_ write: NoteWrite, clientKey: String, announceLater: Bool) async throws -> NoteWriteResult {
        if offline { throw NoteSyncError.offline }
        if let id = keys[clientKey] { return NoteWriteResult(id: id, revision: notes[id]?.revision, replayed: true) }
        let id = "note-\(keys.count + 1)"
        keys[clientKey] = id
        creates.append((clientKey, write.content))
        notes[id] = (write.content, 0)
        return NoteWriteResult(id: id, revision: 0)
    }

    func update(noteId: String, _ write: NoteWrite, baseRevision: Int) async throws -> Int? {
        if offline { throw NoteSyncError.offline }
        guard let note = notes[noteId] else { throw NoteSyncError.deleted }
        guard note.revision == baseRevision else { throw NoteSyncError.conflict(revision: note.revision) }
        updates.append((noteId, write.content))
        notes[noteId] = (write.content, baseRevision + 1)
        return baseRevision + 1
    }

    func fetch(noteId: String, userId: String) async throws -> NoteServerCopy {
        if offline { throw NoteSyncError.offline }
        guard let note = notes[noteId] else { throw NoteSyncError.deleted }
        return NoteServerCopy(content: note.content, revision: note.revision)
    }

    func finalize(noteId: String, userId: String) async throws -> String { finalized.append(noteId); return "announced" }
    func delete(noteId: String, userId: String) async throws { notes[noteId] = nil }
}

@MainActor
final class CollabNoteClientTests: XCTestCase {

    private var root: URL!

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    }
    override func tearDown() async throws { try? FileManager.default.removeItem(at: root) }

    private var bundle: String { NoteSyncEnvironment.bundleSource }

    private func document() throws -> CollabDocument { try CollabDocument(bundle: bundle) }

    // ── Caret ────────────────────────────────────────────────────────────────

    func test_remoteInsertAtCollapsedCaret_leavesCaretBeforeIt() {
        let caret = NSRange(location: 5, length: 0)
        XCTAssertEqual(NoteCaret.afterInsert(caret, at: 5, length: 3), caret)
        XCTAssertEqual(NoteCaret.afterInsert(caret, at: 0, length: 3).location, 8)
        XCTAssertEqual(NoteCaret.afterInsert(caret, at: 9, length: 3), caret)
        XCTAssertEqual(NoteCaret.afterDelete(caret, at: 0, length: 2).location, 3)
    }

    // ── Documents ────────────────────────────────────────────────────────────

    func test_bundleIsInTheApp() { XCTAssertFalse(bundle.isEmpty) }

    func test_concurrentEditsWithEmojiAndFormatting_converge() throws {
        let a = try document(), b = try document()
        try a.edit([.insert(at: 0, text: "Hello 👨‍👩‍👧 world", style: NoteStyle())])
        _ = try b.apply(a.state)
        let length = "Hello 👨‍👩‍👧 world".utf16.count
        try a.edit([.insert(at: length, text: " from A 🇺🇸", style: NoteStyle(b: true))])
        try b.edit([.insert(at: 0, text: "B says 𝒳. ", style: NoteStyle(h: true))])
        _ = try a.apply(b.state)
        _ = try b.apply(a.state)
        XCTAssertEqual(a.body, b.body)
        XCTAssertEqual(a.body.plainText, "B says 𝒳. Hello 👨‍👩‍👧 world from A 🇺🇸")
        XCTAssertEqual(a.body.first?.style.h, true)
        XCTAssertEqual(a.body.last?.style.b, true)
    }

    // Protocol section 6: "Restoring a persisted document keeps its client_id".
    // The server refuses an update whose structs belong to another id, so a
    // restored document that changes id loses every unsent edit.
    func test_restoredDocument_keepsItsClientID() throws {
        let original = try document()
        try original.edit([.insert(at: 0, text: "unsent", style: NoteStyle())])
        let restored = try CollabDocument(bundle: bundle, clientID: original.clientID)
        _ = try restored.apply(original.state)
        try restored.edit([.insert(at: 6, text: "!", style: NoteStyle())])
        XCTAssertEqual(restored.clock, 7, "the yjs client id changed on restore")
    }

    // A body the importer reads (a restored draft, an offline-created group
    // note, the classic editor) must come back with the formatting it had.
    func test_htmlImport_keepsPlainBoldAndItalicApart() {
        let html = "plain <b>bold</b> <em>italic</em> <b><em>both</em></b><br>next"
        let read = htmlToAttributedString(html)
        XCTAssertEqual(attributedStringToHTML(read), html)
        XCTAssertEqual(NoteTextStyling.runs(of: htmlToAttributedString("plain words")).html, "plain words")
    }

    // ── UITextView binding ───────────────────────────────────────────────────

    private struct Editor {
        let binding = LiveTextBinding()
        let controller = RichTextEditorController()
        let view = UITextView()
        let session: LiveNoteSession
    }

    /// A session that never connects: `hasDocument` comes from restored pending text.
    private func editor(text: String) throws -> Editor {
        let store = NoteDraftStore(root: root)
        let source = try document()
        try source.edit([.insert(at: 0, text: text, style: NoteStyle())])
        _ = store.savePending(LivePending(noteId: "n1", epoch: "e", clientId: source.clientID,
                                          state: source.state, ackedClock: 0), userId: "u1")
        let session = try LiveNoteSession(noteId: "n1", userId: "u1", wsBase: "ws://127.0.0.1:9",
                                          bundle: bundle, store: store)
        let editor = Editor(session: session)
        editor.controller.textView = editor.view
        editor.binding.controller = editor.controller
        editor.binding.session = session
        session.editor = editor.binding
        editor.binding.documentReplaced()
        return editor
    }

    private func type(_ text: String, into editor: Editor) {
        editor.view.insertText(text)
        editor.binding.bodyChanged()
    }

    /// A peer starting from the editor's document.
    private func peer(of editor: Editor) throws -> CollabDocument {
        let other = try document()
        _ = try other.apply(editor.session.document.state)
        return other
    }

    private func deliver(_ other: CollabDocument, to editor: Editor) throws {
        editor.binding.willApplyRemote()
        editor.binding.remoteChange(try editor.session.document.apply(other.state))
    }

    func test_remoteTextAtTheCaret_doesNotSplitTheLocalRun() throws {
        let e = try editor(text: "start ")
        e.view.selectedRange = NSRange(location: 6, length: 0)
        type("AB", into: e)
        let other = try peer(of: e)
        try other.edit([.insert(at: 8, text: "xy", style: NoteStyle())])
        try deliver(other, to: e)
        type("CD", into: e)
        XCTAssertEqual(e.view.text, "start ABCDxy")
        _ = try other.apply(e.session.document.state)
        XCTAssertEqual(other.body.plainText, e.view.text)
    }

    func test_remoteEditsBeforeTheCaret_keepItOnTheSameText() throws {
        let e = try editor(text: "Hello world")
        e.view.selectedRange = NSRange(location: 5, length: 0)
        let other = try peer(of: e)
        try other.edit([.insert(at: 0, text: ">> ", style: NoteStyle(b: true))])
        try deliver(other, to: e)
        XCTAssertEqual(e.view.selectedRange.location, 8)
        type(",", into: e)
        XCTAssertEqual(e.view.text, ">> Hello, world")
        XCTAssertEqual(e.session.document.body.plainText, ">> Hello, world")
        XCTAssertEqual(e.session.document.body.first?.style.b, true)
    }

    func test_undo_revertsOnlyThisUsersEdit() throws {
        let e = try editor(text: "base ")
        let undo = LiveUndoManager()
        undo.session = e.session
        e.view.selectedRange = NSRange(location: 5, length: 0)
        type("mine", into: e)
        let other = try peer(of: e)
        try other.edit([.insert(at: 0, text: "theirs ", style: NoteStyle())])
        try deliver(other, to: e)
        XCTAssertTrue(undo.canUndo)
        undo.undo()
        XCTAssertEqual(e.view.text, "theirs base ")
        undo.redo()
        XCTAssertEqual(e.view.text, "theirs base mine")
    }

    func test_composingText_isNotSentUntilCommitted() throws {
        let e = try editor(text: "IME: ")
        e.view.selectedRange = NSRange(location: 5, length: 0)
        e.view.setMarkedText("にほ", selectedRange: NSRange(location: 2, length: 0))
        e.binding.bodyChanged()
        XCTAssertTrue(e.binding.isComposing)
        XCTAssertEqual(e.session.document.body.plainText, "IME: ")
        e.view.unmarkText()
        e.binding.bodyChanged()
        XCTAssertEqual(e.session.document.body.plainText, "IME: にほ")
    }

    // ── Autosave ─────────────────────────────────────────────────────────────

    private func autosave(_ api: FakeSyncAPI, draft: NoteDraft, user: String = "u1") -> (NoteAutosaveSession, NoteDraftStore) {
        let store = NoteDraftStore(root: root)
        let session = NoteAutosaveSession(draft: draft, userId: user, api: api, store: store)
        session.timing.idle = 0.05
        session.timing.most = 0.2
        return (session, store)
    }

    private func settle(_ seconds: Double = 0.4) async { try? await Task.sleep(nanoseconds: UInt64(seconds * 1e9)) }

    func test_newNote_createsOnceThenUpdates() async {
        let api = FakeSyncAPI()
        let (s, _) = autosave(api, draft: NoteDraft(key: "k1"))
        s.userChanged(NoteContent(title: "T", html: "a"))
        await settle()
        s.userChanged(NoteContent(title: "T", html: "ab"))
        await settle()
        XCTAssertEqual(api.creates.count, 1)
        XCTAssertEqual(api.updates.map(\.content.html), ["ab"])
        XCTAssertEqual(s.status, .saved)
        XCTAssertFalse(s.isUnsent)
    }

    func test_newNoteLeftEmpty_createsNothing() async {
        let api = FakeSyncAPI()
        let (s, store) = autosave(api, draft: NoteDraft(key: "k1"))
        s.userChanged(NoteContent(html: "a"))
        s.userChanged(NoteContent())
        await settle()
        s.close(finalize: true)
        await settle()
        XCTAssertTrue(api.creates.isEmpty)
        XCTAssertTrue(store.drafts(userId: "u1").isEmpty)
    }

    func test_staleSecondDevice_keepsBothVersions() async {
        let api = FakeSyncAPI()
        api.notes["n1"] = (NoteContent(title: "T", html: "newer from other device"), 3)
        let (s, _) = autosave(api, draft: NoteDraft(key: "n1", noteId: "n1",
                                                    content: NoteContent(title: "T", html: "old"), revision: 1))
        s.userChanged(NoteContent(title: "T", html: "old plus mine"))
        await settle(0.8)
        XCTAssertEqual(api.notes["n1"]?.content.html, "newer from other device")
        XCTAssertEqual(api.creates.map(\.content.html), ["old plus mine"])
        XCTAssertEqual(api.creates.first?.content.title, "T (copy)")
        XCTAssertTrue(s.conflictNotice)
        XCTAssertNotEqual(s.draft.noteId, "n1")
    }

    func test_offlineDraft_survivesRelaunchAndIsSentOnceForItsOwnUser() async {
        let api = FakeSyncAPI()
        api.offline = true
        let (s, store) = autosave(api, draft: NoteDraft(key: "k1"))
        s.userChanged(NoteContent(title: "T", html: "typed offline"))
        await settle()
        XCTAssertTrue(api.creates.isEmpty)
        XCTAssertTrue(store.drafts(userId: "someone-else").isEmpty)
        // "App killed": only what is on disk is left.
        let saved = try? XCTUnwrap(NoteDraftStore(root: root).drafts(userId: "u1").first)
        XCTAssertEqual(saved?.content.html, "typed offline")
        XCTAssertEqual(saved?.unsent, true)
        api.offline = false
        store.openKeys.removeAll()
        if let saved { await NoteAutosaveSession.flushStored(saved, userId: "u1", api: api, store: store) }
        XCTAssertEqual(api.creates.map(\.content.html), ["typed offline"])
        XCTAssertEqual(api.finalized.count, 1)
        XCTAssertTrue(store.drafts(userId: "u1").isEmpty)
    }

    func test_modeSelection_followsFlags() {
        func mode(group: String, isNew: Bool = false, revision: Bool = true, live: Bool, auto: Bool, reply: Bool = false) -> NoteSyncMode {
            .decide(isReply: reply, isReadOnly: false, groupId: group, isNew: isNew, hasRevision: revision,
                    liveNotes: live, autosave: auto)
        }
        XCTAssertEqual(mode(group: "g", live: true, auto: false), .live)
        XCTAssertEqual(mode(group: "g", live: false, auto: true), .legacy)
        XCTAssertEqual(mode(group: "", live: true, auto: true), .autosave)
        XCTAssertEqual(mode(group: "", live: false, auto: false), .legacy)
        XCTAssertEqual(mode(group: "", revision: false, live: false, auto: true), .legacy)
        XCTAssertEqual(mode(group: "g", live: true, auto: true, reply: true), .legacy)
    }
}
