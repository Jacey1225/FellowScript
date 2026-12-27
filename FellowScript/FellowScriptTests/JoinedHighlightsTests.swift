// JoinedHighlightsTests.swift -- testing gate, task
// 20261227-joined-highlights-fellowship. Passage derivation (same rule as the
// server), verse selection, passage writes and their revert, friends' chapter
// data and hidden list, the sharing setting, and the request shapes.

import XCTest
@testable import FellowScript

// MARK: - Stub transport

final class HighlightStubProtocol: URLProtocol {
    struct Seen { let method: String; let path: String; let query: String; let body: [String: Any]? }
    nonisolated(unsafe) static var seen: [Seen] = []
    nonisolated(unsafe) static var respond: (Seen) -> (Int, String) = { _ in (200, "{}") }

    static func reset() { seen = []; respond = { _ in (200, "{}") } }

    override class func canInit(with request: URLRequest) -> Bool {
        let p = request.url?.path ?? ""
        return p.contains("/notes/highlight")
    }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        var data = request.httpBody
        if data == nil, let stream = request.httpBodyStream {
            stream.open()
            var out = Data()
            var buffer = [UInt8](repeating: 0, count: 4096)
            while true {
                let n = stream.read(&buffer, maxLength: buffer.count)
                if n <= 0 { break }
                out.append(buffer, count: n)
            }
            stream.close()
            data = out
        }
        let url = request.url!
        let row = Seen(method: request.httpMethod ?? "GET", path: url.path, query: url.query ?? "",
                       body: data.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] })
        Self.seen.append(row)
        let (status, text) = Self.respond(row)
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(text.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

// MARK: - Derivation (mirrors api/tests/test_highlight_passages.py)

final class HighlightRunTests: XCTestCase {
    private let green = "#6DBF7E", blue = "#7EB8E0"

    private func colors(_ verses: [Int], _ color: String, chapter: Int = 3) -> [String: String] {
        Dictionary(uniqueKeysWithValues: verses.map { ("Exodus-\(chapter)-\($0)", color) })
    }
    private func ids(_ verses: [Int], _ id: String, chapter: Int = 3) -> [String: String] {
        Dictionary(uniqueKeysWithValues: verses.map { ("Exodus-\(chapter)-\($0)", id) })
    }
    private func labels(_ c: [String: String], _ p: [String: String]) -> [String] {
        HighlightRun.derive(colors: c, passages: p).map(\.label)
    }

    func test_neighborsWithOneIdAndColor_areOnePassage() {
        XCTAssertEqual(labels(colors([2, 3, 4, 5], green), ids([2, 3, 4, 5], "a")), ["Exodus 3:2-5"])
    }

    func test_oldSingleHighlightsStaySeparate() {
        XCTAssertEqual(labels(colors([2, 3], green), [:]), ["Exodus 3:2", "Exodus 3:3"])
    }

    func test_removingMiddleVerseSplits() {
        XCTAssertEqual(labels(colors([2, 3, 5], green), ids([2, 3, 5], "a")), ["Exodus 3:2-3", "Exodus 3:5"])
    }

    func test_partialRecolorSplits_andDifferentIdsOrChaptersNeverJoin() {
        var c = colors([2, 3, 4], green)
        c["Exodus-3-3"] = blue
        XCTAssertEqual(labels(c, ids([2, 3, 4], "a")), ["Exodus 3:2", "Exodus 3:3", "Exodus 3:4"])
        XCTAssertEqual(labels(colors([2, 3], green), ["Exodus-3-2": "a", "Exodus-3-3": "b"]).count, 2)
        var two = colors([22], green, chapter: 3)
        two["Exodus-4-23"] = green
        XCTAssertEqual(labels(two, ["Exodus-3-22": "a", "Exodus-4-23": "a"]).count, 2)
    }

    func test_orderIsVerseOrderNotStringOrder() {
        XCTAssertEqual(labels(colors([10, 2, 9], green), ids([9, 10], "a")), ["Exodus 3:2", "Exodus 3:9-10"])
    }

    func test_containing_onlyForHighlightedVerses() {
        let c = colors([4, 5], green), p = ids([4, 5], "a")
        XCTAssertEqual(HighlightRun.containing(book: "Exodus", chapter: 3, verse: 5, colors: c, passages: p)?.verses, 4...5)
        XCTAssertNil(HighlightRun.containing(book: "Exodus", chapter: 3, verse: 6, colors: c, passages: p))
    }

    func test_write_absorbsTouchingSameColorPassage_notLegacyOrOtherColor() {
        var c = colors([2, 3], green)           // same-color passage touching from the left
        c["Exodus-3-7"] = green                  // old single highlight beside the range
        c.merge(colors([9, 10], blue)) { $1 }    // other color
        var p = ids([2, 3], "a")
        p.merge(ids([9, 10], "z")) { $1 }
        let out = HighlightRun.passagesAfterWrite(book: "Exodus", chapter: 3, range: 4...6, color: green,
                                                  id: "new", colors: c, passages: p)
        for v in 2...6 { XCTAssertEqual(out["Exodus-3-\(v)"], "new", "verse \(v)") }
        XCTAssertNil(out["Exodus-3-7"])
        XCTAssertEqual(out["Exodus-3-9"], "z")
    }

    func test_accessibleLabel() {
        let run = HighlightRun(book: "Exodus", chapter: 3, start: 2, end: 5, color: green, passageId: "a")
        XCTAssertEqual(run.spokenLabel, "Exodus 3, verses 2 to 5")
        XCTAssertEqual(run.keys, ["Exodus-3-2", "Exodus-3-3", "Exodus-3-4", "Exodus-3-5"])
    }

    func test_selection_extendsBothWaysFromAnchor_andExitsOnSoleVerse() {
        let s = VerseSelection(anchor: 5)
        XCTAssertNil(s.tapping(5))
        XCTAssertEqual(s.tapping(8)?.range, 5...8)
        XCTAssertEqual(s.tapping(8)?.tapping(2)?.range, 2...5)
        XCTAssertEqual(s.tapping(8)?.tapping(5)?.count, 1)
    }
}

// MARK: - Passage writes in the reader view model

@MainActor
final class PassageWriteTests: XCTestCase {
    private let green = "#6DBF7E", blue = "#7EB8E0"

    override func setUp() async throws { HighlightStubProtocol.reset(); URLProtocol.registerClass(HighlightStubProtocol.self) }
    override func tearDown() async throws { URLProtocol.unregisterClass(HighlightStubProtocol.self) }

    private func model(_ service: DataServiceProtocol) -> BibleViewModel {
        let vm = BibleViewModel()
        vm.service = service
        vm.curBook = "Exodus"; vm.curChapter = 3
        vm.highlights = ["Exodus-3-3": blue, "Exodus-3-8": blue]
        vm.reactions = ["Exodus-3-3": "\u{1F64F}"]
        return vm
    }

    private func wait(_ condition: () -> Bool) async {
        for _ in 0..<300 where !condition() { try? await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertTrue(condition())
    }

    func test_save_sendsRange_andAdoptsServerPassageId_keepingReaction() async {
        HighlightStubProtocol.respond = { _ in (200, ##"{"passage_id":"srv-1","keys":[],"color":"#6DBF7E"}"##) }
        let vm = model(NetworkService.shared)
        var changed: [String] = []
        vm.onRangeChanged = { changed = $0 }
        vm.persistPassage(2...4, color: green, userId: "u1")
        XCTAssertEqual(vm.highlights["Exodus-3-2"], green, "optimistic")
        await wait { !changed.isEmpty }
        XCTAssertEqual(Set(changed), ["Exodus-3-2", "Exodus-3-3", "Exodus-3-4"])
        XCTAssertEqual(vm.passageIds["Exodus-3-4"], "srv-1")
        XCTAssertEqual(vm.reactions["Exodus-3-3"], "\u{1F64F}")
        let req = HighlightStubProtocol.seen.last
        XCTAssertEqual(req?.method, "POST")
        XCTAssertTrue(req?.path.hasSuffix("/notes/highlight-passage/u1") == true)
        XCTAssertEqual(req?.body?["verse_start"] as? Int, 2)
        XCTAssertEqual(req?.body?["verse_end"] as? Int, 4)
        XCTAssertEqual(req?.body?["color"] as? String, green)
    }

    func test_saveFailure_revertsEveryVerse() async {
        let vm = model(ThrowingTestDataService())
        vm.persistPassage(2...4, color: green, userId: "u1")
        await wait { vm.saveError != nil }
        XCTAssertEqual(vm.highlights, ["Exodus-3-3": blue, "Exodus-3-8": blue])
        XCTAssertEqual(vm.passageIds, [:])
    }

    func test_removeFailure_restoresColorsPassagesAndReactions() async {
        let vm = model(ThrowingTestDataService())
        vm.highlights = ["Exodus-3-2": green, "Exodus-3-3": green]
        vm.passageIds = ["Exodus-3-2": "a", "Exodus-3-3": "a"]
        vm.persistRemoveRange(2...3, userId: "u1")
        XCTAssertTrue(vm.highlights.isEmpty, "optimistic")
        await wait { vm.saveError != nil }
        XCTAssertEqual(vm.highlights, ["Exodus-3-2": green, "Exodus-3-3": green])
        XCTAssertEqual(vm.passageIds, ["Exodus-3-2": "a", "Exodus-3-3": "a"])
        XCTAssertEqual(vm.reactions, ["Exodus-3-3": "\u{1F64F}"])
    }

    func test_removeMiddle_sendsDeleteRange() async {
        let vm = model(NetworkService.shared)
        vm.highlights = ["Exodus-3-2": green, "Exodus-3-3": green, "Exodus-3-4": green]
        var done = false
        vm.onRangeChanged = { _ in done = true }
        vm.persistRemoveRange(3...3, userId: "u1")
        await wait { done }
        let req = HighlightStubProtocol.seen.last
        XCTAssertEqual(req?.method, "DELETE")
        XCTAssertTrue(req?.query.contains("verse_start=3&verse_end=3") == true)
        XCTAssertEqual(Set(vm.highlights.keys), ["Exodus-3-2", "Exodus-3-4"])
    }
}

// MARK: - Friends' chapter data and hidden list

@MainActor
final class FriendHighlightsModelTests: XCTestCase {
    private let body = #"""
    {"friends":[
     {"user_id":"a","username":"Ann","profile_photo_url":null,"highlights":[
        {"verse":2,"color":"#6DBF7E","emoji":null,"timestamp":"2026-12-01 10:00:00","passage_id":"p"},
        {"verse":3,"color":"#6DBF7E","emoji":null,"timestamp":"2026-12-01 10:00:00","passage_id":"p"}]},
     {"user_id":"b","username":"Ben","highlights":[{"verse":3,"color":"#F5E642","passage_id":null}]}]}
    """#
    private var defaults: UserDefaults!

    override func setUp() async throws {
        HighlightStubProtocol.reset(); URLProtocol.registerClass(HighlightStubProtocol.self)
        defaults = UserDefaults(suiteName: "FriendHighlightsModelTests")
        defaults.removePersistentDomain(forName: "FriendHighlightsModelTests")
        let response = body
        HighlightStubProtocol.respond = { _ in (200, response) }
    }
    override func tearDown() async throws {
        URLProtocol.unregisterClass(HighlightStubProtocol.self)
        defaults.removePersistentDomain(forName: "FriendHighlightsModelTests")
    }

    private func loaded(_ model: FriendHighlightsModel, user: String = "me") async {
        await model.load(service: NetworkService.shared, userId: user, book: "Exodus", chapter: 3)
    }

    func test_countsPeoplePerVerse_andEachKeepsOwnRange() async {
        let model = FriendHighlightsModel(defaults: defaults)
        await loaded(model)
        XCTAssertEqual(model.state, .loaded)
        XCTAssertEqual(model.counts, [2: 1, 3: 2])
        let ann = FriendHighlightsModel.runs(of: model.friends[0], book: "Exodus", chapter: 3, grouped: true)
        XCTAssertEqual(ann.map(\.label), ["Exodus 3:2-3"])
        XCTAssertEqual(HighlightStubProtocol.seen.last?.query, "book=Exodus&chapter=3")
    }

    func test_hidden_isExcludedFromCounts_persistsPerViewer_andUnhides() async {
        let model = FriendHighlightsModel(defaults: defaults)
        await loaded(model)
        model.hide(model.friends[0])
        XCTAssertEqual(model.counts, [3: 1])
        let again = FriendHighlightsModel(defaults: defaults)
        await loaded(again)
        XCTAssertEqual(again.hidden.map(\.id), ["a"])
        let other = FriendHighlightsModel(defaults: defaults)
        await loaded(other, user: "someone-else")
        XCTAssertTrue(other.hidden.isEmpty)
        again.unhide("a")
        XCTAssertEqual(again.counts, [2: 1, 3: 2])
    }

    func test_failedLoad_isFailed_andDropsOldFriends() async {
        let model = FriendHighlightsModel(defaults: defaults)
        await loaded(model)
        HighlightStubProtocol.respond = { _ in (500, "{}") }
        await loaded(model)
        XCTAssertEqual(model.state, .failed)
        XCTAssertTrue(model.friends.isEmpty)
    }

    func test_clear_andBlock_dropFriendData() async {
        let model = FriendHighlightsModel(defaults: defaults)
        await loaded(model)
        NotificationCenter.default.post(name: .fsUserBlocked, object: "a")
        for _ in 0..<100 where model.friends.count > 1 { try? await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertEqual(model.friends.map(\.user_id), ["b"])
        model.clear()
        XCTAssertTrue(model.friends.isEmpty)
        XCTAssertEqual(model.state, .idle)
    }
}

// MARK: - Share my highlights

@MainActor
final class HighlightSharingModelTests: XCTestCase {
    override func setUp() async throws { HighlightStubProtocol.reset(); URLProtocol.registerClass(HighlightStubProtocol.self) }
    override func tearDown() async throws { URLProtocol.unregisterClass(HighlightStubProtocol.self) }

    func test_unansweredAccount_needsPrompt_andSavingAnswersIt() async {
        HighlightStubProtocol.respond = { r in (200, r.method == "GET" ? #"{"share_highlights":false,"asked":false}"# : "{}") }
        let model = HighlightSharingModel()
        await model.load(service: NetworkService.shared, userId: "u1")
        XCTAssertTrue(model.needsPrompt)
        XCTAssertEqual(model.share, false)
        let saved = await model.set(true, service: NetworkService.shared, userId: "u1")
        XCTAssertTrue(saved)
        XCTAssertEqual(model.share, true)
        XCTAssertFalse(model.needsPrompt)
        XCTAssertEqual(HighlightStubProtocol.seen.last?.method, "PUT")
        XCTAssertEqual(HighlightStubProtocol.seen.last?.body?["share_highlights"] as? Bool, true)
    }

    func test_failedSave_keepsConfirmedValue() async {
        HighlightStubProtocol.respond = { r in r.method == "GET" ? (200, #"{"share_highlights":false,"asked":true}"#) : (500, "{}") }
        let model = HighlightSharingModel()
        await model.load(service: NetworkService.shared, userId: "u1")
        let saved = await model.set(true, service: NetworkService.shared, userId: "u1")
        XCTAssertFalse(saved)
        XCTAssertEqual(model.share, false)
        XCTAssertNotNil(model.saveError)
        XCTAssertFalse(model.saving)
    }

    func test_olderServer404_hidesSetting() async {
        HighlightStubProtocol.respond = { _ in (404, "{}") }
        let model = HighlightSharingModel()
        await model.load(service: NetworkService.shared, userId: "u1")
        XCTAssertFalse(model.supported)
        XCTAssertFalse(model.needsPrompt)
    }

    func test_failedLoad_neverPrompts_andAccountSwitchResets() async {
        HighlightStubProtocol.respond = { _ in (500, "{}") }
        let model = HighlightSharingModel()
        await model.load(service: NetworkService.shared, userId: "u1")
        XCTAssertTrue(model.loadFailed)
        XCTAssertNil(model.share)
        XCTAssertFalse(model.needsPrompt)
        HighlightStubProtocol.respond = { _ in (200, #"{"share_highlights":true,"asked":true}"#) }
        await model.load(service: NetworkService.shared, userId: "u2")
        XCTAssertEqual(model.share, true)
        model.reset()
        XCTAssertNil(model.share)
    }
}

// MARK: - iPad "Some notes couldn't be refreshed" banner in the screenshots

/// MockDataService lists two "group-abc" notes in the personal fetch but returns
/// an empty group page, so any refresh over already-loaded notes trips the
/// kept-existing banner. A consistent backend does not.
@MainActor
final class MockNotesRefreshBannerTests: XCTestCase {
    func test_bannerComesFromMockGroupNotesMismatch_onSecondFetch() async {
        let userId = "banner-\(UUID().uuidString)"
        let vm = NotesViewModel()
        await vm.load(service: MockDataService.shared, userId: userId)
        XCTAssertNil(vm.refreshError, "first fetch, nothing loaded yet")
        await vm.refresh(service: MockDataService.shared, userId: userId)
        XCTAssertEqual(vm.refreshError,
                       "Wednesday Night Study: refresh returned no notes for a previously-populated group -- kept existing notes")
        await DiskCache.shared.remove(forKey: "notes:\(userId)")
    }
}
