// VerseAudienceTests.swift -- task 20261228-verse-onboarding.
// Who gets the verse steps: every new user, exactly once, whatever they pick.

import XCTest
@testable import FellowScript

@MainActor
final class VerseAudienceTests: XCTestCase {
    private var suiteName = ""
    private var defaults: UserDefaults!

    override func setUp() {
        super.setUp()
        suiteName = "VerseAudienceTests-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
        VerseTourSwitches.versesForAllNewUsers = true
    }

    override func tearDown() {
        VerseTourSwitches.versesForAllNewUsers = true
        defaults.removePersistentDomain(forName: suiteName)
        super.tearDown()
    }

    private func pickSets() -> [Set<OnboardingTopic>] {
        let topics = OnboardingTopic.allCases
        return (0..<(1 << topics.count)).map { mask in
            Set(topics.enumerated().filter { mask & (1 << $0.offset) != 0 }.map(\.element))
        }
    }

    func testEveryPickSetTeachesTheVerseStepsExactlyOnce() {
        for picks in pickSets() {
            let s = OnboardingFlowState(mode: .firstRun, picks: picks)
            let ids = s.parts.flatMap { s.cues(for: $0) }.map(\.id)
            XCTAssertEqual(ids.filter { $0 == VerseCueID.hold }.count, 1, "\(picks)")
            XCTAssertEqual(ids.filter { $0 == VerseCueID.more }.count, 1, "\(picks)")
            XCTAssertEqual(s.parts.contains(.verses), !picks.contains(.remember), "\(picks)")
            XCTAssertEqual(s.parts.last, .friend)
        }
    }

    func testSwitchOffKeepsTheSurveyGating() {
        VerseTourSwitches.versesForAllNewUsers = false
        XCTAssertEqual(OnboardingFlowState.plan(for: []), [.friend])
        XCTAssertEqual(OnboardingFlowState.plan(for: [.prayer]), [.prayer, .friend])
    }

    func testSkippingEveryVerseStepLeavesThePartSkipped() {
        var s = OnboardingFlowState(mode: .firstRun, picks: []); s.begin()
        XCTAssertEqual(s.skipCurrentPart(), .cueAdvanced)
        XCTAssertEqual(s.currentCue?.id, VerseCueID.more)
        XCTAssertEqual(s.apply(.verseExtrasSeen), .partCompleted)
        XCTAssertEqual(s.status(of: .verses), .skipped)
        XCTAssertEqual(s.currentPart, .friend)
    }

    func testOpeningTheMenuCountsAsDone() {
        var s = OnboardingFlowState(mode: .firstRun, picks: []); s.begin()
        s.apply(.verseSheetOpened)
        s.skipCurrentPart()                    // mark
        s.apply(.verseExtrasSeen)
        XCTAssertEqual(s.status(of: .verses), .done)
    }

    func testSurveySkipAndSkippingEverythingStillRecordsASkipper() {
        let tour = TourPromptStore(defaults: defaults, arguments: [])
        let e = OnboardingEngine(store: OnboardingProgressStore(defaults: defaults),
                                 tourPromptStore: tour, arguments: [])
        e.savePicks([]); e.startIfPending()
        XCTAssertEqual(e.currentCue?.id, VerseCueID.hold)
        e.skipPart()
        e.report(.verseExtrasSeen)
        e.skipPart()
        e.finishRecap()
        XCTAssertEqual(tour.outcome, .skipped)
    }

    // MARK: Saved by build 168 without "remember"

    private func legacy(_ s: OnboardingFlowState) throws -> OnboardingFlowState {
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(s)) as? [String: Any])
        json.removeValue(forKey: "cueLayout")
        defaults.set(try JSONSerialization.data(withJSONObject: json), forKey: OnboardingProgressStore.key)
        return try XCTUnwrap(OnboardingProgressStore(defaults: defaults).load())
    }

    func testLegacyStateOnFriendsSeesTheVerseStepsFirst() throws {
        var s = OnboardingFlowState(mode: .firstRun, picks: [.prayer]); s.begin()
        s.partIndex = 1; s.cueIndex = 1        // old plan: [prayer, friend]
        let back = try legacy(s)
        XCTAssertEqual(back.currentCue?.id, VerseCueID.hold)
        XCTAssertEqual(back.parts, [.prayer, .verses, .friend])
    }

    func testLegacyRecapStaysOnTheRecap() throws {
        var s = OnboardingFlowState(mode: .firstRun, picks: [.prayer]); s.begin()
        s.partIndex = 2; s.phase = .recap
        let back = try legacy(s)
        XCTAssertEqual(back.phase, .recap)
        XCTAssertEqual(back.partIndex, back.parts.count)
    }

    func testLegacyStateBeforeFriendsIsUntouched() throws {
        var s = OnboardingFlowState(mode: .firstRun, picks: [.prayer]); s.begin()
        s.cueIndex = 1
        let back = try legacy(s)
        XCTAssertEqual(back.currentCue?.id, "prayer.toggle")
    }
}
