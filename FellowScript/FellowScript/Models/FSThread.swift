// FSThread.swift — task 20261001-message-threads step 10: thread models, the
// wire-frame -> FSMessage mappers, and the pure policy that decides which
// long-press actions a message offers. Contract: shared-contract-v2 and
// api/routes/threads.py, api/backend/interactions/thread_send.py,
// api/backend/interactions/message_delete.py. Web reference:
// frontend/src/lib/threadsApi.js and ChatThread.jsx (actionsFor).

import Foundation

/// One row of `GET /groups/{u}/{g}/threads` (and the create-thread summary).
/// Decoding is tolerant: only `id` is required; a missing `title` becomes
/// "Thread" and missing counts become 0, so a row can never fail the page.
struct FSThreadSummary: Identifiable, Codable, Equatable {
    let id: String
    var title: String
    var rootPreview: String
    /// Present on the create-thread summary; the list rows do not carry it.
    var rootMessageId: String?
    var rootDeleted: Bool
    var replyCount: Int
    var lastActivityAt: String
    var createdBy: String?
    /// Task 20261122-app-fixes-threads-widget: live messages from others the
    /// viewer has not seen (server `unread_count`; never counts own messages).
    /// Absent on the create-thread summary and on older cached rows: 0 there
    /// means "not reported", and the next successful list fetch replaces it.
    var unreadCount: Int

    enum CodingKeys: String, CodingKey {
        case id, title
        case rootPreview    = "root_preview"
        case rootMessageId  = "root_message_id"
        case rootDeleted    = "root_deleted"
        case replyCount     = "reply_count"
        case lastActivityAt = "last_activity_at"
        case createdBy      = "created_by"
        case unreadCount    = "unread_count"
    }

    init(id: String, title: String = "Thread", rootPreview: String = "", rootMessageId: String? = nil,
         rootDeleted: Bool = false, replyCount: Int = 0, lastActivityAt: String = "", createdBy: String? = nil,
         unreadCount: Int = 0) {
        self.id = id
        self.title = title
        self.rootPreview = rootPreview
        self.rootMessageId = rootMessageId
        self.rootDeleted = rootDeleted
        self.replyCount = replyCount
        self.lastActivityAt = lastActivityAt
        self.createdBy = createdBy
        self.unreadCount = unreadCount
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        let t = (try? c.decodeIfPresent(String.self, forKey: .title)) ?? nil
        title = (t?.isEmpty == false) ? t! : "Thread"
        rootPreview = ((try? c.decodeIfPresent(String.self, forKey: .rootPreview)) ?? nil) ?? ""
        rootMessageId = (try? c.decodeIfPresent(String.self, forKey: .rootMessageId)) ?? nil
        rootDeleted = ((try? c.decodeIfPresent(Bool.self, forKey: .rootDeleted)) ?? nil) ?? false
        replyCount = ((try? c.decodeIfPresent(Int.self, forKey: .replyCount)) ?? nil) ?? 0
        lastActivityAt = ((try? c.decodeIfPresent(String.self, forKey: .lastActivityAt)) ?? nil) ?? ""
        createdBy = (try? c.decodeIfPresent(String.self, forKey: .createdBy)) ?? nil
        unreadCount = max(0, ((try? c.decodeIfPresent(Int.self, forKey: .unreadCount)) ?? nil) ?? 0)
    }
}

/// A page of the group's threads (newest activity first).
struct FSThreadsPage {
    let threads: [FSThreadSummary]
    let hasMore: Bool
    /// `{timestamp, id}` keyset cursor (the list has no seq).
    let cursorTimestamp: String?
    let cursorId: String?
}

/// Result of a message delete: the server's undo window.
struct FSMessageDeleteResult: Equatable {
    let id: String
    let undoSeconds: Int
}

// ── Wire frames -> FSMessage ──────────────────────────────────────────────────

extension FSMessage {

