// GroupThreadBadgeTests.swift -- task 20261208-chat-thread-badge-spacing
// (step 5): the pure rules behind the red dot on the Groups-list "Threads"
// folder row (FSGroupThreadBadge), the FSContact decode of the server's
// thread_unread_count, and the folder row's accessibility value. Pure value
// tests, no network. NOT built or run on the Linux authoring box (no
// xcodebuild); the testing gate / a Mac must run them.

import XCTest
@testable import FellowScript

final class GroupThreadBadgeTests: XCTestCase {

    private let t0 = Date(timeIntervalSince1970: 1_000)
    private let t1 = Date(timeIntervalSince1970: 2_000)

    private func change(_ tid: String, _ kind: FSThreadChange.Kind, wasUnread: Bool = false,
                        group: String = "g") -> FSThreadChange {
        FSThreadChange(groupId: group, threadId: tid, kind: kind, wasUnread: wasUnread)
    }

    // ── Seeding / throw-not-fabricate / preserve-cache ─────────────────────────

    func test_unknownState_showsNoDot() {
        XCTAssertFalse(FSGroupThreadBadge().hasUnread())
        XCTAssertFalse(FSGroupThreadBadge().seeded(serverCount: nil, at: t0).hasUnread())
    }

    func test_serverAggregate_drivesDot() {
        XCTAssertTrue(FSGroupThreadBadge().seeded(serverCount: 2, at: t0).hasUnread())
        XCTAssertFalse(FSGroupThreadBadge().seeded(serverCount: 0, at: t0).hasUnread())
        XCTAssertFalse(FSGroupThreadBadge().seeded(serverCount: -3, at: t0).hasUnread(), "negative clamps to 0")
    }

    func test_nilAggregate_keepsLastKnownState() {
        let known = FSGroupThreadBadge().seeded(serverCount: 1, at: t0)
        XCTAssertEqual(known.seeded(serverCount: nil, at: t1), known)
        XCTAssertTrue(known.seeded(serverCount: nil, at: t1).hasUnread())
    }

    func test_freshAggregate_replacesLiveState() {
        let live = FSGroupThreadBadge().seeded(serverCount: 0, at: t0).applying(change("a", .unreadIncrement))
        XCTAssertTrue(live.hasUnread())
        XCTAssertFalse(live.seeded(serverCount: 0, at: t1).hasUnread())
    }

    // ── Live changes ───────────────────────────────────────────────────────────

    func test_unreadIncrement_setsDot_withoutAnyAggregate() {
        XCTAssertTrue(FSGroupThreadBadge().applying(change("a", .unreadIncrement)).hasUnread())
    }

    func test_read_ofLiveIncrementedThread_clearsDot_caseInsensitively() {
        let b = FSGroupThreadBadge().seeded(serverCount: 0, at: t0)
            .applying(change("A", .unreadIncrement))
            .applying(change("a", .read))
        XCTAssertFalse(b.hasUnread())
    }

    func test_read_knownUnread_retiresOneCountedThread() {
        let b = FSGroupThreadBadge().seeded(serverCount: 1, at: t0)
            .applying(change("a", .read, wasUnread: true))
        XCTAssertFalse(b.hasUnread())
    }

    func test_read_knownUnread_keepsDot_whileOtherThreadsUnread() {
        let b = FSGroupThreadBadge().seeded(serverCount: 2, at: t0)
            .applying(change("a", .read, wasUnread: true))
        XCTAssertTrue(b.hasUnread())
    }

    func test_read_unknownStatus_neverClearsFalsely() {
        // Opening a thread that may not have been the unread one.
        let b = FSGroupThreadBadge().seeded(serverCount: 1, at: t0)
        XCTAssertEqual(b.applying(change("a", .read)), b)
        XCTAssertTrue(b.applying(change("a", .read)).hasUnread())
    }

    func test_repeatRead_ofSameThread_retiresOnlyOnce() {
        let b = FSGroupThreadBadge().seeded(serverCount: 2, at: t0)
            .applying(change("a", .read, wasUnread: true))
            .applying(change("a", .read, wasUnread: true))
        XCTAssertTrue(b.hasUnread(), "second read of the same thread must not retire the other counted thread")
    }

    func test_incrementAfterRead_setsDotAgain() {
        let b = FSGroupThreadBadge().seeded(serverCount: 1, at: t0)
            .applying(change("a", .read, wasUnread: true))
            .applying(change("a", .unreadIncrement))
        XCTAssertTrue(b.hasUnread())
    }

    func test_deleteOfLiveUnreadThread_clearsIt_renameIsNoOp() {
        let b = FSGroupThreadBadge().applying(change("a", .unreadIncrement))
        XCTAssertFalse(b.applying(change("a", .deleted)).hasUnread())
        XCTAssertEqual(b.applying(change("a", .renamed("x"))), b)
    }

    // ── Consistency with the loaded dropdown rows ──────────────────────────────

    func test_rowWithUnread_alwaysShowsDot() {
        let rows = [FSThreadSummary(id: "a", unreadCount: 1)]
        XCTAssertTrue(FSGroupThreadBadge().hasUnread(rows: rows, rowsComplete: true, rowsFetchedAt: t1))
    }

    func test_freshCompleteRows_areAuthoritative() {
        // Server said 1 unread (read since via another device); rows fetched later say none.
        let b = FSGroupThreadBadge().seeded(serverCount: 1, at: t0)
        let rows = [FSThreadSummary(id: "a"), FSThreadSummary(id: "b")]
        XCTAssertFalse(b.hasUnread(rows: rows, rowsComplete: true, rowsFetchedAt: t1))
    }

