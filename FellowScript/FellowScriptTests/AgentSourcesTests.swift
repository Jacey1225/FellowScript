import XCTest
@testable import FellowScript

/// Ask AI trusted sources: the structured source list that rides with a reply
/// (live frame and stored history). Decoding must be lenient and links safe.
final class AgentSourcesTests: XCTestCase {

    func testHistoryMessageDecodesSources() throws {
        let json = """
        {"m1": {"content": "Grace is free [1].", "title": "assistant", "timestamp": "2026-12-22T10:00:00",
                "sources": [{"n": 1, "title": "What Is Grace?", "domain": "ligonier.org",
                             "url": "https://learn.ligonier.org/articles/what-grace", "tradition": "protestant"}]}}
        """.data(using: .utf8)!
        let dict = try JSONDecoder().decode([String: RawAgentMsg].self, from: json)
        let list = FSAgentSource.clean(dict["m1"]?.sources)
        XCTAssertEqual(list.count, 1)
        XCTAssertEqual(list[0].title, "What Is Grace?")
        XCTAssertEqual(list[0].traditionLabel, "Protestant")
        XCTAssertNotNil(list[0].safeURL)
    }

    func testOldMessageWithoutSourcesStillDecodes() throws {
        let json = #"{"m1": {"content": "Hello", "title": "user", "timestamp": "2026-12-22T10:00:00"}}"#.data(using: .utf8)!
        let dict = try JSONDecoder().decode([String: RawAgentMsg].self, from: json)
        XCTAssertEqual(dict["m1"]?.content, "Hello")
        XCTAssertTrue(FSAgentSource.clean(dict["m1"]?.sources).isEmpty)
    }

    func testMalformedSourcesNeverCostTheMessage() throws {
        let json = #"{"m1": {"content": "Hi", "title": "assistant", "sources": "nope"}, "m2": {"content": "Yo", "title": "assistant", "sources": [5, null, {"title": 7}]}}"#.data(using: .utf8)!
        let dict = try JSONDecoder().decode([String: RawAgentMsg].self, from: json)
        XCTAssertEqual(dict["m1"]?.content, "Hi")
        XCTAssertTrue(FSAgentSource.clean(dict["m1"]?.sources).isEmpty)
        XCTAssertEqual(dict["m2"]?.content, "Yo")
    }

    func testOnlyHttpLinksOpen() {
        XCTAssertNil(FSAgentSource(title: "x", url: "javascript:alert(1)").safeURL)
        XCTAssertNil(FSAgentSource(title: "x", url: "data:text/html,hi").safeURL)
        XCTAssertNil(FSAgentSource(title: "x", url: "").safeURL)
        XCTAssertNil(FSAgentSource(title: "x", url: nil).safeURL)
        XCTAssertNotNil(FSAgentSource(title: "x", url: "https://www.desiringgod.org/a").safeURL)
    }

    func testLiveFrameSourcesParse() {
        let frame: [String: Any] = ["role": "assistant", "content": "Hi [1]",
            "sources": [["n": 1, "title": "A", "domain": "goarch.org", "url": "https://www.goarch.org/a", "tradition": "orthodox"],
                        ["n": 2, "title": ""]]]
        let list = FSAgentSource.clean(FSAgentSource.decodeList(frame["sources"]))
        XCTAssertEqual(list.map(\.title), ["A"])
        XCTAssertEqual(list[0].traditionLabel, "Orthodox")
        XCTAssertTrue(FSAgentSource.decodeList(nil).isEmpty)
        XCTAssertTrue(FSAgentSource.decodeList("junk").isEmpty)
    }

    func testReplyWithoutSourcesIsUnchanged() {
        let m = FSAgentMessage(id: "1", text: "t", mine: false, timestamp: "")
        XCTAssertTrue(m.sources.isEmpty)
    }
}
