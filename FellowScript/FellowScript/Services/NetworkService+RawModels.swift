// NetworkService+RawModels.swift — the private "wire shape" Decodable
// structs NetworkService.swift used to define at its own file's bottom,
// factored out here because more than one domain extension file now needs
// them (e.g. RawGroupResponse is decoded by both NetworkService+Contacts.swift's
// fetchContacts and NetworkService+Messaging.swift's fetchGroupMessages).
// Kept `internal` (no access modifier), not `private` -- Swift's `private`
// only extends to same-file extensions, so a cross-file-shared type can't
// stay `private` the way it could when everything lived in one file. Still
// invisible outside this app target. See NetworkService.swift's header
// comment for the full split rationale (readability #H16, 20260904-
// frontend-arch-sweep).

import Foundation

struct RawAgentMsg: Decodable {
    let content:   String
    let title:     String?   // "user" or "assistant"
    let timestamp: String?
    let sources:   [FSAgentSource]?

    private enum CodingKeys: String, CodingKey { case content, title, timestamp, sources }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        content   = try c.decode(String.self, forKey: .content)
        title     = try? c.decode(String.self, forKey: .title)
        timestamp = try? c.decode(String.self, forKey: .timestamp)
        // A bad sources value must never cost the user the message itself.
        sources   = try? c.decode([FSAgentSource].self, forKey: .sources)
    }
}

struct RawMsg: Decodable {
    let id:        String?
    let text:      String?
    let from_user: String?
    let timestamp: String
    // Task 20260904-messaging-attachments: null/absent for an ordinary
    // text-only message. `attachment_url` (image/video/file only) is a
    // freshly presigned GET the server resolves at read time — never a
    // durable/storable URL.
    let attachment_kind: String?
    let attachment_meta: FSAttachmentMeta?
    let attachment_url:  String?
    // Task 20261001-chat-pagination: paged rows carry `mine` (and a username
    // in `from_user`); legacy rows omit it and are split into host_msgs /
    // other_msgs instead.
    let mine: Bool?
    // Task 20261010-chat-reactions: [{emoji,count,viewer_reacted}]; absent
    // while the server flag is off.
    let reactions: [ReactionSummary]?
    // Task 20261010-announcement-location-chat-replies: server-derived quote
    // keys; absent for non-replies, old servers, and while chat_replies is off.
    var reply_to_id: String? = nil
    var reply_to_text: String? = nil
    var reply_to_author: String? = nil
    var reply_to_author_id: String? = nil
    var reply_to_deleted: Bool? = nil
    // Task 20261012-message-pins: absent while the server flag is off.
    var pinned: Bool? = nil
    var system_kind: String? = nil
    // Task 20261017-chat-mentions: lenient (never throws); absent while the
    // server flag is off or the message has none. Unknown keys are ignored.
    var mentions: FSMentionList? = nil
    // Task 20261030-chat-announcements: lenient (never throws); only on announcement lines.
    var announcement: FSLenientAnnouncement? = nil
    // Task 20261030-profile-everywhere: author's user id on paged group / DM /
    // thread rows (absent for deleted or system authors and on older servers).
    var from_user_id: String? = nil

    var reply: FSReplyRef? {
        FSReplyRef(wireId: reply_to_id, text: reply_to_text, author: reply_to_author,
                   authorId: reply_to_author_id, deleted: reply_to_deleted)
    }
}

/// Task 20261001-chat-pagination: the `page` block of a paged history
/// response (shared-contract-v2 6.10/6.11). next_cursor_* are null unless
/// has_more is true.
struct RawPage: Decodable {
    let limit: Int?
    let has_more: Bool?
    let next_cursor_timestamp: String?
    let next_cursor_seq: Int?
    let next_cursor_id: String?
}

/// Paged history body: `messages` (oldest-first) + `page`. Decoded alongside
/// the legacy shapes from the same response data; a body without `page` (or
/// without a `messages` array) is the legacy full-history shape.
struct RawPagedResponse: Decodable {
    let messages: [RawMsg]?
    let page: RawPage?
}