    /// Live `{type:"thread_message"}` frame. Carries `sender` (a username, no
    /// id lookup needed), `body` and `created_at` instead of `from_user` /
    /// `text` / `timestamp`. nil when the frame has no id or no thread id.
    init?(threadFrame json: [String: Any]) {
        guard let id = json["id"] as? String, !id.isEmpty, json["thread_id"] is String else { return nil }
        self.init(id: id,
                  text: (json["body"] as? String) ?? "",
                  mine: false,
                  sender: (json["sender"] as? String) ?? "",
                  timestamp: (json["created_at"] as? String) ?? "",
                  attachmentKind: json["attachment_kind"] as? String,
                  attachmentURL: json["attachment_url"] as? String,
                  attachmentMeta: Self.decodeMeta(json["attachment_meta"]),
                  reply: FSReplyRef(frame: json),
                  mentions: FSMention.parse(json["mentions"]),
                  senderId: (json["from_user_id"] as? String).flatMap { $0.isEmpty ? nil : $0 })
    }

    /// Live `{type:"message_restored"}` frame: everything needed to re-insert
    /// the row (sender username, body, created_at, attachment fields).
    init?(restoredFrame json: [String: Any]) {
        guard let id = json["id"] as? String, !id.isEmpty else { return nil }
        self.init(id: id,
                  text: (json["body"] as? String) ?? "",
                  mine: false,
                  sender: (json["sender"] as? String) ?? "",
                  timestamp: (json["created_at"] as? String) ?? "",
                  attachmentKind: json["attachment_kind"] as? String,
                  attachmentURL: json["attachment_url"] as? String,
                  attachmentMeta: Self.decodeMeta(json["attachment_meta"]),
                  mentions: FSMention.parse(json["mentions"]))
    }

    private static func decodeMeta(_ raw: Any?) -> FSAttachmentMeta? {
        guard let dict = raw as? [String: Any], !dict.isEmpty,
              let data = try? JSONSerialization.data(withJSONObject: dict) else { return nil }
        return try? JSONDecoder().decode(FSAttachmentMeta.self, from: data)
    }

    /// Text a Copy action puts on the pasteboard: the message text; a GIF
    /// copies its URL; image/video/file offer nothing to copy.
    var copyableText: String? {
        if attachmentKind == "gif" {
            let url = attachmentMeta?.url ?? attachmentURL
            return (url?.isEmpty == false) ? url : nil
        }
        if let kind = attachmentKind, !kind.isEmpty { return nil }
        return text.isEmpty ? nil : text
    }
}

// ── Long-press action policy ──────────────────────────────────────────────────

enum FSMessageActionKind: String, Equatable {
    case reply, goToOriginal, pin, unpin, startThread, copy, delete, report, block, reportMessage

    var title: String {
        switch self {
        case .reply:       return "Reply"
        case .goToOriginal: return "Go to original message"
        case .pin:         return "Pin message"
        case .unpin:       return "Unpin message"
        case .startThread: return "Start thread"
        case .copy:        return "Copy"
        case .delete:      return "Delete"
        case .report:      return "Report"
        case .block:       return "Block user"
        case .reportMessage: return "Report"
        }
    }

    var systemImage: String {
        switch self {
        case .reply:       return "arrowshape.turn.up.left"
        case .goToOriginal: return "arrow.up.message"
        case .pin:         return "pin"
        case .unpin:       return "pin.slash"
        case .startThread: return "bubble.left.and.bubble.right"
        case .copy:        return "doc.on.doc"
        case .delete:      return "trash"
        case .report:      return "exclamationmark.bubble"
        case .block:       return "hand.raised"
        case .reportMessage: return "flag"
        }
    }

    var isDestructive: Bool { self == .delete || self == .block }
}

/// Where a message is shown and what the caller is allowed to do. Pure value
/// so the rules are unit-testable without a view.
struct FSMessageActionContext: Equatable {
    var isGroup: Bool
    var inThread: Bool
    var threadsEnabled: Bool
    var messageDeleteEnabled: Bool
    /// True once the message has a server id (acked or fetched) and is not a
    /// failed/in-flight optimistic echo.
    var isSettled: Bool
    /// The other participant's user id when it can be resolved (a group member
    /// by username, or the DM contact); nil hides Report/Block.
    var senderUserId: String?
    /// Task 20261010-announcement-location-chat-replies: chat_replies capability
    /// on (also inside a thread since 20261122-app-fixes-threads-widget; a
    /// thread reply stays in its thread).
    var repliesEnabled: Bool = false
    /// The quoted original of this message is in the loaded list.
    var canJumpToOriginal: Bool = false
    /// Task 20261012-message-pins: message_pins capability on (pins inside a thread
    /// are scoped to that thread).
    var pinsEnabled: Bool = false
}

