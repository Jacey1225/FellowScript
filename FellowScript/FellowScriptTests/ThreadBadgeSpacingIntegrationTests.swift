// ThreadBadgeSpacingIntegrationTests.swift -- task 20261208-chat-thread-badge-spacing,
// testing step 6. GroupThreadBadgeTests covers FSGroupThreadBadge's pure rules;
// this file covers the wiring around them and the spacing change:
//   1. Spacing: the group chip-row bottom inset clears the whole fade ramp plus a
//      visible gap, DMs/threads keep 8pt, and the one bottom sentinel uses the
//      same condition as bottomEdgeFade (so pin-to-bottom still reaches the end).
//   2. NetworkService.fetchContacts (real client, URLProtocol stub) decodes
//      thread_unread_count in the paged and legacy group shapes, and a missing,
//      malformed or negative value, or a failed group fetch, gives nil (unknown).
//   3. ChatViewModel: live FSThreadChange notifications drive the per-group
//      badge before any dropdown loads; a contacts refresh seeds it; a failed
//      refresh or a nil aggregate keeps the last known state.
//   4. ChatThreadViewModel: opening a thread that its row reported unread posts
//      .read with wasUnread = true (once); a 0-unread open posts wasUnread = false;
//      a failed mark-read posts nothing.

import XCTest
@testable import FellowScript

// MARK: - Seam: mark-read on the shared test double (off = throws, as before)

enum ThreadBadgeReadSeam {
    static var succeed = false
    static var calls: [String] = []
    static func reset() { succeed = false; calls = [] }
}

extension ThrowingTestDataService {
    func markThreadRead(userId: String, groupId: String, threadId: String) async throws {
        ThreadBadgeReadSeam.calls.append(threadId)
        // Same error the protocol's default implementation throws, so every
        // other test using this double sees unchanged behaviour.
        guard ThreadBadgeReadSeam.succeed else { throw FSThreadsError.failed("Threads aren't available right now.") }
    }
}

// MARK: - 1. Spacing

final class ChatGroupBottomInsetTests: XCTestCase {

    private func src(_ rel: String) throws -> String {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        return try String(contentsOf: root.appendingPathComponent("FellowScript/\(rel)"), encoding: .utf8)
    }

    func test_groupChipRowInset_clearsWholeRamp_plusVisibleGap() {
        XCTAssertEqual(BottomEdgeAlphaMask.groupChipRowBottomInset, BottomEdgeAlphaMask.rampHeight + Theme.spacingSM)
        XCTAssertEqual(BottomEdgeAlphaMask.groupChipRowBottomInset, 44)
        XCTAssertGreaterThan(BottomEdgeAlphaMask.groupChipRowBottomInset, BottomEdgeAlphaMask.rampHeight,
                             "an inset at or below the ramp leaves the newest bubble translucent (the crowding bug)")
    }

    func test_listBottomInset_onlyGroupChipRowGetsTallerInset() {
        XCTAssertEqual(BottomEdgeAlphaMask.listBottomInset(chipRowShows: true), BottomEdgeAlphaMask.groupChipRowBottomInset)
        XCTAssertEqual(BottomEdgeAlphaMask.listBottomInset(chipRowShows: false), Theme.spacingSM, "DMs and thread view unchanged")
        // The condition that feeds it: group main chat only.
        XCTAssertTrue(GroupInfoCategory.rowShows(isGroup: true, isThreadOpen: false))
        XCTAssertFalse(GroupInfoCategory.rowShows(isGroup: true, isThreadOpen: true))
        XCTAssertFalse(GroupInfoCategory.rowShows(isGroup: false, isThreadOpen: false))
    }