    func test_rowsOlderThanAggregate_orIncomplete_orCacheOnly_doNotClear() {
        let b = FSGroupThreadBadge().seeded(serverCount: 1, at: t1)
        let rows = [FSThreadSummary(id: "a")]
        XCTAssertTrue(b.hasUnread(rows: rows, rowsComplete: true, rowsFetchedAt: t0), "stale rows")
        XCTAssertTrue(b.hasUnread(rows: rows, rowsComplete: false, rowsFetchedAt: t1), "unread may be beyond page 1")
        XCTAssertTrue(b.hasUnread(rows: rows, rowsComplete: true, rowsFetchedAt: nil), "disk-cache rows only")
    }

    func test_completeRows_plusLiveIncrementOnUnlistedThread_showsDot() {
        let b = FSGroupThreadBadge().seeded(serverCount: 0, at: t0).applying(change("new", .unreadIncrement))
        let rows = [FSThreadSummary(id: "a")]
        XCTAssertTrue(b.hasUnread(rows: rows, rowsComplete: true, rowsFetchedAt: t1))
    }

    func test_completeRows_listedThreadReadInRows_noDot() {
        // The dropdown VM applies .read to its rows too; a listed thread is judged by its row.
        let b = FSGroupThreadBadge().seeded(serverCount: 0, at: t0).applying(change("a", .unreadIncrement))
        let rows = FSThreadUnread.markingRead([FSThreadSummary(id: "a", unreadCount: 1)], threadId: "a")
        XCTAssertFalse(b.hasUnread(rows: rows, rowsComplete: true, rowsFetchedAt: t1))
    }

    // ── Per-group seeding from contacts ────────────────────────────────────────

    func test_seeding_fromContacts_groupsOnly_keyedLowercased_nilKeepsLastKnown() {
        let start = FSGroupThreadBadge.seeding([:], from: [
            FSContact(id: "G1", name: "One", type: .group, threadUnreadCount: 1),
            FSContact(id: "g2", name: "Two", type: .group, threadUnreadCount: 0),
            FSContact(id: "f1", name: "Friend", type: .friend),
        ], at: t0)
        XCTAssertNil(start["f1"])
        XCTAssertTrue(start["g1"]?.hasUnread() ?? false)
        XCTAssertFalse(start["g2"]?.hasUnread() ?? true)

        // A later refresh where G1's aggregate is missing (failed group fetch) keeps its dot.
        let next = FSGroupThreadBadge.seeding(start, from: [
            FSContact(id: "G1", name: "One", type: .group),
            FSContact(id: "g2", name: "Two", type: .group, threadUnreadCount: 3),
        ], at: t1)
        XCTAssertTrue(next["g1"]?.hasUnread() ?? false)
        XCTAssertTrue(next["g2"]?.hasUnread() ?? false)
    }

    func test_seeding_onlyMissing_neverOverwritesLiveState() {
        let live = ["g1": FSGroupThreadBadge().seeded(serverCount: 0, at: t1)]
        let cached = [FSContact(id: "g1", name: "One", type: .group, threadUnreadCount: 4),
                      FSContact(id: "g2", name: "Two", type: .group, threadUnreadCount: 1)]
        let next = FSGroupThreadBadge.seeding(live, from: cached, at: .distantPast, onlyMissing: true)
        XCTAssertFalse(next["g1"]?.hasUnread() ?? true)
        XCTAssertTrue(next["g2"]?.hasUnread() ?? false)
    }

    // ── Accessibility / decoding ───────────────────────────────────────────────

    func test_accessibilityValue() {
        XCTAssertEqual(FSGroupThreadBadge.accessibilityValue(expanded: false, hasUnread: false), "Collapsed")
        XCTAssertEqual(FSGroupThreadBadge.accessibilityValue(expanded: true, hasUnread: false), "Expanded")
        XCTAssertEqual(FSGroupThreadBadge.accessibilityValue(expanded: false, hasUnread: true), "Collapsed, unread threads")
    }

    func test_rawThreadUnread_decodes_missingAsNil() throws {
        let dec = JSONDecoder()
        XCTAssertEqual(try dec.decode(RawGroupThreadUnread.self, from: Data(#"{"thread_unread_count":2,"group":{}}"#.utf8)).thread_unread_count, 2)
        XCTAssertNil(try dec.decode(RawGroupThreadUnread.self, from: Data(#"{"group":{}}"#.utf8)).thread_unread_count)
        XCTAssertNil(try? dec.decode(RawGroupThreadUnread.self, from: Data(#"{"thread_unread_count":"x"}"#.utf8)),
                     "malformed fails this tiny decode only, so the caller gets nil, not a guess")
    }

    func test_contact_cacheRoundTrip_keepsCount_andOldCacheDecodesNil() throws {
        let c = FSContact(id: "g", name: "G", type: .group, threadUnreadCount: 2)
        let back = try JSONDecoder().decode(FSContact.self, from: JSONEncoder().encode(c))
        XCTAssertEqual(back.threadUnreadCount, 2)
        // A contact cached before this field existed has no key at all.
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(c)) as? [String: Any])
        json.removeValue(forKey: "threadUnreadCount")
        let old = try JSONDecoder().decode(FSContact.self, from: JSONSerialization.data(withJSONObject: json))
        XCTAssertNil(old.threadUnreadCount)
    }
}