enum FSMessageActionPolicy {
    /// Menu items for `message`, in display order.
    ///  - thread message (task 20261122-app-fixes-threads-widget): the same menu as
    ///    a group message minus Start thread (a thread cannot start a thread) and
    ///    Delete (no delete route for thread messages); reactions are offered by
    ///    the view, not this list;
    ///  - main-chat message in a group, own: Start thread (threads on),
    ///    Copy, Delete (message_delete on);
    ///  - main-chat message in a group, others': Copy, Start thread (threads
    ///    on), Report, Block (sender resolvable);
    ///  - DM: Copy only.
    /// Copy is omitted when there is nothing to copy (image/video/file).
    static func actions(for message: FSMessage, in ctx: FSMessageActionContext) -> [FSMessageActionKind] {
        var list: [FSMessageActionKind] = []
        let canThread = !ctx.inThread && ctx.isGroup && ctx.threadsEnabled && ctx.isSettled
        let canCopy = message.copyableText != nil
        if ctx.repliesEnabled && ctx.isSettled { list.append(.reply) }
        if ctx.canJumpToOriginal { list.append(.goToOriginal) }
        // Anyone in the chat can pin or unpin; never a system line.
        if ctx.pinsEnabled && ctx.isSettled && message.systemKind == nil {
            list.append(message.pinned == true ? .unpin : .pin)
        }
        if message.mine {
            if canThread { list.append(.startThread) }
            if canCopy { list.append(.copy) }
            if !ctx.inThread && ctx.isGroup && ctx.messageDeleteEnabled && ctx.isSettled {
                list.append(.delete)
            }
        } else {
            if canCopy { list.append(.copy) }
            if canThread { list.append(.startThread) }
            // A voice message is reported as that message (below), not as its sender.
            if ctx.isGroup && ctx.isSettled && ctx.senderUserId != nil {
                if message.attachmentKindEnum != .voice { list.append(.report) }
                list.append(.block)
            }
        }
        // Task 20261128-chat-voice-messages: always last, whatever the flags say.
        if !message.mine && ctx.isSettled && message.attachmentKindEnum == .voice {
            list.append(.reportMessage)
        }
        return list
    }

    /// Relative time for a thread row ("just now", "5m ago", "3h ago", "2d ago",
    /// else a short date). Mirrors threadsApi.js relativeTime.
    static func relativeTime(_ iso: String, now: Date = Date()) -> String {
        guard let date = parseFlexibleISO8601(iso) else { return "" }
        let s = max(0, Int(now.timeIntervalSince(date).rounded()))
        if s < 60 { return "just now" }
        let m = Int((Double(s) / 60).rounded())
        if m < 60 { return "\(m)m ago" }
        let h = Int((Double(m) / 60).rounded())
        if h < 24 { return "\(h)h ago" }
        let d = Int((Double(h) / 24).rounded())
        if d < 30 { return "\(d)d ago" }
        let f = DateFormatter()
        f.dateFormat = "MMM d"
        return f.string(from: date)
    }
}

/// Insert a restored (or rolled-back) message at its time position. A row
/// whose id is already present is not inserted twice; a row that cannot be
/// placed goes to the end. Mirrors threadsApi.js insertRestored.
func fsInsertRestored(_ current: [FSMessage], _ message: FSMessage) -> [FSMessage] {
    if current.contains(where: { $0.id == message.id }) { return current }
    guard let t = parseFlexibleISO8601(message.timestamp) else { return current + [message] }
    if let idx = current.firstIndex(where: { m in
        if let mt = parseFlexibleISO8601(m.timestamp) { return mt > t }
        return false
    }) {
        var copy = current
        copy.insert(message, at: idx)
        return copy
    }
    return current + [message]
}


// ── Rename / delete (task 20261008-thread-rename-delete) ─────────────────────