    func test_source_singleSentinel_carriesInset_sameConditionAsFade() throws {
        let s = try src("Chat/ChatThreadView.swift")
        let cond = "GroupInfoCategory.rowShows(isGroup: contact.type == .group, isThreadOpen: vm.isThreadOpen)"
        XCTAssertEqual(s.components(separatedBy: ".id(Self.bottomSentinelId)").count - 1, 1, "exactly one bottom pin target")
        let sentinel = try XCTUnwrap(s.range(of: ".id(Self.bottomSentinelId)"))
        let before = String(s[..<sentinel.lowerBound].suffix(260))
        XCTAssertTrue(before.contains("BottomEdgeAlphaMask.listBottomInset(\n                                    chipRowShows: \(cond))"),
                      "the inset lives on the sentinel itself, so scrollTo(sentinel, .bottom) reaches the true end")
        XCTAssertFalse(before.contains("Color.clear.frame(height: Theme.spacingSM)\n                                .id"), "old fixed 8pt sentinel gone")
        XCTAssertTrue(s.contains(".bottomEdgeFade(\(cond))"), "fade and inset switch on the same expression")
        // No extra bottom spacer/padding after the sentinel that pin-to-bottom could not reach.
        let after = String(s[sentinel.upperBound...].prefix(120))
        XCTAssertTrue(after.contains("}\n                        .padding(.top, 4)\n"), "LazyVStack ends right after the sentinel; only top padding")
    }

