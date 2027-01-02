// Core data models — mirror the JSON shapes used by the FellowScript backend API.
// All Codable so they decode directly from API responses.

import Foundation

/// Decodes a field that's allowed to be entirely absent from a partial server
/// row (returns `defaultValue`, exactly as the old `(try? ...) ?? default`
/// call sites did), but no longer treats a field that's *present with the
/// wrong shape* the same as one that's simply missing: `DecodingError`
/// cases other than `.keyNotFound` (a type mismatch from an API contract
/// change, a server bug, a bad migration) are logged instead of being
/// silently masked behind the same plausible-looking default, mirroring
/// `NetworkService.decode(endpoint:)`'s existing handling of this exact
/// class of problem (compile-errors #4).
private func decodeLenient<Key: CodingKey, T: Decodable>(
    _ container: KeyedDecodingContainer<Key>,
    forKey key: Key,
    default defaultValue: T,
    type: String
) -> T {
    do {
        return try container.decode(T.self, forKey: key)
    } catch DecodingError.keyNotFound {
        return defaultValue
    } catch {
        print("[Models] \(type) — field \"\(key.stringValue)\" present but malformed, using default \(defaultValue): \(error)")
        return defaultValue
    }
}

// ── User ──────────────────────────────────────────────────────────────────────
struct FSUser: Codable, Identifiable {
    let user_id:  String
    let username: String
    let email:    String
    var friends:     [String]          = []
    var groups:      [String]          = []
    var notes:       [String: FSNote]  = [:]
    var highlights:  [String: String]  = [:]
    var timezone:    String            = "UTC"
    // True when this account predates a material Terms of Service change
    // (e.g. the Guideline 1.2 zero-tolerance rewrite) and must re-accept
    // before continuing — set only by login/signup responses, never sent.
    var terms_reaccept_required: Bool  = false
    // Email-code 2FA toggle state (see AccountView's Two-Factor
    // Authentication section) — reflects the account's current setting.
    var mfa_enabled: Bool = false
    // True when an Apple sign-in created this account without a real name/email
    // (Apple only ever supplies them on the very first authorization for a given
    // Apple ID + app — a missed grant can never be recovered from Apple again).
    // The client should prompt the user to set both manually.
    var needs_profile_completion: Bool = false
    // Task 20260905-profile-photo: a freshly-issued, short-lived presigned
    // GET the backend resolves server-side from the user's (never-exposed)
    // `profile_photo_key` column wherever a user is serialized (GET/PUT
    // /user/{id}, friends list/requests/activity, note author lookup) --
    // nil when the user has no photo set. Every avatar-rendering surface
    // must fall back to the existing initials treatment when this is nil
    // or fails to load, never a broken image.
    var profile_photo_url: String? = nil

    var id: String { user_id }
    var initials: String { String(username.prefix(1)).uppercased() }
}

// Moved to extension so Swift still synthesizes the memberwise initializer
// (custom inits in the struct body suppress it).
// Only user_id/username/email are required; all other fields fall back to
// defaults when absent from the server response (login/signup omit notes).
extension FSUser {
    init(from decoder: Decoder) throws {
        let c       = try decoder.container(keyedBy: CodingKeys.self)
        user_id     = try c.decode(String.self, forKey: .user_id)
        username    = try c.decode(String.self, forKey: .username)
        email       = try c.decode(String.self, forKey: .email)
        friends     = decodeLenient(c, forKey: .friends,    default: [],    type: "FSUser")
        groups      = decodeLenient(c, forKey: .groups,     default: [],    type: "FSUser")
        notes       = decodeLenient(c, forKey: .notes,      default: [:],   type: "FSUser")
        highlights  = decodeLenient(c, forKey: .highlights, default: [:],   type: "FSUser")
        timezone    = decodeLenient(c, forKey: .timezone,   default: "UTC", type: "FSUser")
        terms_reaccept_required = decodeLenient(c, forKey: .terms_reaccept_required, default: false, type: "FSUser")
        mfa_enabled = decodeLenient(c, forKey: .mfa_enabled, default: false, type: "FSUser")
        needs_profile_completion = decodeLenient(c, forKey: .needs_profile_completion, default: false, type: "FSUser")
        profile_photo_url = decodeLenient(c, forKey: .profile_photo_url, default: nil, type: "FSUser")
    }
}

// ── Blocked user (Guideline 1.2) ──────────────────────────────────────────────
struct FSBlockedUser: Codable, Identifiable {
    let user_id:  String
    var username: String = ""
    var id: String { user_id }
}

// ── Subscription ────────────────────────────────────────────────────────────
// Mirrors api/schemas/subscription.py. Only the fields the UI needs are decoded;
// every field is defensive (try? … ?? default) so a partial server row still loads.
struct FSSubscription: Codable, Identifiable {
    var id:           String = ""
    var user_id:      String = ""    // the host who owns the plan
    var plan_type:    String = "free"         // "free" | "group"
    var provider:     String = ""    // "stripe" | "apple"
    var status:       String = "inactive"
    var price_cents:  Int    = 0
    var max_members:  Int    = 1
    var card_brand:   String = ""
    var card_last4:   String = ""
    var is_trial:     Bool   = false
    var trial_days_remaining: Int = 0
    var next_billing_date: String = ""   // ISO-ish "2026-08-15 19:42:23+00:00"

    enum CodingKeys: String, CodingKey {
        case id, user_id, plan_type, provider, status, price_cents, max_members
        case card_brand, card_last4, is_trial, trial_days_remaining, next_billing_date
    }

    init(id: String = "", user_id: String = "", plan_type: String = "free",
         status: String = "inactive", price_cents: Int = 0, max_members: Int = 1) {
        self.id = id; self.user_id = user_id; self.plan_type = plan_type
        self.status = status; self.price_cents = price_cents; self.max_members = max_members
    }

    init(from decoder: Decoder) throws {
        let c        = try decoder.container(keyedBy: CodingKeys.self)
        id           = decodeLenient(c, forKey: .id,          default: "",         type: "FSSubscription")
        user_id      = decodeLenient(c, forKey: .user_id,     default: "",         type: "FSSubscription")
        plan_type    = decodeLenient(c, forKey: .plan_type,   default: "free",     type: "FSSubscription")
        provider     = decodeLenient(c, forKey: .provider,    default: "",         type: "FSSubscription")
        status       = decodeLenient(c, forKey: .status,      default: "inactive", type: "FSSubscription")
        price_cents  = decodeLenient(c, forKey: .price_cents, default: 0,          type: "FSSubscription")
        max_members  = decodeLenient(c, forKey: .max_members, default: 1,          type: "FSSubscription")
        card_brand   = decodeLenient(c, forKey: .card_brand,  default: "",         type: "FSSubscription")
        card_last4   = decodeLenient(c, forKey: .card_last4,  default: "",         type: "FSSubscription")
        is_trial     = decodeLenient(c, forKey: .is_trial,    default: false,      type: "FSSubscription")
        trial_days_remaining = decodeLenient(c, forKey: .trial_days_remaining, default: 0,  type: "FSSubscription")
        next_billing_date    = decodeLenient(c, forKey: .next_billing_date,    default: "", type: "FSSubscription")
    }