/// A change to one thread, broadcast so every list that shows it (group info
/// section, group-list dropdown) and an open thread view stay consistent.
struct FSThreadChange: Equatable {
    /// `.read`: the viewer opened the thread (its unread count is now 0).
    /// `.unreadIncrement`: a live message from someone else arrived while the
    /// thread was not open.
    enum Kind: Equatable { case renamed(String), deleted, read, unreadIncrement }
    let groupId: String
    let threadId: String
    let kind: Kind
    /// Task 20261208-chat-thread-badge-spacing: on `.read`, true only when the
    /// opener knew the thread had unread messages (its list row reported
    /// `unread_count > 0`). false means "not known", never "known read".
    /// Lets the Groups-list folder badge retire one server-counted unread
    /// thread without guessing (see FSGroupThreadBadge).
    var wasUnread: Bool = false

    static let notification = Notification.Name("FSThreadChange")

    func post() {
        NotificationCenter.default.post(name: Self.notification, object: nil, userInfo: ["change": self])
    }
    static func from(_ note: Notification) -> FSThreadChange? {
        note.userInfo?["change"] as? FSThreadChange
    }
}

/// Display-side policy only. The server stays the authority (uniform 404).
enum FSThreadPolicy {
    /// Mirrors api/config/chat.json threads.title_max_length.
    static let titleMaxLength = 80

    /// Rename is creator-only; `created_by` on the list is a username.
    static func canRename(_ t: FSThreadSummary, username: String?) -> Bool {
        guard let u = username, !u.isEmpty, let c = t.createdBy, !c.isEmpty else { return false }
        return u.lowercased() == c.lowercased()
    }

    /// Delete: the thread's creator or the group owner.
    static func canDelete(_ t: FSThreadSummary, username: String?, isOwner: Bool) -> Bool {
        isOwner || canRename(t, username: username)
    }

    /// Trimmed title, or nil when blank / over the server limit.
    static func validTitle(_ raw: String) -> String? {
        let t = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty, t.count <= titleMaxLength, !t.contains("\u{0}") else { return nil }
        return t
    }
}


/// Pure unread bookkeeping for a list of thread rows, kept out of the view
/// models so it is unit-testable.
enum FSThreadUnread {
    /// Rows with the given thread's unread set to 0 (no-op when unknown).
    static func markingRead(_ rows: [FSThreadSummary], threadId: String) -> [FSThreadSummary] {
        var next = rows
        guard let i = next.firstIndex(where: { $0.id.lowercased() == threadId.lowercased() }),
              next[i].unreadCount != 0 else { return rows }
        next[i].unreadCount = 0
        return next
    }

    /// Rows with the given thread's unread bumped by one (no-op when unknown;
    /// the next fetch supplies the true count for a thread not yet listed).
    static func incrementing(_ rows: [FSThreadSummary], threadId: String) -> [FSThreadSummary] {
        var next = rows
        guard let i = next.firstIndex(where: { $0.id.lowercased() == threadId.lowercased() }) else { return rows }
        next[i].unreadCount += 1
        return next
    }

    static func accessibilitySuffix(_ thread: FSThreadSummary) -> String {
        thread.unreadCount > 0 ? ", unread" : ""
    }
}


// ── Groups-list "Threads" folder badge (task 20261208-chat-thread-badge-spacing) ──

/// Per-group "has unread threads" state behind the red dot on the collapsed
/// Threads folder row in the Chat tab's Groups list. Pure value type so the
/// rules are unit-testable; ChatViewModel owns one per group (so it survives
/// row recycling and is live before the dropdown is ever expanded).
///
/// Inputs:
/// - the server aggregate `thread_unread_count` from GET /groups/{u}/{g}
///   (number of threads with unread > 0; nil = unknown / flag off / failed),
/// - live `FSThreadChange` `.unreadIncrement` / `.read` / `.deleted`,
/// - once the dropdown has loaded, GroupThreadsViewModel's rows.
///
/// Rules (throw-not-fabricate, never clear falsely):
/// - A nil aggregate keeps the last known state (preserve cache).
/// - `.unreadIncrement` marks that thread unread, so the dot shows.
/// - `.read` clears a thread known unread by a live increment. With only the
///   server aggregate, it retires one counted thread only when the opener knew
///   the thread was unread (`wasUnread`); otherwise the dot stays until rows or
///   the next refresh say otherwise. Reading the same thread twice is a no-op.
/// - Complete rows (no further page) fetched no earlier than the aggregate are
///   authoritative for the threads they list.
struct FSGroupThreadBadge: Equatable {
    /// Server-counted unread threads whose ids are not known, minus those since
    /// retired by a known-unread `.read`. nil = no aggregate seen yet.
    private(set) var pending: Int?
    /// Threads (lowercased ids) known unread from live increments since the seed.
    private(set) var unreadIds: Set<String> = []
    /// Threads (lowercased ids) read since the seed, so a repeat `.read` does
    /// not retire a second server-counted thread.
    private(set) var readIds: Set<String> = []
    /// When the aggregate was applied (nil before the first one).
    private(set) var seededAt: Date?