/// `GET /message/messages/{userId}/` wraps either shape in `payload`.
struct RawPagedPayload: Decodable {
    let payload: RawPagedResponse?
}

struct RawChatResponse: Decodable {
    let host_msgs:  [RawMsg]?
    let other_msgs: [RawMsg]?
}

struct RawFriendRequest: Decodable {
    let user_id:  String
    let username: String
    // Task 20260905-profile-photo-avatar-gaps: friends.py's get_requests()
    // already returns this (mirrors get_friends()) -- defaulted nil so a
    // response predating the field, or one with no photo set, decodes fine.
    var profile_photo_url: String? = nil
}

struct RawGroup: Decodable {
    var title: String? = nil
    var users: [String]? = nil
    // Task 20260916-group-leave-deletes-group: GroupsManager.fetch_group()
    // returns the raw ``groups`` row under "group", which now carries
    // ``creator_id`` (nil for a pre-existing group that predates the
    // column). See FSContact.creatorId's doc comment for how this is used.
    var creator_id: String? = nil
    // Task 20260929-group-info-panel: fresh presigned GET (never the stored key).
    var photo_url: String? = nil
}

struct RawGroupResponse: Decodable {
    let group:      RawGroup?
    let host_msgs:  [RawMsg]?
    let other_msgs: [RawMsg]?
    let members:    [String]?
}

/// Task 20261208-chat-thread-badge-spacing: decoded on its own (not as a
/// RawGroupResponse field) so a malformed value only yields nil (unknown) and
/// never fails the whole group row.
struct RawGroupThreadUnread: Decodable {
    let thread_unread_count: Int?
}

struct RawMsgBody: Decodable {
    let host_msgs:  [RawMsg]?
    let other_msgs: [RawMsg]?

    var allMsgs: [RawMsg] { (host_msgs ?? []) + (other_msgs ?? []) }
}

struct RawMsgPayload: Decodable {
    let payload: RawMsgBody?
}

struct RawDevotionsResponse: Decodable {
    let sessions: [FSSession]?
}

struct RawNotesPage: Decodable {
    let notes: [String: FSNote]
    let next_cursor_created_at: String?
    let next_cursor_id: String?
    let has_more: Bool
}

/// Raw shape of `GET /notes/{user_id}/search`'s success response --
/// `{"notes": {note_id: note_data}}`, same per-note fields as RawNotesPage
/// but with no cursor/has_more (search returns every match in one response).
struct RawSearchNotes: Decodable {
    let notes: [String: FSNote]
}

/// Raw shape of one item in `GET /notes/{user_id}/{note_id}/replies` and
/// `GET /groups/{user_id}/{note_id}/{group_id}/replies`'s success response.
/// Both routes return `GroupsManager.fetch_replies()`'s raw DB rows
/// (`SELECT *` minus the primary key -- `DBManager.lookup()` keys its
/// returned dict by `_id`, and `fetch_replies()` then drops that key via
/// `.values()`) rather than the same field-remapping `GET /notes/{user_id}`
/// applies to top-level notes. So there is no `id` in the payload, and the
/// author key is `user_id`, not `user` -- `NetworkService.fetchReplies`
/// remaps both when building each reply's `FSNote`.
struct RawReplyNote: Decodable {
    // Real DB row id (task 20260904-reply-edit-button, backend step 1):
    // `GroupsManager.fetch_replies` now re-attaches the id `lookup()` already
    // had (previously discarded once unwrapped into a flat list) under this
    // key. Optional -- the personal-notes replies route has no server-side
    // implementation yet (out of scope; `NoteDetailView` never calls that
    // branch), so this stays nil there and `fetchReplies` below falls back
    // to a synthesized id rather than crashing a decode that's otherwise
    // still valid.
    let id:             String?
    let user_id:       String?
    let title:          String?
    let text:           String?
    let `public`:       Bool?
    let group_id:       String?
    let is_reply:       Bool?
    let parent_note_id: String?
    let timestamp:      String?
    let created_at:     String?
}