    var priceLabel: String { String(format: "$%.2f", Double(price_cents) / 100) }
    func isHost(_ userId: String) -> Bool { user_id == userId }

    // "2026-08-15 19:42:23+00:00" → "Aug 15, 2026"
    var nextBillingLabel: String {
        guard !next_billing_date.isEmpty else { return "" }
        let iso = next_billing_date.replacingOccurrences(of: " ", with: "T")
        let parsers: [ISO8601DateFormatter.Options] = [
            [.withInternetDateTime, .withFractionalSeconds], [.withInternetDateTime],
        ]
        for opts in parsers {
            let f = ISO8601DateFormatter(); f.formatOptions = opts
            if let d = f.date(from: iso) {
                let out = DateFormatter(); out.dateStyle = .medium
                return out.string(from: d)
            }
        }
        return ""
    }
}

// ── Free-tier usage ────────────────────────────────────────────────────────────
// Mirrors GET /subscriptions/user/{id}/usage (api/backend/subscription/limits.py).
// Free users are capped; subscribed users report `unlimited`.

struct FSUsageResource: Codable {
    var unlimited: Bool = false
    var used:      Int  = 0
    var limit:     Int  = 0
    var remaining: Int? = nil   // null when unlimited
}

/// Per-note text length limit for the caller's plan (server-authoritative;
/// free 30,000 / paid 100,000 at time of writing -- never hardcode, read it).
struct FSNoteChars: Codable {
    var unlimited: Bool? = nil
    var limit:     Int   = 0
}

struct FSUsage: Codable {
    var subscribed:  Bool   = false
    var plan_type:   String = "free"
    var window_days: Int    = 7
    var resources:   [String: FSUsageResource] = [:]
    /// nil when the server predates the per-note cap or the field is absent.
    var note_chars:  FSNoteChars? = nil
    /// Features with no free allowance (session_summaries, explorer_publish).
    /// nil when the server predates them. See PlanBlock.swift.
    var paid_only:   [String: FSPaidOnlyFlag]? = nil
    /// Ask AI free allowance (task 20261209-ask-ai-free-usage-limit). nil when
    /// the server predates it. Decoded type lives in NetworkService+Subscriptions.swift.
    var ask_ai:      FSAskAiUsage? = nil

    var notes:              FSUsageResource { resources["notes"] ?? FSUsageResource() }
    var agentEvents:        FSUsageResource { resources["agent_events"] ?? FSUsageResource() }
}

// Billing details collected at checkout. Only NON-SENSITIVE fields are sent to
// the server — the full card number and CVC never leave the device.
struct FSBillingInfo {
    var brand: String
    var last4: String
    var expMonth: String
    var expYear: String
}

// A member of a group plan (host included).
struct FSSubMember: Codable, Identifiable {
    let user_id:  String
    var username: String = ""
    var email:    String = ""
    var id: String { user_id }
}

// An outstanding join request this user has sent to a group plan.
struct FSSubRequest: Codable, Identifiable {
    let subscription_id: String
    var plan_type: String = "group"
    var host_id:   String = ""
    var id: String { subscription_id }
}

// Shared strip-then-trim step behind `FSNote.preview`, `FSNote.textForSpeech`,
// and `FSFriendNotePreview.previewText` below — notes are stored/transmitted
// as raw rich-text HTML app-wide (the backend never pre-strips, by
// convention), so every place that shows note body text client-side needs
// this same tag-removal before display. Callers apply their own truncation
// (or none) on top; this only strips tags and trims whitespace.
func stripHTMLTags(_ text: String) -> String {
    text
        .replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
        .trimmingCharacters(in: .whitespacesAndNewlines)
}

// ── Note ──────────────────────────────────────────────────────────────────────
struct FSNote: Codable, Identifiable {
    var id:        String  = UUID().uuidString
    var user:      String  = ""
    // Author's display-ready username, stamped on by fetchGroupNotes from the
    // outer "notes: { username: { note_id: {...} } }" response key (the
    // decoded note payload itself carries only user_id, which becomes `user`
    // above). Defaults to "" so Personal notes, MockDataService, and any
    // other FSNote call site that doesn't populate it are unaffected — NoteRow
    // treats an empty username as "no author to show," never a placeholder.
    var username:  String  = ""
    // Task 20260905-profile-photo: the author's photo, resolved server-side
    // to a fresh presigned GET wherever an author is looked up alongside
    // `username` above -- `GET /notes/{user_id}/note/{note_id}` (the
    // friend-activity note-preview open flow) and this client's own
    // `fetchReplies` (which already resolves each reply author's `username`
    // via a per-id `fetchUser` call and now grabs their photo at the same
    // time, at no extra network cost). Same "author-less" honesty as
    // `username`: nil here means either no photo set or the author was
    // never resolved, never a placeholder.
    var profile_photo_url: String? = nil
    var title:     String  = ""
    var text:      String  = ""
    var `public`:  Bool    = false
    var group_id:  String  = ""
    var is_reply:  Bool    = false
    var timestamp: String  = ""
    var verses:    [[FSVerseComponent]] = []
    var replies:   [FSNote] = []
    // Task 20270101-collab-note-editing: the server's write counter for autosave.
    var revision:  Int?    = nil

    var preview: String {
        String(stripHTMLTags(text).prefix(120))
    }

    // Task 20260914-dictation-tts: same HTML-stripping as `preview` above,
    // but untruncated — NoteDetailView's dictation button reads the whole
    // note body, not a 120-character preview. Kept as its own property
    // (rather than having callers re-derive `preview`'s logic, or `preview`
    // itself drop its `.prefix(120)`) since the two have different callers
    // with different needs (a list-row snippet vs. the full spoken text) and
    // no shared truncation behavior to keep in sync.
    var textForSpeech: String {
        stripHTMLTags(text)
    }

    var formattedTimestamp: String {
        guard !timestamp.isEmpty else { return "" }
        // Try ISO8601 with fractional seconds first (FastAPI serializes datetime as ISO 8601)
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = iso.date(from: timestamp) {
            let f = DateFormatter(); f.dateStyle = .medium; f.timeStyle = .none
            return f.string(from: d)
        }
        iso.formatOptions = [.withInternetDateTime]
        if let d = iso.date(from: timestamp) {
            let f = DateFormatter(); f.dateStyle = .medium; f.timeStyle = .none
            return f.string(from: d)
        }
        // Fallback for plain date strings
        let df = DateFormatter()
        for fmt in ["yyyy-MM-dd HH:mm:ss.SSSSSSZ", "yyyy-MM-dd HH:mm:ss.SSSSSS", "yyyy-MM-dd'T'HH:mm:ss", "yyyy-MM-dd"] {
            df.dateFormat = fmt
            if let d = df.date(from: timestamp) {
                df.dateStyle = .medium; df.timeStyle = .none
                return df.string(from: d)
            }
        }
        return ""
    }
}

