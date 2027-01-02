// LiveNoteSession.swift — one live group note over the WebSocket of
// docs/architecture/collab-notes-protocol.md.
//
// A send is always "everything of mine the server has not acknowledged"
// (document.update(since:)), so a dropped ack, a reconnect, and a `cap` or
// `content` rejection all recover by sending again once the text is fixed,
// without discarding the document.

import Foundation
import Combine
import Network

struct LivePerson: Equatable, Identifiable {
    var ref: String
    var username: String
    var photoURL: String?
    var canEdit: Bool
    var anonymous: Bool
    var id: String { ref }

    init(ref: String, username: String, photoURL: String? = nil, canEdit: Bool = true, anonymous: Bool = false) {
        self.ref = ref; self.username = username; self.photoURL = photoURL
        self.canEdit = canEdit; self.anonymous = anonymous
    }

    init?(_ object: [String: Any]) {
        guard let ref = object["ref"] as? String else { return nil }
        self.init(ref: ref, username: object["username"] as? String ?? "Someone",
                  photoURL: object["photo_url"] as? String,
                  canEdit: object["can_edit"] as? Bool ?? false,
                  anonymous: object["anonymous"] as? Bool ?? false)
    }
}

/// Typed before the first sync of a brand-new note.
struct LiveSeed {
    var title: String
    var body: [NoteTextRun]
    var verses: [CollabVerse]
}

protocol LiveNoteEditing: AnyObject {
    /// True while the keyboard is composing (IME); remote changes wait.
    var isComposing: Bool { get }
    /// Called before the document changes under the editor, so its own
    /// latest keystrokes are in the document first.
    func willApplyRemote()
    /// The document was (re)loaded as a whole.
    func documentReplaced()
    func remoteChange(_ change: NoteRemoteChange)
    /// Typed into an editor that had no document yet.
    func seed() -> LiveSeed?
}

final class LiveNoteSession: ObservableObject {
    enum Link: Equatable { case connecting, online, reconnecting, offline }
    enum Status: Equatable { case connecting, saved, saving, reconnecting, offline, notSaved, viewOnly }
    enum End: Equatable { case accessLost, unavailable, signedOut, outdated, featureOff }
    struct Pill: Equatable { var text: String; var person: LivePerson; var joined: Bool }

    @Published private(set) var status: Status = .connecting
    @Published private(set) var canEdit = false
    @Published private(set) var isOwner = false
    @Published private(set) var isPublic = false
    @Published private(set) var settingPublic = false
    @Published private(set) var publicError: String? = nil
    @Published private(set) var hasDocument = false
    @Published private(set) var everSynced = false
    @Published private(set) var refusal: String? = nil
    @Published private(set) var notice: String? = nil
    @Published private(set) var recovery: NoteRecovery? = nil
    @Published private(set) var ended: End? = nil
    @Published private(set) var people: [LivePerson] = []
    @Published private(set) var pill: Pill? = nil
    @Published private(set) var arrivedRef: String? = nil
    @Published private(set) var openTimedOut = false
    /// Bumped on every document change, for the reader.
    @Published private(set) var version = 0

    let noteId: String
    let userId: String
    private let wsBase: String
    private let bundle: String
    private let store: NoteDraftStore
    private let persists: Bool
    weak var editor: LiveNoteEditing?
    var onSessionEnded: () -> Void = {}
    var announce: (String) -> Void = { _ in }
    /// Asked after a 4404, which is both "no access" and "live editing is off
    /// for this session". nil = could not tell.
    var recheckGate: () async -> Bool? = { true }
    private var rechecked = false
    /// The server holds everything typed here.
    var onDelivered: () -> Void = {}

    private(set) var document: CollabDocument
    private var epoch: String? = nil
    private var ackedClock = 0
    private var localGeneration = 0
    private var ackedGeneration = 0
    private var sent: (seq: Int, generation: Int, clock: Int)? = nil
    private var seq = 0

    private var socket: URLSessionWebSocketTask? = nil
    private var attempt = 0
    private var link: Link = .connecting
    private var started = false
    private var welcomed = false
    private var networkUp = true
    private var monitor: NWPathMonitor? = nil
    private var lastHeard = Date()
    private var held: [[String: Any]] = []
    private var firstSnapshot = true
    private var pendingJoins: [LivePerson] = []

