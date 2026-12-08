// ChatOlderPageTriggerTests.swift -- task 20261207-chat-pagination-cascade.
// Bug: one scroll past the first page loaded every older page and left the
// reader at the start. Root cause: a prepend inserts rows below the older
// header without moving the offset, so the header never reports hidden; the
// scroll-geometry action saw it "visible" with nothing in flight and asked
// again after every merge. These tests drive the pure one-shot trigger with
// that exact event sequence, plus source guards for its wiring.
import XCTest
import CoreGraphics
@testable import FellowScript

final class ChatOlderPageTriggerTests: XCTestCase {

    /// The reader scrolls the header into view, a page merges, and the
    /// merge's own geometry changes keep arriving with the header still
    /// "visible": exactly one request.
    func test_oneArrivalAtTop_requestsOnce_despiteMergeGeometryChanges() {
        var t = OlderPageTrigger()
        var requests = 0
        t.headerVisibilityChanged(true)
        if t.shouldRequest(canLoad: true, contentFits: false) { requests += 1 }
        // In flight: geometry changes while loading.
        for _ in 0..<5 where t.shouldRequest(canLoad: false, contentFits: false) { requests += 1 }
        // Merged: isLoadingOlder is false again, the header never reported
        // hidden, and every content-size change calls in again.
        for _ in 0..<20 where t.shouldRequest(canLoad: true, contentFits: false) { requests += 1 }
        XCTAssertEqual(requests, 1)
        XCTAssertFalse(t.armed)
    }

    func test_rearmsOnlyAfterHeaderLeavesViewport_thenOneMoreRequest() {
        var t = OlderPageTrigger()
        t.headerVisibilityChanged(true)
        XCTAssertTrue(t.shouldRequest(canLoad: true, contentFits: false))
        XCTAssertFalse(t.shouldRequest(canLoad: true, contentFits: false))
        t.headerVisibilityChanged(false) // re-anchor / reader moved down
        XCTAssertTrue(t.armed)
        XCTAssertFalse(t.shouldRequest(canLoad: true, contentFits: false), "header off screen: nothing to load")
        t.headerVisibilityChanged(true)  // reader back at the top
        XCTAssertTrue(t.shouldRequest(canLoad: true, contentFits: false))
        XCTAssertFalse(t.shouldRequest(canLoad: true, contentFits: false))
    }

    func test_blockedCall_doesNotConsumeTheArrival() {
        var t = OlderPageTrigger()
        t.headerVisibilityChanged(true)
        // Gate closed (bottom not established yet / previous page in flight).
        XCTAssertFalse(t.shouldRequest(canLoad: false, contentFits: false))
        XCTAssertTrue(t.armed)
        XCTAssertTrue(t.shouldRequest(canLoad: true, contentFits: false), "fires once the gate opens")
    }

    func test_initialState_headerHidden_neverRequests() {
        var t = OlderPageTrigger()
        XCTAssertFalse(t.headerVisible)
        XCTAssertFalse(t.shouldRequest(canLoad: true, contentFits: false))
        XCTAssertFalse(t.shouldRequest(canLoad: true, contentFits: true))
    }

    func test_shortThread_autoFills_thenStopsOnceScrollable() {
        var t = OlderPageTrigger()
        t.headerVisibilityChanged(true)
        var requests = 0
        // Two pages that still fit the viewport: each merge may auto-fill.
        for _ in 0..<2 {
            if t.shouldRequest(canLoad: true, contentFits: true) { requests += 1 }
            _ = t.shouldRequest(canLoad: false, contentFits: true) // in flight
        }
        // Third page makes the content scrollable; header still on screen.
        for _ in 0..<10 where t.shouldRequest(canLoad: true, contentFits: false) { requests += 1 }
        XCTAssertEqual(requests, 2, "auto-fill while it fits, nothing more once it can scroll")
    }

    func test_retryTapped_leavesTriggerDisarmed() {
        var t = OlderPageTrigger()
        t.headerVisibilityChanged(true)
        t.retryTapped()
        XCTAssertFalse(t.armed)
        XCTAssertFalse(t.shouldRequest(canLoad: true, contentFits: false), "a retried page never chains another")
    }

    func test_rearm_onListSwap() {
        var t = OlderPageTrigger()
        t.headerVisibilityChanged(true)
        XCTAssertTrue(t.shouldRequest(canLoad: true, contentFits: false))
        t.rearm()
        XCTAssertTrue(t.shouldRequest(canLoad: true, contentFits: false))
    }