// Backend returns notes as {uuid: {user, title, ...}} — the `id` field is the dict key,
// not present in the value. decodeIfPresent so the dict decode doesn't throw keyNotFound.
extension FSNote {
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id        = decodeLenient(c, forKey: .id,        default: UUID().uuidString, type: "FSNote")
        user      = decodeLenient(c, forKey: .user,      default: "",                type: "FSNote")
        username  = decodeLenient(c, forKey: .username,  default: "",                type: "FSNote")
        profile_photo_url = decodeLenient(c, forKey: .profile_photo_url, default: nil, type: "FSNote")
        title     = decodeLenient(c, forKey: .title,     default: "",                type: "FSNote")
        text      = decodeLenient(c, forKey: .text,      default: "",                type: "FSNote")
        `public`  = decodeLenient(c, forKey: .public,    default: false,             type: "FSNote")
        group_id  = decodeLenient(c, forKey: .group_id,  default: "",                type: "FSNote")
        is_reply  = decodeLenient(c, forKey: .is_reply,  default: false,             type: "FSNote")
        timestamp = decodeLenient(c, forKey: .timestamp, default: "",                type: "FSNote")
        verses    = decodeLenient(c, forKey: .verses,    default: [[FSVerseComponent]](), type: "FSNote")
        replies   = decodeLenient(c, forKey: .replies,   default: [FSNote](),        type: "FSNote")
        revision  = decodeLenient(c, forKey: .revision,  default: nil,               type: "FSNote")
    }
}

enum FSVerseComponent: Codable {
    case string(String)
    case int(Int)

    init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if let s = try? c.decode(String.self) { self = .string(s); return }
        if let i = try? c.decode(Int.self)    { self = .int(i);    return }
        throw DecodingError.typeMismatch(FSVerseComponent.self, .init(codingPath: decoder.codingPath, debugDescription: "Expected String or Int"))
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .string(let s): try c.encode(s)
        case .int(let i):    try c.encode(i)
        }
    }

    var asString: String {
        switch self { case .string(let s): return s; case .int(let i): return "\(i)" }
    }
    var asInt: Int? {
        switch self { case .int(let i): return i; case .string(let s): return Int(s) }
    }
}

struct VerseRef {
    let book:    String
    let chapter: Int
    let verse:   Int
    var label: String { "\(book) \(chapter):\(verse)" }
}

// ── Highlight ─────────────────────────────────────────────────────────────────
struct FSHighlight: Identifiable {
    let id:      String
    let book:    String
    let chapter: Int
    let verse:   Int
    let color:   String
    let username: String?

    static func from(key: String, color: String, username: String? = nil) -> FSHighlight {
        let parts = key.components(separatedBy: "-")
        guard parts.count >= 3,
              let ch = Int(parts[parts.count - 2]),
              let vs = Int(parts[parts.count - 1])
        else {
            return FSHighlight(id: key, book: key, chapter: 0, verse: 0, color: color, username: username)
        }
        let book = parts.dropLast(2).joined(separator: "-")
        return FSHighlight(id: key, book: book, chapter: ch, verse: vs, color: color, username: username)
    }
}

// ── Bookmark ──────────────────────────────────────────────────────────────────
struct FSBookmark: Identifiable {
    let id:      String
    let book:    String
    let chapter: Int
    let label:   String

    static func from(key: String, label: String) -> FSBookmark {
        let parts = key.components(separatedBy: "-")
        let chapter = parts.last.flatMap(Int.init) ?? 0
        let book    = parts.dropLast().joined(separator: "-")
        return FSBookmark(id: key, book: book, chapter: chapter, label: label)
    }
}

// ── Chat / Messaging ──────────────────────────────────────────────────────────
enum ContactType: String, Codable { case friend, group }

struct FSContact: Identifiable, Codable, Equatable {
    let id:      String
    let name:    String
    let type:    ContactType
    var preview: String = ""
    var toUsers: [String] = []      // member user IDs — used for message routing
    var memberNames: [String] = []  // member usernames (excludes self) — for display
    var lastMessageAt: String = ""  // ISO timestamp of the most recent message (for sorting)
    // Task 20260905-profile-photo: only ever populated for a `.friend`
    // contact (NetworkService.fetchContacts already resolves each friend's
    // full profile via `GET /user/{id}`, which now carries this) -- a
    // `.group` contact has no single identity to show a photo for (its
    // member list is rendered per-member, not on the contact row itself),
    // so this stays nil there. nil also just means "no photo set," never a
    // fetch failure signal.
    var photoUrl: String? = nil
    // Task 20260916-group-leave-deletes-group: only ever populated for a
    // `.group` contact, mirrored from that group's `groups.creator_id`
    // column (nil for a `.friend` contact, and also nil for a pre-existing
    // group that predates this column). Used purely to decide whether to
    // surface ChatRootView's owner-gated "Delete Group" swipe action --
    // mirrors GroupsManager.can_delete()'s own rule client-side (creatorId
    // == nil, or == the current user) so the affordance only ever appears
    // where the backend would actually allow the action; the backend's own
    // check on DELETE /groups/{userId}/{groupId} remains the real
    // enforcement boundary regardless of what this client-side mirror shows.
    var creatorId: String? = nil
    // Task 20260920-chat-self-sent-unread-badge: the user id that sent
    // `lastMessageAt`, threaded from the backend's raw last-message payload
    // (`RawMsg.from_user` -- NetworkService+Contacts.fetchContacts already
    // fetches this per contact, it just wasn't threaded onto FSContact
    // before this fix). nil means "sender unknown" (a response that
    // predates this field, a decode that couldn't resolve a last message,
    // or a cached/persisted contact from before this fix) -- AppState.
    // hasUnread(_:) treats nil as "fall back to timestamp-only behavior,"
    // never as "confidently mine" or "confidently not mine" (Q27: propagate
    // missing data, don't fabricate a guess).
    var lastMessageSenderId: String? = nil
    // Task 20261208-chat-thread-badge-spacing: `.group` only. The server's
    // `thread_unread_count` from GET /groups/{u}/{g} (threads in the group with
    // unread messages from others). nil = unknown: field missing (older server,
    // threads flag off, aggregate failed), undecodable, or a friend contact.
    // Never guessed; FSGroupThreadBadge keeps the last known value on nil.
    var threadUnreadCount: Int? = nil
}

// ── Friend activity feed (Dashboard's Friend Activity hero card) ───────────────
// SOURCE: GET /friends/{user_id}/activity (FriendsManager.get_friend_activity).
// Friend-only, block-respecting in both directions. `note_preview` is a
// friend's most recent *group* note the viewer shares group membership with
// (group-membership-gated; a friend's personal notes stay private to their
// owner regardless of friendship — post notes-public-repurpose). Highlights
// are different (task 20260904-friend-activity-push-triggers, Round 2):
// friendship alone is now sufficient grant to see a friend's highlight,
// including its real verse content, via `highlight_preview` below — a
// deliberate widening of the prior "zero visibility" rule, since unlike
// notes a highlight never had any group/ownership scoping to preserve.
struct FSFriendNotePreview: Codable, Equatable {
    let note_id:   String
    let title:     String
    let text:      String
    let timestamp: String