    private var sendTimer: Task<Void, Never>? = nil
    private var reconnectTimer: Task<Void, Never>? = nil
    private var watchdog: Task<Void, Never>? = nil
    private var savingTimer: Task<Void, Never>? = nil
    private var reconnectingTimer: Task<Void, Never>? = nil
    private var pillTimer: Task<Void, Never>? = nil
    private var holdTimer: Task<Void, Never>? = nil
    private var persistTimer: Task<Void, Never>? = nil

    static let maxFrame = 4 * 1024 * 1024

    /// `persists` false for the read-only reader, which never holds unsent text.
    init(noteId: String, userId: String, wsBase: String, bundle: String,
         store: NoteDraftStore = .shared, persists: Bool = true) throws {
        self.noteId = noteId
        self.userId = userId
        self.wsBase = wsBase
        self.bundle = bundle
        self.store = store
        self.persists = persists
        if persists, let pending = store.pending(noteId, userId: userId) {
            let restored = try CollabDocument(bundle: bundle, clientID: pending.clientId)
            _ = try restored.apply(pending.state)
            document = restored
            epoch = pending.epoch
            ackedClock = pending.ackedClock
            localGeneration = 1
            hasDocument = true
            canEdit = true
        } else {
            document = try CollabDocument(bundle: bundle)
        }
        if persists { recovery = store.recoveries(userId: userId).first { $0.noteId == noteId } }
    }

    var isUnacked: Bool { localGeneration != ackedGeneration }

    // ── Lifecycle ────────────────────────────────────────────────────────────