    func test_source_jumpToLatestThreshold_staysAboveInset() throws {
        let s = try src("Chat/ChatThreadView.swift")
        let r = try XCTUnwrap(s.range(of: #"jumpToLatestThreshold: CGFloat = (\d+)"#, options: .regularExpression))
        let value = try XCTUnwrap(Double(s[r].split(separator: "=").last!.trimmingCharacters(in: .whitespaces)))
        XCTAssertGreaterThan(CGFloat(value), BottomEdgeAlphaMask.groupChipRowBottomInset,
                             "the jump button must not show while resting at the bottom")
    }
}

// MARK: - 2. fetchContacts decode (real NetworkService)

final class BadgeContactsStubURLProtocol: URLProtocol {
    static var active = false
    /// path (no query) -> (status, body). Unlisted paths 404.
    static var routes: [String: (Int, String)] = [:]
    static var urls: [String] = []
    static func reset() { routes = [:]; urls = [] }

    override class func canInit(with request: URLRequest) -> Bool { active && request.url?.host == "fellowscript.com" }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let url = request.url!
        Self.urls.append(url.absoluteString)
        let route = Self.routes[url.path] ?? (404, #"{"detail":"nf"}"#)
        let resp = HTTPURLResponse(url: url, statusCode: route.0, httpVersion: "HTTP/1.1",
                                   headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: route.1.data(using: .utf8)!)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

final class ThreadUnreadContactsDecodeTests: XCTestCase {

    override func setUp() {
        BadgeContactsStubURLProtocol.reset()
        BadgeContactsStubURLProtocol.active = true
        URLProtocol.registerClass(BadgeContactsStubURLProtocol.self)
        BadgeContactsStubURLProtocol.routes["/api/user/me"] =
            (200, #"{"user_id":"me","username":"Me","email":"m@x.com","friends":[],"groups":["g1","g2","g3","g4","g5"]}"#)
    }
    override func tearDown() {
        BadgeContactsStubURLProtocol.active = false
        URLProtocol.unregisterClass(BadgeContactsStubURLProtocol.self)
    }

    private let svc = NetworkService.shared

    private func legacy(_ title: String, extra: String) -> String {
        #"{"group":{"title":"\#(title)","users":["me","x"]},"members":["X"],"host_msgs":[],"other_msgs":[{"id":"c","text":"gm","from_user":"x","timestamp":"2026-10-01T08:10:00Z"}]\#(extra)}"#
    }
    private func paged(_ title: String, extra: String) -> String {
        #"{"group":{"title":"\#(title)","users":["me","x"]},"members":["X"],"messages":[{"id":"p1","text":"latest","from_user":"x-name","mine":false,"timestamp":"2026-10-01T09:30:00Z"}],"page":{"limit":1,"has_more":true,"next_cursor_timestamp":"t","next_cursor_id":"p1"}\#(extra)}"#
    }

    private func route(_ body: (String, String) -> String) {
        BadgeContactsStubURLProtocol.routes["/api/groups/me/g1"] = (200, body("G1", #","thread_unread_count":2"#))
        BadgeContactsStubURLProtocol.routes["/api/groups/me/g2"] = (200, body("G2", ""))                              // flag off: omitted
        BadgeContactsStubURLProtocol.routes["/api/groups/me/g3"] = (200, body("G3", #","thread_unread_count":"two""#)) // malformed
        BadgeContactsStubURLProtocol.routes["/api/groups/me/g4"] = (200, body("G4", #","thread_unread_count":-1"#))   // negative
        BadgeContactsStubURLProtocol.routes["/api/groups/me/g5"] = (500, #"{"detail":"boom"}"#)                     // failed fetch
    }

    private func check(_ contacts: [FSContact], file: StaticString = #filePath, line: UInt = #line) {
        func g(_ id: String) -> FSContact? { contacts.first { $0.id == id } }
        XCTAssertEqual(g("g1")?.threadUnreadCount, 2, file: file, line: line)
        XCTAssertNil(g("g2")?.threadUnreadCount, "missing field = unknown, never a fabricated 0", file: file, line: line)
        XCTAssertNil(g("g3")?.threadUnreadCount, "malformed = unknown", file: file, line: line)
        XCTAssertEqual(g("g3")?.name, "G3", "a malformed aggregate must not fail the whole group row", file: file, line: line)
        XCTAssertEqual(g("g3")?.preview.isEmpty, false, file: file, line: line)
        XCTAssertNil(g("g4")?.threadUnreadCount, "negative = unknown", file: file, line: line)
        XCTAssertNotNil(g("g5"), "failed group fetch still lists the group", file: file, line: line)
        XCTAssertNil(g("g5")?.threadUnreadCount, file: file, line: line)
    }

    func test_legacyShape_decodesAggregate() async throws {
        route(legacy)
        let (contacts, _) = try await svc.fetchContacts(userId: "me", capabilities: .allOff)
        XCTAssertFalse(BadgeContactsStubURLProtocol.urls.contains { $0.contains("/groups/") && $0.contains("limit") })
        check(contacts)
    }

    func test_pagedShape_decodesAggregate_noExtraRequests() async throws {
        route(paged)
        let caps = FSCapabilities(features: ["chat_pagination": true, "threads": true], exploreLink: nil, termsCurrent: true)
        let (contacts, _) = try await svc.fetchContacts(userId: "me", capabilities: caps)
        XCTAssertTrue(BadgeContactsStubURLProtocol.urls.contains { $0.hasSuffix("/groups/me/g1?limit=1") })
        XCTAssertFalse(BadgeContactsStubURLProtocol.urls.contains { $0.contains("/threads") },
                       "the badge must not cost a threads request per group")
        // One request per healthy group, as before (g5's 500 gets get()'s one bounded retry).
        for g in ["g1", "g2", "g3", "g4"] {
            XCTAssertEqual(BadgeContactsStubURLProtocol.urls.filter { $0.contains("/groups/me/\(g)?") }.count, 1, g)
        }
        check(contacts)
    }
}

// MARK: - 3. ChatViewModel owns live per-group badge state

@MainActor
final class ChatViewModelThreadBadgeTests: XCTestCase {

    private func eventually(_ what: String, timeout: TimeInterval = 3, _ cond: () -> Bool) async {
        let end = Date().addingTimeInterval(timeout)
        while Date() < end { if cond() { return }; try? await Task.sleep(nanoseconds: 20_000_000) }
        XCTFail("timed out waiting: \(what)")
    }
    private func settle() async { try? await Task.sleep(nanoseconds: 150_000_000) }
    private func uid() -> String { "badge-\(UUID().uuidString)" }
    private func group(_ id: String, _ count: Int?) -> FSContact {
        var c = FSContact(id: id, name: id, type: .group, toUsers: ["me", "x"])
        c.threadUnreadCount = count
        return c
    }

    func test_liveIncrement_setsDot_beforeAnyDropdownOrAggregate_caseInsensitiveGroupId() async {
        let vm = ChatViewModel()
        let gid = "Group-\(UUID().uuidString)"
        XCTAssertFalse(vm.threadBadge(forGroup: gid).hasUnread())
        FSThreadChange(groupId: gid.uppercased(), threadId: "T1", kind: .unreadIncrement).post()
        await eventually("increment applied") { vm.threadBadge(forGroup: gid).hasUnread() }
        // Other groups are untouched.
        XCTAssertFalse(vm.threadBadge(forGroup: "other-\(UUID().uuidString)").hasUnread())
        // Opening that thread clears it.
        FSThreadChange(groupId: gid, threadId: "t1", kind: .read).post()
        await eventually("read applied") { !vm.threadBadge(forGroup: gid).hasUnread() }
    }

    func test_refresh_seedsFromAggregate_readOfKnownUnreadClears_otherUnreadKeeps() async {
        let s = ThrowingTestDataService(); let user = uid()
        let a = "ga-\(UUID().uuidString)", b = "gb-\(UUID().uuidString)", c = "gc-\(UUID().uuidString)"
        s.fetchContactsResult = [group(a, 1), group(b, 2), group(c, 0)]
        let vm = ChatViewModel()
        await vm.refresh(service: s, userId: user)
        XCTAssertTrue(vm.threadBadge(forGroup: a).hasUnread())
        XCTAssertTrue(vm.threadBadge(forGroup: b).hasUnread())
        XCTAssertFalse(vm.threadBadge(forGroup: c).hasUnread())

        // A read whose opener knew it was unread retires the only counted thread.
        FSThreadChange(groupId: a, threadId: "t1", kind: .read, wasUnread: true).post()
        await eventually("a cleared") { !vm.threadBadge(forGroup: a).hasUnread() }
        // With two unread threads, one read keeps the dot.
        FSThreadChange(groupId: b, threadId: "t1", kind: .read, wasUnread: true).post()
        await settle()
        XCTAssertTrue(vm.threadBadge(forGroup: b).hasUnread(), "never clear while another thread is unread")
        // A read with unknown prior state never clears falsely.
        FSThreadChange(groupId: b, threadId: "t2", kind: .read).post()
        await settle()
        XCTAssertTrue(vm.threadBadge(forGroup: b).hasUnread())
    }

    func test_failedRefresh_andNilAggregate_keepLastKnown_freshZeroClears() async {
        let s = ThrowingTestDataService(); let user = uid()
        let a = "ga-\(UUID().uuidString)"
        s.fetchContactsResult = [group(a, 1)]
        let vm = ChatViewModel()
        await vm.refresh(service: s, userId: user)
        XCTAssertTrue(vm.threadBadge(forGroup: a).hasUnread())

        s.fetchContactsError = AppError.networkError("offline")
        await vm.refresh(service: s, userId: user)
        XCTAssertTrue(vm.threadBadge(forGroup: a).hasUnread(), "failed refresh keeps the last known badge")

        s.fetchContactsError = nil
        s.fetchContactsResult = [group(a, nil)]
        await vm.refresh(service: s, userId: user)
        XCTAssertTrue(vm.threadBadge(forGroup: a).hasUnread(), "nil aggregate (field missing/failed) keeps the last known badge")

        s.fetchContactsResult = [group(a, 0)]
        await vm.refresh(service: s, userId: user)
        XCTAssertFalse(vm.threadBadge(forGroup: a).hasUnread(), "a fresh 0 from the server clears it")
    }

    func test_freshAggregateAfterLiveIncrement_isAuthoritative() async {
        let s = ThrowingTestDataService(); let user = uid()
        let a = "ga-\(UUID().uuidString)"
        s.fetchContactsResult = [group(a, 0)]
        let vm = ChatViewModel()
        await vm.refresh(service: s, userId: user)
        FSThreadChange(groupId: a, threadId: "t9", kind: .unreadIncrement).post()
        await eventually("increment") { vm.threadBadge(forGroup: a).hasUnread() }
        s.fetchContactsResult = [group(a, 1)]
        await vm.refresh(service: s, userId: user)
        XCTAssertTrue(vm.threadBadge(forGroup: a).hasUnread())
    }
}

// MARK: - 4. ChatThreadViewModel reports wasUnread on the first mark-read

@MainActor
final class ThreadOpenMarkReadWasUnreadTests: XCTestCase {

    private var observer: NSObjectProtocol?
    private var posted: [FSThreadChange] = []
    private let group = FSContact(id: "group-1", name: "G", type: .group, toUsers: ["me", "x"])

    override func setUp() {
        ThreadsSeam.reset()
        ThreadBadgeReadSeam.reset()
        posted = []
        observer = NotificationCenter.default.addObserver(forName: FSThreadChange.notification, object: nil, queue: nil) { [weak self] note in
            guard let c = FSThreadChange.from(note), c.groupId == "group-1", c.kind == .read else { return }
            MainActor.assumeIsolated { self?.posted.append(c) }
        }
    }
    override func tearDown() {
        if let observer { NotificationCenter.default.removeObserver(observer) }
        ThreadBadgeReadSeam.reset()
    }

    private func m(_ id: String) -> FSMessage { FSMessage(id: id, text: id, mine: false, sender: "alice", timestamp: "2026-10-01T10:00:00Z") }
    private func service() -> ThrowingTestDataService {
        let s = ThrowingTestDataService()
        s.wsBaseOverride = "ws://127.0.0.1:1"
        s.historyResult = .paged(FSMessagePage(messages: [m("m1")], hasMore: false, cursor: nil))
        return s
    }
    private func loaded(_ s: ThrowingTestDataService, user: String) async -> ChatThreadViewModel {
        let vm = ChatThreadViewModel()
        let caps = FSCapabilities(features: ["threads": true, "chat_pagination": true], exploreLink: nil, termsCurrent: true)
        await vm.load(service: s, contact: group, userId: user, capabilities: caps)
        return vm
    }
    private func eventually(_ what: String, timeout: TimeInterval = 3, _ cond: () -> Bool) async {
        let end = Date().addingTimeInterval(timeout)
        while Date() < end { if cond() { return }; try? await Task.sleep(nanoseconds: 20_000_000) }
        XCTFail("timed out waiting: \(what)")
    }

    func test_openingRowReportedUnread_postsReadWithWasUnread() async {
        ThreadBadgeReadSeam.succeed = true
        let s = service(); let vm = await loaded(s, user: "u-\(UUID().uuidString)")
        ThreadsSeam.threadPages["t1"] = FSMessagePage(messages: [m("r1")], hasMore: false, cursor: nil)
        await vm.openThread(FSThreadSummary(id: "t1", unreadCount: 3), service: s, contact: group, userId: "me")
        await eventually("read posted") { !posted.isEmpty }
        XCTAssertEqual(posted.first?.threadId, "t1")
        XCTAssertEqual(posted.first?.wasUnread, true)
        vm.disconnect()
    }

    func test_openingRowWithZeroUnread_postsReadNotKnownUnread() async {
        ThreadBadgeReadSeam.succeed = true
        let s = service(); let vm = await loaded(s, user: "u-\(UUID().uuidString)")
        await vm.openThread(FSThreadSummary(id: "t2"), service: s, contact: group, userId: "me")
        await eventually("read posted") { !posted.isEmpty }
        XCTAssertEqual(posted.first?.wasUnread, false, "0 can mean 'not reported', so it is never treated as known unread")
        vm.disconnect()
    }

    func test_wasUnread_doesNotLeakIntoTheNextOpen() async {
        ThreadBadgeReadSeam.succeed = true
        let s = service(); let vm = await loaded(s, user: "u-\(UUID().uuidString)")
        await vm.openThread(FSThreadSummary(id: "t3", unreadCount: 1), service: s, contact: group, userId: "me")
        await eventually("first read") { posted.count == 1 }
        vm.closeThread()
        await vm.openThread(FSThreadSummary(id: "t5"), service: s, contact: group, userId: "me")
        await eventually("second read") { posted.count == 2 }
        XCTAssertEqual(posted.map(\.threadId), ["t3", "t5"])
        XCTAssertEqual(posted.map(\.wasUnread), [true, false])
        vm.disconnect()
    }

    func test_failedMarkRead_postsNothing_soBadgeIsNotCleared() async {
        ThreadBadgeReadSeam.succeed = false
        let s = service(); let vm = await loaded(s, user: "u-\(UUID().uuidString)")
        await vm.openThread(FSThreadSummary(id: "t4", unreadCount: 2), service: s, contact: group, userId: "me")
        await eventually("mark attempted") { ThreadBadgeReadSeam.calls.contains("t4") }
        try? await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertTrue(posted.isEmpty, "a failed mark-read must not clear any badge")
        vm.disconnect()
    }
}