    // Bug fix 20260916-friend-activity-note-preview-html: `text` above is
    // raw, unstripped HTML (the backend sends notes' stored rich-text markup
    // as-is, same as `FSNote.text`), but unlike `FSNote` this struct had no
    // equivalent of `FSNote.preview`'s tag-stripping before this property was
    // added — `FriendActivityHeroCard.notePreviewRow` was rendering `text`
    // verbatim, leaking literal `<p>`/`<i>` tags into the widget. Shares
    // `stripHTMLTags` with `FSNote.preview`/`textForSpeech` rather than
    // re-pasting the regex a third time. Deliberately untruncated (unlike
    // `FSNote.preview`'s 120-char cap) — `notePreviewRow`'s own
    // `.lineLimit(4)` already bounds the visible height, and there's no
    // other caller here needing a shorter snippet.
    var previewText: String {
        stripHTMLTags(text)
    }
}

// `verse_text` is nil on a backend bible-text lookup miss (bad/unrecognized
// reference) — the client falls back to showing just the book/chapter/verse
// reference in that case rather than dropping the entry.
struct FSFriendHighlightPreview: Codable, Equatable {
    let book:       String
    let chapter:    Int
    let verse:      Int
    let color:      String
    let verse_text: String?
    let timestamp:  String
}

struct FSFriendActivityEntry: Codable, Identifiable, Equatable {
    var id: String { friend_id }
    let friend_id:      String
    let username:       String
    let last_active_at: String?
    // One of activity.py's NOTE_CREATED/NOTE_EDITED/NOTE_REPLIED/
    // VERSE_HIGHLIGHTED closed string set, or nil (no tracked activity yet).
    // Plain string (not a Swift enum) on purpose, matching the backend's own
    // plain-string-constant convention -- an unrecognized/future value the
    // client doesn't know about yet degrades to the existing generic
    // fallback in FriendActivityHeroCard.headline rather than failing to
    // decode the whole feed. Defaulted so pre-existing call sites (fixtures,
    // tests) that predate this field keep compiling unchanged.
    // `var` (not `let`), deliberately: a `let` stored property with a
    // literal default value is treated by Codable's synthesis as fixed
    // forever -- it's dropped from both `init(from decoder:)` (so a real
    // value in the JSON response would silently never decode) and the
    // memberwise initializer's parameter list entirely (confirmed live).
    // `var` keeps both: decoding still overwrites this from the response
    // when present, and the memberwise init still accepts it as a named,
    // defaulted argument for fixtures/tests/previews that supply one.
    var activity_type:     String?                  = nil
    let note_preview:      FSFriendNotePreview?
    var highlight_preview: FSFriendHighlightPreview? = nil
    // Task 20260905-profile-photo: FriendsManager.get_friend_activity now
    // resolves this the same way get_friends/read_friend do -- a fresh
    // presigned GET, nil if this friend has no photo set. Optional with a
    // default, same convention as activity_type above, so a build predating
    // this field keeps decoding this feed unchanged.
    var profile_photo_url: String?                  = nil
    // Task 20261122-app-fixes-threads-widget: true when the friend's latest note
    // activity is on a note the viewer may not open (a private note). The server
    // then sends NO note_preview (no id, no body), so there is nothing to probe.
    // nil on payloads that predate the field (treated as not private).
    var note_is_private:   Bool?                    = nil

    var initial: String { String(username.prefix(1)).uppercased() }

    /// True only when the server said the note is private.
    var isPrivateNote: Bool { note_is_private == true }
}

struct FSCheckInCandidate: Codable, Equatable {
    let friend_id:          String
    let username:           String
    let days_since_contact: Int?
}

struct FSFriendActivityFeed: Codable, Equatable {
    let friends_active: [FSFriendActivityEntry]
    // Task 20260902-dashboard-friend-randomization: was a single
    // server-picked `check_in: FSCheckInCandidate?` winner (longest since
    // contact). The backend (FriendsManager.get_friend_activity, step 1 of
    // this task) now returns a bounded top-N "longest since contact" pool
    // instead, ordered longest-since-contact first, so the client has an
    // actual candidate set to randomize among for CheckInRow -- rather than
    // randomizing across every friend, which would defeat the nudge's
    // stated purpose of surfacing neglected friends. Empty (not nil) when
    // the user has no friends at all.
    let check_in_candidates: [FSCheckInCandidate]

    static let empty = FSFriendActivityFeed(friends_active: [], check_in_candidates: [])
}

/// Parses an ISO8601 timestamp string, tolerating both forms actually
/// produced app-wide: the server's fractional-seconds format and the
/// client's own stamp (no fractional seconds, e.g.
/// `ChatThreadViewModel.sendMessage`'s `ISO8601DateFormatter().string(from:)`).
/// Mirrors `MessageDisplayGroup.parseTimestamp` (MessageGroupRow.swift),
/// which already needed this same dual-format retry for day-boundary
/// detection on this same `FSMessage.timestamp` field — `FSSession.formattedStart`
/// and `FSMessage.formattedTime` had the identical single-format-only gap
/// (fidelity-pass audit) and are fixed here to share one implementation
/// instead of each re-deriving it.
///
/// Testing bounce 1: both `ISO8601DateFormatter` variants above set
/// `.withInternetDateTime`, which internally implies `.withTimeZone` — so a
/// timezone-less string (no trailing `Z`/offset at all, e.g.
/// `MockDataService.mockSession.time_start == "2026-07-02T19:00:00"`) fails
/// both and used to fall through to the raw-string fallback. That's a
/// distinct case from "missing fractional seconds but still has a
/// timezone" — add an explicit `DateFormatter` fallback for the bare
/// `yyyy-MM-dd'T'HH:mm:ss` shape, assuming the current calendar's time zone
/// since the string carries none.
func parseFlexibleISO8601(_ iso: String) -> Date? {
    guard !iso.isEmpty else { return nil }
    let withFractional = ISO8601DateFormatter()
    withFractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    if let date = withFractional.date(from: iso) { return date }
    let plain = ISO8601DateFormatter()
    plain.formatOptions = [.withInternetDateTime]
    if let date = plain.date(from: iso) { return date }
    let noTimeZone = DateFormatter()
    noTimeZone.locale = Locale(identifier: "en_US_POSIX")
    noTimeZone.timeZone = TimeZone.current
    for fmt in ["yyyy-MM-dd'T'HH:mm:ss.SSS", "yyyy-MM-dd'T'HH:mm:ss"] {
        noTimeZone.dateFormat = fmt
        if let date = noTimeZone.date(from: iso) { return date }
    }
    return nil
}