    func start() {
        guard !started, ended == nil else { return }
        started = true
        let monitor = NWPathMonitor()
        self.monitor = monitor
        monitor.pathUpdateHandler = { [weak self] path in
            let up = path.status == .satisfied
            Task { @MainActor [weak self] in self?.network(up) }
        }
        monitor.start(queue: DispatchQueue(label: "live-note-path"))
        watchdog = Task { [weak self] in
            var waited = 0
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                guard let self else { return }
                waited += 1
                if waited == 8, !self.everSynced { self.openTimedOut = true; self.refresh() }
                // The server pings every 25 s.
                if self.welcomed, Date().timeIntervalSince(self.lastHeard) > 60 { self.drop() }
            }
        }
        connect()
    }

    /// Stops the socket. Unsent changes stay on the device.
    func stop() {
        persistNow()
        started = false
        welcomed = false
        monitor?.cancel(); monitor = nil
        for task in [sendTimer, reconnectTimer, watchdog, savingTimer, reconnectingTimer, pillTimer, holdTimer] { task?.cancel() }
        socket?.cancel(with: .normalClosure, reason: nil)
        socket = nil
        link = .connecting
    }

    func foregrounded() {
        guard started, ended == nil else { return }
        if socket == nil { attempt = 0; connect() }
    }

    private func network(_ up: Bool) {
        guard up != networkUp else { return }
        networkUp = up
        if up { attempt = 0; if started, ended == nil { drop() } }
        else { drop() }
    }

    private func connect() {
        reconnectTimer?.cancel()
        guard started, ended == nil, socket == nil,
              let url = URL(string: "\(wsBase)/notes/ws/\(userId)/\(noteId)") else { return }
        let task = URLSession.shared.webSocketTask(with: url)
        task.maximumMessageSize = Self.maxFrame
        socket = task
        welcomed = false
        sent = nil
        held = []
        lastHeard = Date()
        task.resume()
        var hello: [String: Any] = ["t": "hello", "v": 1, "client_id": document.clientID,
                                    "sv": hasDocument && epoch != nil ? document.stateVector : ""]
        hello["epoch"] = epoch ?? NSNull() as Any
        send(hello)
        receive(task)
    }

    private func receive(_ task: URLSessionWebSocketTask) {
        task.receive { [weak self] result in
            Task { @MainActor [weak self] in
                guard let self, self.socket === task else { return }
                switch result {
                case .success(let message):
                    if case .string(let text) = message,
                       let object = (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any] {
                        self.lastHeard = Date()
                        self.handle(object)
                    }
                    if self.socket === task { self.receive(task) }
                case .failure:
                    self.closed(code: task.closeCode.rawValue,
                                status: (task.response as? HTTPURLResponse)?.statusCode)
                }
            }
        }
    }

    private func send(_ object: [String: Any]) {
        guard let socket, let data = try? JSONSerialization.data(withJSONObject: object) else { return }
        socket.send(.string(String(decoding: data, as: UTF8.self))) { _ in }
    }

    private func drop() {
        guard let socket else {
            if started, ended == nil, networkUp { connect() }
            return
        }
        socket.cancel(with: .goingAway, reason: nil)
        closed(code: 1006, status: nil)
    }

    private func closed(code: Int, status: Int?) {
        socket = nil
        welcomed = false
        sent = nil
        sendTimer?.cancel()
        people = []
        pill = nil
        firstSnapshot = true
        switch code {
        case 4404: return recheck()
        case 4401: onSessionEnded(); return finish(.signedOut)
        case 4426: return finish(.outdated)
        case 4409: resync(reason: nil); return
        case 4413: refusal = "This change is too large to save. Your text is kept."
        default: break
        }
        if status == 403 { onSessionEnded(); return finish(.signedOut) }
        retryLater(code)
    }

    private func retryLater(_ code: Int) {
        guard started else { return }
        attempt += 1
        linkLost()
        var delay = min(30, pow(2, Double(min(attempt - 1, 5)))) * Double.random(in: 0.8...1.2)
        if code == 4429 { delay = max(delay, 30) }
        reconnectTimer?.cancel()
        reconnectTimer = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard !Task.isCancelled else { return }
            self?.connect()
        }
    }

    /// Access is only declared lost once the server still says live editing is on
    /// for this session and refuses a second time. Unsent text stays on disk.
    private func recheck() {
        guard started, ended == nil else { return }
        persistNow()
        Task { [weak self] in
            guard let gate = self?.recheckGate else { return }
            let allowed = await gate()
            guard let self, self.started, self.ended == nil, self.socket == nil else { return }
            switch allowed {
            case false?: self.finish(.featureOff)
            case true?:
                if self.rechecked { self.finish(.accessLost) }
                else { self.rechecked = true; self.connect() }
            case nil: self.retryLater(4404)
            }
        }
    }

    private func linkLost() {
        if !networkUp || attempt >= 3 { setLink(.offline); return }
        guard link == .online, everSynced else { return }
        // Only shown if the drop outlasts 2 s.
        reconnectingTimer?.cancel()
        reconnectingTimer = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            guard !Task.isCancelled, let self, !self.welcomed else { return }
            self.setLink(.reconnecting)
        }
    }

    private func setLink(_ next: Link) {
        let was = link
        link = next
        if next == .offline, was != .offline { announce("Offline") }
        if next == .online, was == .offline || was == .reconnecting { announce("Reconnected") }
        refresh()
    }

    private func finish(_ end: End) {
        guard ended == nil else { return }
        if end == .accessLost, !everSynced {
            // Also what a switched-off feature looks like; the caller checks.
            ended = .unavailable
        } else {
            ended = end
        }
        if end == .accessLost {
            keepRecovery(reason: "You no longer have access to this note.")
            store.removePending(noteId, userId: userId)
            persistTimer?.cancel()
            ackedGeneration = localGeneration
            announce("You no longer have access to this note.")
            stop()
        } else {
            stop()
        }
    }

    // ── Messages ─────────────────────────────────────────────────────────────

    private func handle(_ message: [String: Any]) {
        let type = message["t"] as? String ?? ""
        if type == "ping" { send(["t": "pong"]); return }
        if type == "welcome" || type == "update" {
            if !held.isEmpty || editor?.isComposing == true { hold(message); return }
        }
        switch type {
        case "welcome": welcome(message)
        case "update": applyRemote(message["u"] as? String ?? "")
        case "ack": ack(message["seq"] as? Int ?? 0)
        case "reject": reject(message["seq"] as? Int ?? 0, message["code"] as? String ?? "", message["message"] as? String ?? "")
        case "mode": mode(message["mode"] as? String == "edit", public: message["public"] as? Bool ?? isPublic)
        case "presence": presence((message["people"] as? [[String: Any]] ?? []).compactMap { LivePerson($0) })
        case "notice":
            notice = message["message"] as? String
            if let notice { announce(notice) }
        default: break
        }
    }

    private func hold(_ message: [String: Any]) {
        held.append(message)
        holdTimer?.cancel()
        holdTimer = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 100_000_000)
                guard let self else { return }
                if self.editor?.isComposing != true { self.releaseHeld(); return }
            }
        }
    }

    /// Composition ended: apply what arrived meanwhile.
    func releaseHeld() {
        guard editor?.isComposing != true else { return }
        let messages = held
        held = []
        holdTimer?.cancel()
        for message in messages { handle(message) }
    }

    private func welcome(_ message: [String: Any]) {
        let newEpoch = message["epoch"] as? String
        let reset = message["reset"] as? Bool ?? false
        let first = !hasDocument
        do {
            var replaced = first
            if reset || (epoch == nil && hasDocument) {
                // A different history of the same text: merging would duplicate it.
                keepRecovery(reason: "This note was reset on the server.")
                document = try CollabDocument(bundle: bundle, clientID: document.clientID)
                ackedClock = 0
                ackedGeneration = localGeneration
                store.removePending(noteId, userId: userId)
                replaced = true
            }
            if !replaced { editor?.willApplyRemote() }
            let change = try document.apply(message["u"] as? String ?? "")
            epoch = newEpoch
            welcomed = true
            rechecked = false
            hasDocument = true
            everSynced = true
            openTimedOut = false
            attempt = 0
            reconnectingTimer?.cancel()
            canEdit = message["mode"] as? String == "edit"
            isOwner = message["owner"] as? Bool ?? false
            isPublic = message["public"] as? Bool ?? false
            version += 1
            if first, canEdit, let seed = editor?.seed() { apply(seed) }
            if replaced { editor?.documentReplaced() } else { editor?.remoteChange(change) }
            setLink(.online)
            if !canEdit, isUnacked { dropUnsent(reason: "You can now only view this note.") }
            else if isUnacked { sendNow() }
            if !isUnacked { onDelivered() }
        } catch {
            resync(reason: nil)
        }
    }

    private func apply(_ seed: LiveSeed) {
        var changed = false
        if !seed.title.isEmpty { changed = document.setTitle(seed.title + document.title) || changed }
        let ops = NoteTextDiff.ops(old: [], new: seed.body, caret: nil)
        if !ops.isEmpty { try? document.edit(ops); changed = true }
        for verse in seed.verses { changed = document.addVerse(verse) || changed }
        if changed { localGeneration += 1; schedulePersist() }
    }

    private func applyRemote(_ update: String) {
        do {
            editor?.willApplyRemote()
            let change = try document.apply(update)
            version += 1
            editor?.remoteChange(change)
        } catch {
            resync(reason: nil)
        }
    }

    private func ack(_ number: Int) {
        guard let sent, sent.seq == number else { return }
        ackedClock = sent.clock
        ackedGeneration = sent.generation
        self.sent = nil
        refusal = nil
        if isUnacked { scheduleSend() } else {
            persistTimer?.cancel()
            store.removePending(noteId, userId: userId)
            savingTimer?.cancel()
            onDelivered()
        }
        refresh()
    }

    private func reject(_ number: Int, _ code: String, _ message: String) {
        guard let sent, sent.seq == number else { return }
        self.sent = nil
        switch code {
        case "rate":
            scheduleSend(after: 2)
        case "cap", "content":
            // Kept in the editor; the next edit sends the whole difference again.
            refusal = message
            announce("Not saved. \(message)")
            refresh()
            if localGeneration != sent.generation { scheduleSend(after: 1) }
        case "view_only":
            mode(false, public: false)
        default:
            resync(reason: message)
        }
    }

    private func mode(_ edit: Bool, public isOn: Bool) {
        let was = canEdit
        canEdit = edit
        isPublic = isOn
        settingPublic = false
        if was, !edit {
            announce("View only")
            if isUnacked { dropUnsent(reason: "The owner turned off group editing.") }
        } else if !was, edit, welcomed {
            announce("You can edit this note again")
        }
        refresh()
    }

    private func dropUnsent(reason: String) { resync(reason: reason) }

    /// Keep what was not saved, throw the document away and load it fresh.
    private func resync(reason: String?) {
        keepRecovery(reason: reason)
        store.removePending(noteId, userId: userId)
        persistTimer?.cancel()
        sent = nil
        epoch = nil
        ackedClock = 0
        ackedGeneration = localGeneration
        hasDocument = false
        held = []
        guard let fresh = try? CollabDocument(bundle: bundle) else { return finish(.outdated) }
        document = fresh
        socket?.cancel(with: .normalClosure, reason: nil)
        socket = nil
        welcomed = false
        connect()
    }

    private func keepRecovery(reason: String?) {
        guard persists, isUnacked else { return }
        let text = document.unsentText(since: ackedClock)
        guard !text.isEmpty else { notice = "Your last change wasn't saved."; return }
        var item = recovery ?? NoteRecovery(noteId: noteId, title: document.title, text: "")
        item.text = text
        item.reason = reason
        recovery = item
        store.save(item, userId: userId)
    }

    func discardRecovery() {
        if let recovery { store.removeRecovery(recovery.id, userId: userId) }
        recovery = nil
    }

    // ── Presence ─────────────────────────────────────────────────────────────

    private func presence(_ next: [LivePerson]) {
        let before = people
        people = next
        // No animation for the first list after a (re)connect.
        if firstSnapshot { firstSnapshot = false; return }
        let joined = next.filter { p in !before.contains { $0.ref == p.ref } }
        let left = before.filter { p in !next.contains { $0.ref == p.ref } }
        if !joined.isEmpty {
            arrivedRef = joined.last?.ref
            pendingJoins += joined
            let names = pendingJoins[0].username
            let text = pendingJoins.count == 1 ? "\(names) joined"
                : "\(names) and \(pendingJoins.count - 1) \(pendingJoins.count == 2 ? "other" : "others") joined"
            show(Pill(text: text, person: pendingJoins[0], joined: true), for: 2.5)
        } else if let person = left.first, pill?.joined != true {
            show(Pill(text: "\(person.username) left", person: person, joined: false), for: 2)
        }
    }

    private func show(_ next: Pill, for seconds: TimeInterval) {
        pill = next
        announce(next.text)
        pillTimer?.cancel()
        pillTimer = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            guard !Task.isCancelled, let self else { return }
            self.pill = nil
            self.arrivedRef = nil
            self.pendingJoins = []
        }
    }

    // ── Local edits ──────────────────────────────────────────────────────────

    private var editable: Bool { hasDocument && canEdit && ended == nil }

    func edit(_ ops: [NoteEditOp]) {
        guard editable, !ops.isEmpty else { return }
        do { try document.edit(ops) } catch { resync(reason: nil); return }
        changed()
    }

    func setTitle(_ title: String) { if editable, document.setTitle(title) { changed() } }
    func addVerse(_ verse: CollabVerse) { if editable, document.addVerse(verse) { changed() } }
    func removeVerse(_ verse: CollabVerse) { if editable, document.removeVerse(verse) { changed() } }

    func canUndo(redo: Bool) -> Bool { editable && document.canUndo(redo: redo) }

    func undo(redo: Bool) {
        guard editable else { return }
        editor?.willApplyRemote()
        guard let change = document.undo(redo: redo) else { return }
        editor?.remoteChange(change)
        changed()
    }

    private func changed() {
        localGeneration += 1
        notice = nil
        version += 1
        schedulePersist()
        scheduleSend()
        if link == .online, refusal == nil, savingTimer == nil || savingTimer?.isCancelled == true {
            savingTimer = Task { [weak self] in
                // "Saving…" only when an edit stays unacknowledged for a second.
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                guard !Task.isCancelled, let self else { return }
                self.savingTimer = nil
                if self.isUnacked, self.status == .saved { self.status = .saving }
            }
        }
    }

    private func scheduleSend(after delay: TimeInterval = 0.1) {
        sendTimer?.cancel()
        sendTimer = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard !Task.isCancelled else { return }
            self?.sendNow()
        }
    }

    /// At most one unacknowledged update per connection.
    func sendNow() {
        guard welcomed, canEdit, sent == nil, isUnacked else { return }
        seq += 1
        let clock = document.clock
        sent = (seq, localGeneration, clock)
        // On disk before the server has it: a document restored from an older
        // copy would reuse clocks the server already holds under this client id.
        persistNow()
        send(["t": "update", "seq": seq, "u": document.update(since: ackedClock), "clock": clock])
    }

    func setPublic(_ value: Bool) {
        guard isOwner, welcomed else { return }
        settingPublic = true
        publicError = nil
        send(["t": "set_public", "public": value])
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: 5_000_000_000)
            guard let self, self.settingPublic else { return }
            self.settingPublic = false
            if self.isPublic != value { self.publicError = "Couldn't change who can edit. Try again." }
        }
    }

    // ── Persistence and status ───────────────────────────────────────────────

    private func schedulePersist() {
        guard persists, persistTimer == nil || persistTimer?.isCancelled == true else { return }
        persistTimer = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 300_000_000)
            guard !Task.isCancelled else { return }
            self?.persistNow()
        }
    }

    func persistNow() {
        persistTimer?.cancel()
        guard persists, isUnacked, hasDocument, ended != .accessLost, ended != .unavailable else { return }
        _ = store.savePending(LivePending(noteId: noteId, epoch: epoch, clientId: document.clientID,
                                          state: document.state, ackedClock: ackedClock), userId: userId)
    }

    /// Flush and wait up to `limit`; true when the server has everything.
    func flush(waiting limit: TimeInterval) async -> Bool {
        releaseHeld()
        sendNow()
        let end = Date().addingTimeInterval(limit)
        while isUnacked, welcomed, refusal == nil, Date() < end {
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        persistNow()
        return !isUnacked
    }

    private func refresh() {
        let next: Status
        if refusal != nil { next = .notSaved }
        else if link == .offline || (openTimedOut && !everSynced) { next = .offline }
        else if link == .reconnecting { next = .reconnecting }
        else if !everSynced { next = .connecting }
        else if !canEdit { next = .viewOnly }
        else if !isUnacked { next = .saved }
        // Only an edit made while already "Saved" gets the one-second grace.
        else { next = status == .saved || status == .viewOnly ? .saved : .saving }
        if next != status { status = next }
        if next == .offline || next == .reconnecting { people = [] }
    }

    // ── Headless create (a new group note whose editor is gone) ──────────────

    /// Opens the note, adds `seed`, and waits for the server to have it.
    static func deliver(_ seed: LiveSeed, noteId: String, userId: String, wsBase: String,
                        bundle: String, store: NoteDraftStore, limit: TimeInterval = 15,
                        recheckGate: @escaping () async -> Bool? = { true }) async -> Bool {
        final class Seeder: LiveNoteEditing {
            var pending: LiveSeed?
            var isComposing: Bool { false }
            init(_ seed: LiveSeed) { pending = seed }
            func willApplyRemote() {}
            func documentReplaced() {}
            func remoteChange(_ change: NoteRemoteChange) {}
            func seed() -> LiveSeed? { defer { pending = nil }; return pending }
        }
        guard let session = try? LiveNoteSession(noteId: noteId, userId: userId, wsBase: wsBase,
                                                 bundle: bundle, store: store) else { return false }
        let seeder = Seeder(seed)
        session.editor = seeder
        session.recheckGate = recheckGate
        session.start()
        let end = Date().addingTimeInterval(limit)
        while Date() < end, session.ended == nil, !(session.everSynced && !session.isUnacked), session.refusal == nil {
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        let done = session.everSynced && !session.isUnacked
        session.stop()
        // Delivered, or held on the device as pending live edits.
        return done || (seeder.pending == nil && store.pending(noteId, userId: userId) != nil)
    }
}