    init() {}

    /// Applies a fresh server aggregate. nil (field missing, undecodable,
    /// omitted because the flag is off or the server query failed) keeps the
    /// current state instead of clearing or inventing one.
    func seeded(serverCount: Int?, at date: Date) -> FSGroupThreadBadge {
        guard let n = serverCount else { return self }
        var next = FSGroupThreadBadge()
        next.pending = max(0, n)
        next.seededAt = date
        return next
    }

    /// Folds one thread change. Changes for other groups are the caller's to filter.
    func applying(_ change: FSThreadChange) -> FSGroupThreadBadge {
        let tid = change.threadId.lowercased()
        var next = self
        switch change.kind {
        case .unreadIncrement:
            next.unreadIds.insert(tid)
            next.readIds.remove(tid)
        case .read:
            if next.unreadIds.remove(tid) != nil {
                next.readIds.insert(tid)
            } else if next.readIds.contains(tid) {
                return self
            } else if change.wasUnread, let p = next.pending, p > 0 {
                next.pending = p - 1
                next.readIds.insert(tid)
            } else {
                // Unknown whether this thread was one of the counted ones: keep.
                return self
            }
        case .deleted:
            next.unreadIds.remove(tid)
        case .renamed:
            return self
        }
        return next
    }

    /// Whether the folder row shows the dot.
    /// - Parameters:
    ///   - rows: the dropdown's thread rows once it has loaded, else nil.
    ///   - rowsComplete: true when no further page of threads exists.
    ///   - rowsFetchedAt: when the rows last came from a successful fetch (nil
    ///     for rows that only came from the disk cache).
    func hasUnread(rows: [FSThreadSummary]? = nil, rowsComplete: Bool = false, rowsFetchedAt: Date? = nil) -> Bool {
        if let rows, rows.contains(where: { $0.unreadCount > 0 }) { return true }
        if let rows, rowsComplete, let fetched = rowsFetchedAt, seededAt.map({ fetched >= $0 }) ?? true {
            // The rows already carry live increments/reads for listed threads;
            // only a live increment on a thread not listed (new since) adds.
            let listed = Set(rows.map { $0.id.lowercased() })
            return !unreadIds.subtracting(listed).isEmpty
        }
        return !unreadIds.isEmpty || (pending ?? 0) > 0
    }

    /// Seeds per-group badges (keyed by lowercased group id) from a contacts
    /// list. `onlyMissing` is for the disk-cache render: it fills groups with
    /// no state yet and never overwrites live state with an older cached value.
    static func seeding(_ badges: [String: FSGroupThreadBadge], from contacts: [FSContact],
                        at date: Date, onlyMissing: Bool = false) -> [String: FSGroupThreadBadge] {
        var next = badges
        for c in contacts where c.type == .group {
            let key = c.id.lowercased()
            if onlyMissing, next[key] != nil { continue }
            next[key] = (next[key] ?? FSGroupThreadBadge()).seeded(serverCount: c.threadUnreadCount, at: date)
        }
        return next
    }

    /// Accessibility value for the folder row; the dot itself stays hidden.
    static func accessibilityValue(expanded: Bool, hasUnread: Bool) -> String {
        (expanded ? "Expanded" : "Collapsed") + (hasUnread ? ", unread threads" : "")
    }
}