// Task 20260904-messaging-attachments: free-form `attachment_meta` from the
// wire, typed against the two shapes backend step 2 actually produces
// (`{"filename": ...}` for `file`; `{"url", "preview_url", "width",
// "height"}` for `gif`, mirroring `GifSearchResult`) rather than a generic
// AnyCodable bag — every field is optional so either shape (or neither, for
// an ordinary text-only message) decodes cleanly.
struct FSAttachmentMeta: Codable, Equatable {
    var filename:   String? = nil
    var url:        String? = nil
    var previewUrl: String? = nil
    var width:      Int?    = nil
    var height:     Int?    = nil
    // Task 20261012-share-verses-notes-in-chat: `shared_verse` / `shared_note`
    // payloads, built server-side. Verse: book/chapter/verse/verse_end/
    // reference/text/translation. Note (send-time snapshot): note_id/title/
    // preview/timestamp/is_group_note/owner_username/owner_id.
    var book:          String? = nil
    var chapter:       Int?    = nil
    var verse:         Int?    = nil
    var verseEnd:      Int?    = nil
    var reference:     String? = nil
    var text:          String? = nil
    var translation:   String? = nil
    var noteId:        String? = nil
    var title:         String? = nil
    var preview:       String? = nil
    var timestamp:     String? = nil
    var isGroupNote:   Bool?   = nil
    var ownerUsername: String? = nil
    var ownerId:       String? = nil
    // Task 20261128-chat-voice-messages: `voice` only, rebuilt server-side.
    var durationMs:    Int?    = nil
    // Task 20261204-voice-design-f: optional 48 peaks for the radial ring.
    var waveform:      FSWaveform? = nil

    enum CodingKeys: String, CodingKey {
        case filename
        case url
        case previewUrl = "preview_url"
        case width
        case height
        case book, chapter, verse
        case verseEnd = "verse_end"
        case reference, text, translation
        case noteId = "note_id"
        case title, preview, timestamp
        case isGroupNote = "is_group_note"
        case ownerUsername = "owner_username"
        case ownerId = "owner_id"
        case durationMs = "duration_ms"
        case waveform
    }
}

/// `attachment_meta.waveform`: 48 ints in 0...255, or nothing. Decoding never
/// throws, so a malformed value can't fail the message it rides on; `valid`
/// is nil for anything that isn't exactly right and the ring falls back to a
/// decorative one.
struct FSWaveform: Codable, Equatable {
    let bars: [Int]

    init?(_ values: [Int]?) {
        guard let values = FSVoiceWave.valid(values) else { return nil }
        bars = values
    }

    init(from decoder: Decoder) throws {
        bars = (try? [Int](from: decoder)) ?? []
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(bars)
    }

    var valid: [Int]? { FSVoiceWave.valid(bars) }
}

/// What a reply quotes. `deleted` = the original is gone or not visible to the
/// viewer: no text or author is sent, and the UI shows "Original message unavailable".
struct FSReplyRef: Codable, Equatable {
    let id: String
    var text: String? = nil
    var author: String? = nil
    var authorId: String? = nil
    var deleted: Bool = false

    static let unavailableLabel = "Original message unavailable"

    /// Builds from wire keys `reply_to_id`, `reply_to_text`, `reply_to_author`,
    /// `reply_to_author_id`, `reply_to_deleted`. nil when there is no reply_to_id.
    init?(wireId id: String?, text: String?, author: String?, authorId: String?, deleted: Bool?) {
        guard let id, !id.isEmpty else { return nil }
        self.id = id
        self.deleted = deleted == true
        self.text = self.deleted ? nil : text
        self.author = self.deleted ? nil : author
        self.authorId = self.deleted ? nil : authorId
    }

    init(id: String, text: String?, author: String?, authorId: String? = nil, deleted: Bool = false) {
        self.id = id; self.text = text; self.author = author; self.authorId = authorId; self.deleted = deleted
    }

    /// From a live websocket frame / sender ack dictionary.
    init?(frame json: [String: Any]) {
        self.init(wireId: json["reply_to_id"] as? String, text: json["reply_to_text"] as? String,
                  author: json["reply_to_author"] as? String, authorId: json["reply_to_author_id"] as? String,
                  deleted: json["reply_to_deleted"] as? Bool)
    }

    /// "You" when the quoted message is the viewer's own.
    func authorLabel(viewerId: String?) -> String {
        if let viewerId, let authorId, authorId.lowercased() == viewerId.lowercased() { return "You" }
        if let author, !author.isEmpty { return author }
        return "Someone"
    }

    /// One short spoken/visible description of what is quoted.
    func snippet() -> String {
        if deleted { return Self.unavailableLabel }
        let t = (text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? "Message" : t
    }
}

extension FSMessage {
    /// Max characters of the quoted snippet shown optimistically (server caps at 200).
    static let replySnippetLimit = 200

    /// A short description of this message for the composer bar and the
    /// optimistic quote: its text, else the attachment kind.
    var replyPreviewText: String {
        // A voice message's text is only the old-client fallback line.
        if attachmentKindEnum == .voice { return FSVoice.label }
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !t.isEmpty { return String(t.prefix(Self.replySnippetLimit)) }
        switch attachmentKindEnum {
        case .image: return "Photo"
        case .video: return "Video"
        case .gif:   return "GIF"
        case .file:  return "File"
        case .sharedVerse: return "Verse"
        case .sharedNote:  return "Note"
        case .voice:  return FSVoice.label
        case nil:    return "Message"
        }
    }

    /// The label shown for this message's sender when quoting it.
    var replyAuthorName: String { mine ? "You" : (sender.isEmpty ? "Them" : sender) }
}

struct FSMessage: Identifiable, Codable {
    let id:        String
    let text:      String
    let mine:      Bool
    let sender:    String
    let timestamp: String
    // Design gate §4 wire contract: `attachment_kind` is `null | "image" |
    // "video" | "file" | "gif"`; `attachment_url` is a freshly presigned GET
    // already resolved server-side (image/video/file only — a "gif" reads
    // its playable URL out of `attachment_meta.url` instead, same as
    // `GifSearchResult`). The raw S3 object key is never sent to the client.
    var attachmentKind: String?         = nil
    var attachmentURL:  String?         = nil
    var attachmentMeta: FSAttachmentMeta? = nil
    // Task 20261010-chat-reactions: aggregated reactions. nil/absent when the
    // server flag is off or the message has none (optional so previously
    // cached FSMessage JSON without the key still decodes).
    var reactions: [ReactionSummary]? = nil
    // Task 20261010-announcement-location-chat-replies: the quoted label for a
    // reply. Derived server-side at read time (nothing stored on the row); nil
    // for ordinary messages, old payloads, and while chat_replies is off.
    var reply: FSReplyRef? = nil
    // Task 20261012-message-pins: true when the message is pinned (absent while
    // the server flag is off) and the server-set kind of a system line ("pin").
    // Optional so previously cached FSMessage JSON still decodes.
    var pinned: Bool? = nil
    var systemKind: String? = nil
    // Task 20261017-chat-mentions: ranges (UTF-16 offsets into `text`) of the
    // @Name runs rendered bold. nil when absent (old payloads, flag off, none).
    // Optional so previously cached FSMessage JSON without the key decodes.
    var mentions: [FSMention]? = nil
    // Task 20261030-chat-announcements: the card of an announcement timeline line
    // (system_kind "announcement"). nil for every other message and old payloads.
    var announcement: FSMessageAnnouncement? = nil
    // Task 20261030-profile-everywhere: the sender's raw user id, client-side
    // only, used solely as a profile-tap target (never displayed). nil when the
    // payload carries no id (paged rows send a username); optional so cached
    // FSMessage JSON without the key still decodes.
    var senderId: String? = nil