    func test_atTop_usesDistanceFromTop() {
        XCTAssertTrue(OlderPageTrigger.atTop(ChatScrollMetrics(contentHeight: 3000, containerHeight: 700, distanceFromBottom: 2300, distanceFromTop: 0)))
        XCTAssertTrue(OlderPageTrigger.atTop(ChatScrollMetrics(contentHeight: 3000, containerHeight: 700, distanceFromBottom: 2340, distanceFromTop: -40)), "rubber-band overscroll")
        XCTAssertFalse(OlderPageTrigger.atTop(ChatScrollMetrics(contentHeight: 3000, containerHeight: 700, distanceFromBottom: 0, distanceFromTop: 2300)))
    }

    /// Open: the header is "on screen" before the list fills, then the bottom
    /// pin jumps far away. With geometry feeding the trigger it leaves the top
    /// zone and nothing loads until the reader comes back up.
    func test_open_pinToBottom_doesNotLoad() {
        var t = OlderPageTrigger()
        t.headerVisibilityChanged(OlderPageTrigger.atTop(ChatScrollMetrics(distanceFromTop: 0)))
        XCTAssertFalse(t.shouldRequest(canLoad: false, contentFits: true), "gate closed during load")
        t.headerVisibilityChanged(OlderPageTrigger.atTop(ChatScrollMetrics(contentHeight: 3000, containerHeight: 700, distanceFromTop: 2300)))
        XCTAssertFalse(t.shouldRequest(canLoad: true, contentFits: false), "bottom established: no older load")
    }

    func test_visibleRowTracker_setAndRetain() {
        let v = VisibleRowTracker()
        v.set("a", visible: true); v.set("b", visible: true); v.set("c", visible: true)
        v.set("b", visible: false)
        XCTAssertEqual(v.ids, ["a", "c"])
        v.retain(["c", "z"])
        XCTAssertEqual(v.ids, ["c"])
    }

    // MARK: - Source guards for the wiring

    private func sourceOf(_ rel: String) throws -> String {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent(rel)
        return try String(contentsOf: url, encoding: .utf8)
    }

    func test_source_requestsGoThroughOneShotTrigger() throws {
        let s = try sourceOf("FellowScript/Chat/ChatThreadView.swift")
        XCTAssertTrue(s.contains("@State private var olderTrigger = OlderPageTrigger()"))
        XCTAssertTrue(s.contains("guard olderTrigger.shouldRequest(canLoad: true, contentFits: fits) else { return }"),
                      "every automatic older request must pass the one-shot trigger")
        XCTAssertTrue(s.contains("olderTrigger.headerVisibilityChanged(atTop)"),
                      "scroll geometry must feed the trigger (re-arm when out of the top zone)")
        XCTAssertFalse(s.contains("olderHeaderVisible = visible"),
                       "a bare visibility flag let merge geometry changes chain requests")
        XCTAssertFalse(s.contains("olderTrigger.headerVisibilityChanged(visible)"),
                       "a lazily evicted header never reports hidden: visibility callbacks must not drive the trigger")
        XCTAssertTrue(s.contains("olderTrigger.rearm()"), "thread enter/exit starts armed")
    }

    func test_source_mergeReanchorsByRowThenMessage_onWhatIsOnScreen() throws {
        let s = try sourceOf("FellowScript/Chat/ChatThreadView.swift")
        XCTAssertTrue(s.contains("let anchor = olderMergeAnchor(fallback: olderAnchorMessageId)"),
                      "merge must anchor on the row on screen now, not the stale request-time anchor")
        XCTAssertTrue(s.contains("proxy.scrollTo(row.id, anchor: .top)"),
                      "scroll to the anchor's group row first: the per-message marker is not realized after a prepend")
        XCTAssertTrue(s.contains("proxy.scrollTo(MessageGroupRow.anchorId(for: anchor), anchor: .top)"))
        XCTAssertTrue(s.contains("pendingOlderAnchor = anchor"),
                      "the re-anchor must wait for the merged rows: a scrollTo in the merge onChange is ignored")
        XCTAssertTrue(s.contains("if let anchor = pendingOlderAnchor, new.contentHeight != old.contentHeight"))
    }
}