    // compile-errors #3 (20260904-frontend-arch-sweep): the wire value is a
    // plain String so it round-trips through Codable/JSON unchanged, but
    // every switch over "what kind of attachment is this" should go through
    // this computed enum instead of the raw string -- an unrecognized value
    // (a future server-side kind, or a typo) fails this failable init and
    // becomes nil, deliberately falling into the same branch as "no
    // attachment" at every call site, rather than silently matching nothing
    // in a stringly-typed `default:`.
    var attachmentKindEnum: FSAttachmentKind? {
        attachmentKind.flatMap(FSAttachmentKind.init(rawValue:))
    }

    var formattedTime: String {
        // Fidelity-pass audit: same single-format gap as FSSession.formattedStart
        // had — without the dual-format retry, a client-sent message (no
        // fractional seconds) fails to parse and silently renders no time at all.
        guard let d = parseFlexibleISO8601(timestamp) else { return "" }
        let f = DateFormatter()
        f.timeStyle = .short
        return f.string(from: d)
    }
}

// ── Attachments (task 20260904-messaging-attachments) ─────────────────────────

/// A message's recognized attachment kinds — mirrors the backend's
/// `ATTACHMENT_KINDS` (api/schemas/message.py) exactly, as a source of truth
/// both the composer's picker and the thread's renderer key off.
enum FSAttachmentKind: String {
    case image, video, file, gif
    // Task 20261128-chat-voice-messages: a recording (AAC in MP4); `text` is
    // only the old-client fallback line.
    case voice
    // Task 20261012-share-verses-notes-in-chat: structured chat shares. No
    // object key; the payload rides in `attachment_meta` (built server-side)
    // and `text` is only the old-client fallback line.
    case sharedVerse = "shared_verse"
    case sharedNote  = "shared_note"

    var isShared: Bool { self == .sharedVerse || self == .sharedNote }
}

/// `POST /message/upload-url/{user_id}` response — a presigned S3 POST
/// policy the client uploads the raw file straight to, never through our
/// own server. `fields` must ride along as form fields in that multipart
/// POST (order doesn't matter, but every key must be present).
struct FSUploadURLInfo: Codable {
    let url:        String
    let fields:     [String: String]
    let object_key: String
    let expires_in: Int
}

/// One `GET /message/gif-search` result — mirrors the backend's
/// `GifSearchResult` schema field-for-field.
struct FSGifResult: Codable, Identifiable {
    let id:          String
    let url:         String
    let preview_url: String
    let width:       Int
    let height:      Int
}

// ── Study Sessions ────────────────────────────────────────────────────────────
struct FSSession: Codable, Identifiable {
    var id:           String   = UUID().uuidString
    var title:        String   = ""
    var time_start:   String   = ""
    var time_end:     String   = ""
    var verses:       [String] = []
    var prompts:      [String] = []
    var recurring:    Bool     = false
    var summarize:    Bool     = false
    var group_id:     String   = ""
    var creator_id:   String   = ""
    var participants: [String] = []

    var formattedStart: String {
        guard !time_start.isEmpty else { return "" }
        // Fidelity-pass fix: this only handled the fractional-seconds ISO8601
        // form, so any timestamp lacking fractional seconds fell through to
        // the raw-string fallback below (visible as e.g. "2026-07-02T19:00:00"
        // in the SessionBanner instead of "Today · 8:00 PM"). Retry without
        // fractional seconds before giving up, mirroring
        // MessageDisplayGroup.parseTimestamp's existing dual-format retry.
        if let d = parseFlexibleISO8601(time_start) {
            let f = DateFormatter()
            f.dateStyle = .medium
            f.timeStyle = .short
            return f.string(from: d)
        }
        return time_start
    }

    // Task 20260920-session-join-window-gating (frontend step 3): client-side
    // join-window gating, evaluated against DEVICE LOCAL time. This mirrors
    // `DevotionManager.is_join_window_open`'s contract (see
    // join-window-contract.md §2/§6) point-for-point, but it is a cosmetic
    // UX signal only, never the actual access-control boundary -- that's
    // enforced server-side in `join_devotion`/`join_call` against
    // server/DB time. A skewed device clock can only make this return
    // `true` a little early; tapping Join then still gets rejected by the
    // server with "This session isn't open yet.", surfaced through
    // `CallController.joinError` exactly like any other join failure.
    //
    // Deliberately has no visibility into `chime_meeting_id` (not a field on
    // `FSSession` today), so it can't replicate the server's
    // already-live-call/ring bypass (contract §5) -- the known, accepted
    // asymmetry documented in the contract: this can only ever *under-claim*
    // availability (greyed out while the server would actually accept the
    // join), never over-claim it. `CallController.start`/`AppState
    // .joinRingedCall` are untouched by this feature, per the contract.
    func isJoinWindowOpen(now: Date = Date()) -> Bool {
        // Missing/malformed time_start -> fail closed (never open) -- matches
        // the server's decision exactly. An unresolvable start never
        // established that this session should be gated open at all;
        // defaulting to "open" here would be a fail-open regression on
        // exactly the field this whole feature gates on.
        guard let start = parseFlexibleISO8601(time_start) else { return false }

        let earliestJoin = start.addingTimeInterval(-Self.joinGraceMinutes * 60)
        guard now >= earliestJoin else { return false }

        // Empty/malformed time_end -> open-ended once a resolved start has
        // already legitimately opened the window -- no synthesized duration
        // (mirror of the server's §2.4 asymmetry: an unresolvable end never
        // revokes access that was already properly earned).
        guard let end = parseFlexibleISO8601(time_end) else { return true }

        return now <= end
    }

    /// Same early-join allowance the backend requires via its
    /// `SESSION_JOIN_GRACE_MINUTES` config -- hardcoded here rather than
    /// round-tripped from the server because this copy is a UI convenience
    /// value only, not a security boundary (join-window-contract.md §6).
    /// Keep in sync with the backend's recommended deploy value (10).
    static let joinGraceMinutes: TimeInterval = 10
}

// Resilient decoding: the server omits some fields (e.g. `summarize`) and returns
// null for others (e.g. `time_end`). The synthesized Codable init throws on a
// missing key or a null → non-optional mismatch, which would drop the WHOLE
// session list. decodeIfPresent falls back to the property defaults instead.
extension FSSession {
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id           = (try? c.decode(String.self,   forKey: .id))           ?? UUID().uuidString
        title        = (try? c.decode(String.self,   forKey: .title))         ?? ""
        time_start   = (try? c.decode(String.self,   forKey: .time_start))    ?? ""
        time_end     = (try? c.decode(String.self,   forKey: .time_end))      ?? ""
        verses       = (try? c.decode([String].self, forKey: .verses))        ?? []
        prompts      = (try? c.decode([String].self, forKey: .prompts))       ?? []
        recurring    = (try? c.decode(Bool.self,     forKey: .recurring))     ?? false
        summarize    = (try? c.decode(Bool.self,     forKey: .summarize))     ?? false
        group_id     = (try? c.decode(String.self,   forKey: .group_id))      ?? ""
        creator_id   = (try? c.decode(String.self,   forKey: .creator_id))    ?? ""
        participants = (try? c.decode([String].self, forKey: .participants))  ?? []
    }
}

// ── Ring group members from an active call (task 20260916-call-ring-members) ──
// Mirrors POST /devotions/ring's response contract exactly (see
// api/routes/devotion.py::ring_members): one independent {sent, reason} result
// per requested target_id, keyed by that id. `reason` is nil when `sent` is
// true; otherwise one of "invalid_target"/"not_a_member"/"unreachable"/
// "rate_limited"/"send_failed" -- RingMembersSheet maps these to plain-language
// row captions rather than ever surfacing the raw string.
struct RingResult: Codable {
    let sent:   Bool
    let reason: String?
}

struct RingResponse: Codable {
    let results: [String: RingResult]
}

// ── AI Agents ─────────────────────────────────────────────────────────────────
struct FSAgent: Codable, Identifiable {
    var id:      String = UUID().uuidString
    var user_id: String = ""
    var name:    String = ""
    var role:    String = ""
    var enabled: Bool   = true
    var chats:   [String] = []

    /// Task 20261106-remove-agents-ask-ai: local handle for the server-owned
    /// default AI. It is never a server agent id: NetworkService+Agents maps it
    /// to the agent-id-free /ask-ai routes, so clients never learn a real id.
    static let askAiId = "ask-ai"
    static let askAi = FSAgent(id: askAiId, name: "Ask AI")
    var isAskAi: Bool { id == FSAgent.askAiId }

    var displayLabel: String {
        if !name.isEmpty { return name }
        if role.isEmpty || role.hasPrefix("You are a spiritual") { return "Spiritual Guide" }
        return String(role.components(separatedBy: "\n").first(where: { !$0.isEmpty })?.prefix(28) ?? "Agent")
    }
}

// Same pattern: backend returns {uuid: {user_id, role, ...}} — id is the dict key.
extension FSAgent {
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id      = decodeLenient(c, forKey: .id,      default: UUID().uuidString, type: "FSAgent")
        user_id = decodeLenient(c, forKey: .user_id, default: "",                type: "FSAgent")
        name    = decodeLenient(c, forKey: .name,    default: "",                type: "FSAgent")
        role    = decodeLenient(c, forKey: .role,    default: "",                type: "FSAgent")
        enabled = decodeLenient(c, forKey: .enabled, default: true,              type: "FSAgent")
        chats   = decodeLenient(c, forKey: .chats,   default: [String](),        type: "FSAgent")
    }
}

/// One chat between the user and an agent (flag `agent_chats`). Only what is
/// needed to identify the chat and label it in the Chats sheet; messages reuse
/// FSAgentMessage. Decoded from GET /agent/{user}/{agent}/chats.
struct FSAgentChat: Identifiable, Codable, Equatable {
    let id:            String
    let title:         String
    let createdAt:     String?
    let lastMessageAt: String?

    private enum CodingKeys: String, CodingKey {
        case id, title
        case createdAt     = "created_at"
        case lastMessageAt = "last_message_at"
    }

    init(id: String, title: String = "", createdAt: String? = nil, lastMessageAt: String? = nil) {
        self.id = id; self.title = title
        self.createdAt = createdAt; self.lastMessageAt = lastMessageAt
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id            = try c.decode(String.self, forKey: .id)
        title         = (try? c.decodeIfPresent(String.self, forKey: .title)) ?? ""
        createdAt     = try? c.decodeIfPresent(String.self, forKey: .createdAt)
        lastMessageAt = try? c.decodeIfPresent(String.self, forKey: .lastMessageAt)
    }

    /// Row label: server auto-title, or "New chat" while still empty.
    var displayTitle: String { title.isEmpty ? "New chat" : title }

    /// The same chat under a new title (activity order is unchanged).
    func retitled(_ newTitle: String) -> FSAgentChat {
        FSAgentChat(id: id, title: newTitle, createdAt: createdAt, lastMessageAt: lastMessageAt)
    }
}

/// One source behind a grounded Ask AI reply (title, site, link, tradition).
/// Every field is optional on the wire: a malformed entry degrades, never crashes.
struct FSAgentSource: Identifiable, Codable, Equatable {
    let n:         Int?
    let title:     String
    let domain:    String
    let url:       String?
    let tradition: String

    var id: String { "\(n ?? 0)|\(title)|\(url ?? "")" }

    init(n: Int? = nil, title: String, domain: String = "", url: String? = nil, tradition: String = "") {
        self.n = n; self.title = title; self.domain = domain; self.url = url; self.tradition = tradition
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        n         = try? c.decode(Int.self, forKey: .n)
        title     = ((try? c.decode(String.self, forKey: .title)) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        domain    = (try? c.decode(String.self, forKey: .domain)) ?? ""
        url       = try? c.decode(String.self, forKey: .url)
        tradition = (try? c.decode(String.self, forKey: .tradition)) ?? ""
    }

    /// Only http(s) links open; anything else (javascript:, data:, empty) is plain text.
    var safeURL: URL? {
        guard let raw = url, let u = URL(string: raw), let scheme = u.scheme?.lowercased(),
              scheme == "https" || scheme == "http", u.host != nil else { return nil }
        return u
    }

    /// Domain for display: no scheme and no "www.".
    var cleanDomain: String {
        var d = domain
        if d.isEmpty, let host = safeURL?.host { d = host }
        d = d.replacingOccurrences(of: "https://", with: "").replacingOccurrences(of: "http://", with: "")
        return d.hasPrefix("www.") ? String(d.dropFirst(4)) : d
    }

    var traditionLabel: String {
        switch tradition.lowercased() {
        case "catholic": return "Catholic"
        case "orthodox": return "Orthodox"
        case "protestant": return "Protestant"
        default: return ""
        }
    }

    /// Parses the `sources` array of a websocket frame; anything malformed gives [].
    static func decodeList(_ raw: Any?) -> [FSAgentSource] {
        guard let arr = raw as? [Any], JSONSerialization.isValidJSONObject(arr),
              let data = try? JSONSerialization.data(withJSONObject: arr) else { return [] }
        return (try? JSONDecoder().decode([FSAgentSource].self, from: data)) ?? []
    }

    /// Drops entries with no title (nothing to show).
    static func clean(_ list: [FSAgentSource]?) -> [FSAgentSource] { (list ?? []).filter { !$0.title.isEmpty } }
}

struct FSAgentMessage: Identifiable, Codable {
    let id:        String
    let text:      String
    let mine:      Bool
    let timestamp: String
    /// Sources of a grounded Ask AI reply; empty for everything else.
    var sources:   [FSAgentSource] = []

    var formattedTime: String {
        guard !timestamp.isEmpty else { return "" }
        if timestamp.contains("T") {
            let df = ISO8601DateFormatter()
            df.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            if let d = df.date(from: timestamp) {
                let f = DateFormatter(); f.timeStyle = .short
                return f.string(from: d)
            }
            df.formatOptions = [.withInternetDateTime]
            if let d = df.date(from: timestamp) {
                let f = DateFormatter(); f.timeStyle = .short
                return f.string(from: d)
            }
        }
        return String(timestamp.suffix(8).prefix(5))
    }
}

struct FSHeartbeat: Codable, Identifiable {
    var id:         String    = UUID().uuidString
    var agent_id:   String    = ""
    var user_id:    String    = ""
    var timestamps: [String?] = Array(repeating: nil, count: 31)
    var prompt:     String    = ""
    // Task 20260902-group-tagged-devotions: which of the user's groups (if
    // any) this scheduled agent event is tied to. nil/"" means personal —
    // the note it generates on fire stays ungrouped exactly as before.
    var group_id:   String?   = nil
    // Task 20260903-notes-public-repurpose, step 6: deny-by-default
    // edit-permission this heartbeat stamps onto every note it generates on
    // fire (mirrors notes.public's post-repurpose meaning -- whether other
    // members of group_id may edit the AI-generated note, not visibility).
    // Configured explicitly on the event-editing screen (EventSetupSheet),
    // never inferred from the per-fire LLM response.
    var notes_public: Bool    = false

    enum CodingKeys: String, CodingKey {
        case id = "_id"
        case agent_id, user_id, timestamps, prompt, group_id, notes_public
    }
}

// Task 20260903-account-events-not-loading: the synthesized Decodable
// conformance ignores each property's in-struct default and instead treats
// every non-Optional field (notes_public included) as required -- a missing
// key throws for that row, and since fetchHeartbeats decodes a whole
// `[FSHeartbeat]` array in one call, ONE row missing ONE column (e.g. this
// task's root cause: notes_public added to the schema before the production
// migration actually landed) silently failed decoding of every heartbeat,
// collapsing a real user's entire Events section to "no events yet" with no
// signal. Same decodeLenient helper FSUser/FSAgent already use for this
// exact class of problem, applied here so a future schema/deploy mismatch on
// any one field degrades that field to its default rather than hiding real
// user data end-to-end again.
extension FSHeartbeat {
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id           = decodeLenient(c, forKey: .id,           default: UUID().uuidString,               type: "FSHeartbeat")
        agent_id     = decodeLenient(c, forKey: .agent_id,     default: "",                               type: "FSHeartbeat")
        user_id      = decodeLenient(c, forKey: .user_id,      default: "",                               type: "FSHeartbeat")
        timestamps   = decodeLenient(c, forKey: .timestamps,   default: Array(repeating: nil, count: 31), type: "FSHeartbeat")
        prompt       = decodeLenient(c, forKey: .prompt,       default: "",                               type: "FSHeartbeat")
        group_id     = decodeLenient(c, forKey: .group_id,     default: nil,                              type: "FSHeartbeat")
        notes_public = decodeLenient(c, forKey: .notes_public, default: false,                            type: "FSHeartbeat")
    }
}

extension FSHeartbeat {
    var activeCount: Int { timestamps.compactMap { $0 }.count }

    var scheduleSummary: String {
        let n = activeCount
        if n == 0  { return "Not scheduled" }
        if n >= 30 { return "Every day" }
        return "\(n) day\(n == 1 ? "" : "s") / month"
    }

}

// ── Group ─────────────────────────────────────────────────────────────────────
// ── Group info panel (task 20260929-group-info-panel) ─────────────────────────
// Mirrors api/routes/group_info.py. `photo_url` nil = initials fallback.
struct FSGroupInfo: Codable, Equatable {
    let group_id:  String
    var title:     String
    var photo_url: String?
    var muted:     Bool
    var members:   [String]
    // Task 20260930-group-invite-permanent-member-cap. nil = unlimited. Decoded
    // leniently so a cached or older response without these keys still loads.
    var max_members:         Int? = nil
    var member_count:        Int? = nil
    var is_owner:            Bool = false
    var max_members_ceiling: Int? = nil

    enum CodingKeys: String, CodingKey {
        case group_id, title, photo_url, muted, members
        case max_members, member_count, is_owner, max_members_ceiling
    }

    init(group_id: String, title: String, photo_url: String? = nil, muted: Bool, members: [String],
         max_members: Int? = nil, member_count: Int? = nil, is_owner: Bool = false, max_members_ceiling: Int? = nil) {
        self.group_id = group_id; self.title = title; self.photo_url = photo_url
        self.muted = muted; self.members = members
        self.max_members = max_members; self.member_count = member_count
        self.is_owner = is_owner; self.max_members_ceiling = max_members_ceiling
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        group_id = try c.decode(String.self, forKey: .group_id)
        title = try c.decode(String.self, forKey: .title)
        photo_url = try c.decodeIfPresent(String.self, forKey: .photo_url)
        muted = try c.decode(Bool.self, forKey: .muted)
        members = try c.decode([String].self, forKey: .members)
        max_members = try c.decodeIfPresent(Int.self, forKey: .max_members)
        member_count = try c.decodeIfPresent(Int.self, forKey: .member_count)
        is_owner = try c.decodeIfPresent(Bool.self, forKey: .is_owner) ?? false
        max_members_ceiling = try c.decodeIfPresent(Int.self, forKey: .max_members_ceiling)
    }
}

struct FSGalleryItem: Codable, Identifiable, Equatable {
    let id:        String
    let kind:      String          // image | video | gif | file
    let url:       String?         // freshly presigned server-side; nil if presign failed
    let meta:      FSAttachmentMeta?
    let from_user: String
    let timestamp: String?
    let text:      String
}

struct FSGalleryPage: Codable, Equatable {
    let items:                 [FSGalleryItem]
    let next_cursor_timestamp: String?
    let next_cursor_id:        String?
    let has_more:              Bool
}

struct FSGroup: Codable, Identifiable {
    var id:    String = UUID().uuidString
    var title: String = ""
    var users: [String] = []
    // Task 20260916-group-leave-deletes-group: mirrors ``groups.creator_id``
    // -- see FSContact.creatorId's doc comment for the full rationale.
    var creatorId: String? = nil
}
