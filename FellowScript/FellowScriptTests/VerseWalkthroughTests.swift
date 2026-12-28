// VerseWalkthroughTests.swift -- testing gate for task 20261228-verse-onboarding.
// Flag variants, step-wise skip, real-success events, build-168 resume and the
// one-time offer. Bug class guarded: a card naming a hidden control, a step
// advancing without a real write, a skip dropping the chapter cues, an old save
// landing on the wrong cue, the offer showing twice or to a new install.

import Combine
import XCTest
@testable import FellowScript

private func allOptions() -> [VerseTourOptions] {
    (0..<32).map { m in
        VerseTourOptions(reactions: m & 1 != 0, passages: m & 2 != 0, friends: m & 4 != 0,
                         askAi: m & 8 != 0, sharing: m & 16 != 0)
    }
}

private let everything = VerseTourOptions(reactions: true, passages: true, friends: true,
                                          askAi: true, sharing: true)

// MARK: - Cues and copy per flag

final class VerseCueFlagTests: XCTestCase {

    func testNoCardNamesOrRingsAHiddenControlInAnyFlagCombination() {
        for o in allOptions() {
            let cues = OnboardingCue.verseCues(options: o)
            XCTAssertEqual(cues.contains { $0.id == VerseCueID.page }, o.friends || o.askAi, "\(o)")
            for cue in cues {
                for p in [VersePresentation.closed, .sheet, .friendsPage, .askPage, .selection] {
                    for inPassage in [false, true] {
                        let c = OnboardingCue.verseContent(cue.id, options: o, presentation: p, inPassage: inPassage)
                        let text = [c.title, c.body, c.hint ?? ""].joined(separator: " ")
                        let where_ = "\(cue.id) \(p) \(o): \(text)"
                        XCTAssertFalse(c.title.isEmpty, where_)
                        if !o.reactions {
                            XCTAssertFalse(text.localizedCaseInsensitiveContains("emoji"), where_)
                            XCTAssertFalse(text.contains("React"), where_)
                            XCTAssertFalse(c.rings.contains(.emojiRow), where_)
                        }
                        if !o.passages {
                            XCTAssertFalse(text.contains("Select Verses"), where_)
                            XCTAssertFalse(text.contains("Adjust Passage"), where_)
                            XCTAssertFalse(c.rings.contains(.selectRow), where_)
                        } else {
                            XCTAssertFalse(c.rings.contains(.swatches), where_)
                        }
                        if !o.friends {
                            XCTAssertFalse(text.contains("Friends"), where_)
                            XCTAssertFalse(text.contains("friends"), where_)
                            XCTAssertFalse(c.rings.contains(.friendsTile), where_)
                        }
                        if !o.askAi {
                            XCTAssertFalse(text.contains("Ask AI"), where_)
                            // `.askPage` cannot be up with Ask AI off.
                            if p != .askPage { XCTAssertFalse(text.contains("question"), where_) }
                            XCTAssertFalse(c.rings.contains(.askTile), where_)
                        }
                        if !o.sharing { XCTAssertFalse(text.contains("Send in Chat"), where_) }
                        if p == .closed { XCTAssertTrue(c.rings.isEmpty, where_) }
                    }
                }
            }
        }
    }

    func testOnlyTheLastCardHasAButtonAndItNamesEveryOtherAction() {
        let cues = OnboardingCue.verseCues(options: everything)
        XCTAssertEqual(cues.map(\.id), [VerseCueID.hold, VerseCueID.mark, VerseCueID.page, VerseCueID.more])
        XCTAssertEqual(cues.map(\.actionTitle), [nil, nil, nil, "Got it"])
        let more = OnboardingCue.verseContent(VerseCueID.more, options: everything, presentation: .sheet).body
        for word in ["Add to Note", "Copy", "Share", "Send in Chat", "+"] { XCTAssertTrue(more.contains(word), word) }
    }

    func testSelectingSaysOnlyHowToGetBackExceptOnTheColorStep() {
        for o in allOptions() {
            for cue in OnboardingCue.verseCues(options: o) {
                let c = OnboardingCue.verseContent(cue.id, options: o, presentation: .selection)
                XCTAssertTrue(c.rings.isEmpty)
                if cue.id == VerseCueID.mark {
                    XCTAssertEqual(c.title, "Pick a color")
                } else {
                    XCTAssertEqual(c, VerseCoachContent(title: "Back to the verse menu", body: "",
                                                        hint: "Tap Cancel, then hold a verse"), "\(cue.id) \(o)")
                }
            }
        }
    }

    func testAPassageVerseSaysAdjustPassage() {
        let c = OnboardingCue.verseContent(VerseCueID.mark, options: everything, presentation: .sheet, inPassage: true)
        XCTAssertEqual(c.hint, "Tap an emoji or Adjust Passage")
    }

    func testOptionsDecodeMissingKeysAsOffAndAndNeverWidens() throws {
        let o = try JSONDecoder().decode(VerseTourOptions.self, from: Data(#"{"friends":true}"#.utf8))
        XCTAssertEqual(o, VerseTourOptions(friends: true))
        XCTAssertEqual(o.and(everything), o)
        XCTAssertEqual(everything.and(.none), .none)
    }
}

// MARK: - Step-wise skip and state

final class VerseSkipTests: XCTestCase {

    private func remember(_ o: VerseTourOptions, at id: String) -> OnboardingFlowState {
        var s = OnboardingFlowState(mode: .firstRun, picks: [.remember])
        s.verseOptions = o
        s.begin()
        s.cueIndex = s.cues(for: .remember).firstIndex { $0.id == id }!
        return s
    }

    func testEverySkipLandsOnTheDesignedCueAndKeepsTheChapterCues() {
        for o in [everything, .none] {
            let afterMark = o.hasSubPage ? VerseCueID.page : VerseCueID.more
            var table = [VerseCueID.hold: VerseCueID.more, VerseCueID.mark: afterMark,
                         VerseCueID.more: "remember.chapterMenu"]
            if o.hasSubPage { table[VerseCueID.page] = VerseCueID.more }
            for (from, to) in table {
                var s = remember(o, at: from)
                s.skipCurrentPart()
                XCTAssertEqual(s.currentCue?.id, to, "skip on \(from), \(o)")
                XCTAssertTrue(s.skipped.isEmpty)
                XCTAssertEqual(s.currentPart, .remember)
            }
        }
    }

    func testRememberHasEightCuesSevenWithoutASubPage() {
        XCTAssertEqual(OnboardingCue.rememberCues(options: everything).count, 8)
        XCTAssertEqual(OnboardingCue.rememberCues(options: .none).count, 7)
    }

    func testSkipOnTheNoteCuesStillDropsTheWholePart() {
        var s = remember(everything, at: "remember.note")
        s.skipCurrentPart()
        XCTAssertEqual(s.status(of: .remember), .skipped)
        XCTAssertEqual(s.currentPart, .friend)
    }

    func testCapturingOptionsKeepsTheCurrentCueById() {
        var s = remember(.none, at: "remember.navigate")
        s.verseOptions = nil
        s.setVerseOptions(everything)
        XCTAssertEqual(s.currentCue?.id, "remember.navigate")
    }

    func testVerseStateRoundTripsAndValidates() throws {
        for id in [VerseCueID.hold, VerseCueID.mark, VerseCueID.page, VerseCueID.more] {
            let s = remember(everything, at: id)
            let back = try JSONDecoder().decode(OnboardingFlowState.self, from: JSONEncoder().encode(s))
            XCTAssertEqual(back.validated()?.currentCue?.id, id)
        }
    }
}

// MARK: - Resume from build 168

@MainActor
final class VerseLegacyResumeTests: XCTestCase {
    private var suite = ""
    private var defaults: UserDefaults!

    override func setUp() {
        super.setUp()
        suite = "VerseLegacyResumeTests-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)
    }
    override func tearDown() { defaults.removePersistentDomain(forName: suite); super.tearDown() }

    /// The exact keys build 168 wrote: no cueLayout, verseOptions or verseActed.
    private func seed(mode: String, cueIndex: Int) {
        let json = #"{"mode":"\#(mode)","phase":"walking","picks":["remember"],"partIndex":0,"cueIndex":\#(cueIndex),"completed":[],"skipped":[]}"#
        defaults.set(Data(json.utf8), forKey: OnboardingProgressStore.key)
    }

    func testEveryOldRememberIndexResumesOnAVisibleCue() {
        let expected = ["remember.notes", "remember.note", VerseCueID.hold,
                        "remember.chapterMenu", "remember.navigate"]
        for mode in ["firstRun", "replay"] {
            for o in [everything, .none] {
                for (i, id) in expected.enumerated() {
                    seed(mode: mode, cueIndex: i)
                    let engine = OnboardingEngine(store: OnboardingProgressStore(defaults: defaults), arguments: [])
                    XCTAssertEqual(engine.currentCue?.id, id, "old \(i) before capabilities")
                    engine.updateLiveVerseOptions(o)
                    XCTAssertEqual(engine.currentCue?.id, id, "old \(i) after capabilities \(o)")
                    // And it survives the next launch.
                    let again = OnboardingEngine(store: OnboardingProgressStore(defaults: defaults), arguments: [])
                    XCTAssertEqual(again.currentCue?.id, id, "old \(i) relaunched")
                    XCTAssertEqual(again.state?.cueLayout, 2)
                }
            }
        }
    }

    func testAnOldIndexOutOfRangeDoesNotCrash() {
        seed(mode: "firstRun", cueIndex: 99)
        XCTAssertNil(OnboardingProgressStore(defaults: defaults).load())
    }
}

// MARK: - Engine events, live flags and the offer's tour

@MainActor
final class VerseEngineTests: XCTestCase {
    private var suite = ""
    private var defaults: UserDefaults!

    override func setUp() {
        super.setUp()
        suite = "VerseEngineTests-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)
    }
    override func tearDown() { defaults.removePersistentDomain(forName: suite); super.tearDown() }

    private func engine() -> OnboardingEngine {
        OnboardingEngine(store: OnboardingProgressStore(defaults: defaults),
                         tourPromptStore: TourPromptStore(defaults: defaults, arguments: []),
                         chatTourStore: ChatTourStore(defaults: defaults),
                         arguments: [])
    }

    func testOpeningTheMenuAndBackCountOnlyOnTheirOwnStep() {
        let e = engine()
        e.startReplay(picks: [.remember])
        e.updateLiveVerseOptions(everything)
        e.report(.verseSheetOpened)
        e.report(.verseSubPageReturned)
        XCTAssertEqual(e.currentCue?.id, "remember.notes", "must not jump over the note steps")
        e.report(.noteEditorOpened); e.report(.noteSaved)
        XCTAssertEqual(e.currentCue?.id, VerseCueID.hold)
        e.report(.verseSubPageReturned)
        XCTAssertEqual(e.currentCue?.id, VerseCueID.hold)
        e.report(.verseSheetOpened)
        XCTAssertEqual(e.currentCue?.id, VerseCueID.mark)
        e.report(.verseSubPageReturned)
        XCTAssertEqual(e.currentCue?.id, VerseCueID.mark, "Back does not count on the mark step")
        e.report(.highlightSaved)
        XCTAssertEqual(e.currentCue?.id, VerseCueID.page)
        e.report(.verseSheetOpened)
        XCTAssertEqual(e.currentCue?.id, VerseCueID.page)
        e.report(.verseSubPageReturned)
        XCTAssertEqual(e.currentCue?.id, VerseCueID.more)
        e.report(.verseExtrasSeen)
        XCTAssertEqual(e.currentCue?.id, "remember.chapterMenu")
    }

    /// The menu is told to close after the step has moved on, in every mode.
    func testGotItAdvancesThenClosesTheMenu() {
        for start in ["replay", "tour"] {
            defaults.removePersistentDomain(forName: suite)
            let e = engine()
            if start == "replay" { e.startReplay(picks: [.remember]) } else { e.startVerseTour() }
            e.updateLiveVerseOptions(everything)
            if start == "replay" { e.report(.noteEditorOpened); e.report(.noteSaved) }
            e.report(.verseSheetOpened); e.report(.highlightSaved); e.report(.verseSubPageReturned)
            XCTAssertEqual(e.currentCue?.id, VerseCueID.more, start)
            var seen: [String?] = []
            let sub = e.verseMenuClose.sink { seen.append(e.currentCue?.id) }
            e.finishVerseExtras()
            XCTAssertEqual(seen, [start == "replay" ? "remember.chapterMenu" : nil], start)
            sub.cancel()
        }
    }

    func testNothingElseClosesTheMenu() {
        let e = engine()
        var count = 0
        let sub = e.verseMenuClose.sink { count += 1 }
        defer { sub.cancel() }
        e.startReplay(picks: [])
        e.updateLiveVerseOptions(everything)
        e.report(.verseSheetOpened); e.skipPart(); e.skipPart()
        e.report(.verseExtrasSeen)
        XCTAssertEqual(count, 0)
    }

    func testFailureKeepsTheStepAndSuccessClearsTheMessage() {
        let e = engine()
        e.startReplay(picks: [])
        e.report(.verseSheetOpened)
        e.reportFailure(.highlightSaved, message: "nope")
        XCTAssertEqual(e.currentCue?.id, VerseCueID.mark)
        XCTAssertEqual(e.errorMessage, "nope")
        e.report(.highlightSaved)
        XCTAssertNil(e.errorMessage)
    }

    func testAFlagTurningOffAfterTheStartNeverLeavesADeadStep() {
        let e = engine()
        e.startReplay(picks: [])
        e.updateLiveVerseOptions(everything)
        e.report(.verseSheetOpened); e.report(.highlightSaved)
        XCTAssertEqual(e.currentCue?.id, VerseCueID.page)
        e.updateLiveVerseOptions(VerseTourOptions(reactions: true, passages: true))
        XCTAssertEqual(e.currentCue?.id, VerseCueID.more)
        XCTAssertFalse(e.closedVerseContent!.body.contains("Send in Chat"), "live sharing off")
    }

    func testAFreeUserIsNeverGatedOnAVerseStep() {
        let e = engine()
        e.startReplay(picks: [])   // no subscription check configured: paid parts fail closed
        XCTAssertEqual(e.gate, .open)
        e.report(.verseSheetOpened); e.report(.highlightSaved)
        XCTAssertEqual(e.gate, .open)
    }

    func testDrawerHintReplacesTheReaderHintOnly() {
        let e = engine()
        e.startReplay(picks: [])
        e.drawerBlocksVerse = true
        XCTAssertEqual(e.closedVerseContent?.hint, "Save or close your note to reach the verse")
        XCTAssertEqual(e.verseContent(at: .sheet)?.hint, "Touch and hold any verse")
    }

    func testVerseTourResumesAfterAKillAndEndsWithNoRecapOrPromptKeys() {
        let offer = VerseTourOfferStore(defaults: defaults, arguments: [])
        let e = engine()
        e.startVerseTour()
        e.updateLiveVerseOptions(everything)
        XCTAssertEqual(offer.state, .started)
        e.report(.verseSheetOpened)

        let resumed = engine()
        XCTAssertEqual(resumed.currentCue?.id, VerseCueID.mark)
        XCTAssertEqual(resumed.state?.mode, .verseTour)
        XCTAssertFalse(resumed.blocksPostTourPrompts)
        resumed.skipPart(); resumed.skipPart()
        XCTAssertEqual(resumed.currentCue?.id, VerseCueID.more)
        resumed.report(.verseExtrasSeen)
        XCTAssertNil(resumed.state, "no recap")
        XCTAssertEqual(offer.state, .completed)
        XCTAssertNil(defaults.data(forKey: OnboardingProgressStore.verseTourKey))
        XCTAssertNil(TourPromptStore(defaults: defaults, arguments: []).outcome)
        XCTAssertNil(engine().state)
    }

    func testSkippingEverythingInTheVerseTourStillEndsIt() {
        let e = engine()
        e.startVerseTour()
        e.skipPart()
        e.report(e.currentCue!.advancesOn)
        XCTAssertNil(e.state)
    }

    // MARK: Real writes

    private func clearShared() {
        let e = OnboardingEngine.shared
        e.endChatTour()
        for _ in 0..<20 where e.state != nil {
            if e.isRecap { e.finishRecap() } else { e.skipPart() }
            if e.currentCue?.id == VerseCueID.more { e.report(.verseExtrasSeen) }
        }
    }

    private func settle() async { try? await Task.sleep(nanoseconds: 300_000_000) }

    func testMarkStepAdvancesOnlyOnAWriteTheServerAccepted() async throws {
        clearShared()
        defer { clearShared() }
        let shared = OnboardingEngine.shared
        try XCTSkipIf(shared.state != nil, "shared engine busy")
        shared.startReplay(picks: [])
        shared.report(.verseSheetOpened)
        XCTAssertEqual(shared.currentCue?.id, VerseCueID.mark)

        let vm = BibleViewModel()
        // Throwing service: the swatch write is rejected.
        let rejecting = ThrowingTestDataService()
        rejecting.saveHighlightError = AppError.networkError("rejected")
        vm.service = rejecting
        vm.persistHighlight(verse: 1, color: "#FFD60A", userId: "u")
        await settle()
        XCTAssertEqual(shared.currentCue?.id, VerseCueID.mark, "a failed write must not advance")
        XCTAssertNotNil(shared.errorMessage)

        // Mock without UI-TESTING-HIGHLIGHTS rejects reactions.
        vm.service = MockDataService.shared
        vm.persistReaction(verse: 2, emoji: "\u{1F525}", userId: "u")
        await settle()
        XCTAssertEqual(shared.currentCue?.id, VerseCueID.mark)
        XCTAssertEqual(shared.errorMessage, "We couldn't save that reaction. Try again.")

        vm.persistHighlight(verse: 3, color: "#FFD60A", userId: "u")
        await settle()
        XCTAssertNotEqual(shared.currentCue?.id, VerseCueID.mark, "an accepted write advances")
        XCTAssertNil(shared.errorMessage)
    }
}

// MARK: - The one-time offer

@MainActor
final class VerseOfferStoreTests: XCTestCase {
    private var suite = ""
    private var defaults: UserDefaults!

    override func setUp() {
        super.setUp()
        suite = "VerseOfferStoreTests-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)
        VerseTourSwitches.existingUserVerseOffer = true
    }
    override func tearDown() {
        VerseTourSwitches.existingUserVerseOffer = true
        defaults.removePersistentDomain(forName: suite)
        super.tearDown()
    }

    private var store: VerseTourOfferStore { VerseTourOfferStore(defaults: defaults, arguments: []) }

    func testANewInstallIsNeverOfferedEvenAfterItFinishesOnboarding() {
        store.decideIfNeeded()
        defaults.set(true, forKey: "hasCompletedOnboarding")
        store.decideIfNeeded()
        XCTAssertEqual(store.state, .notEligible)
        XCTAssertFalse(store.isEligible)
    }

    func testAnExistingUserIsEligibleOnceAndShownCounts() {
        defaults.set(true, forKey: "hasCompletedOnboarding")
        store.decideIfNeeded()
        XCTAssertTrue(store.isEligible)
        store.recordShown()
        XCTAssertFalse(store.isEligible, "a relaunch must not bring it back")
    }

    func testUnknownValueSwitchAndUITestingAllFailClosed() {
        defaults.set("banana", forKey: VerseTourOfferStore.stateKey)
        XCTAssertEqual(store.state, .dismissed)
        defaults.set("eligible", forKey: VerseTourOfferStore.stateKey)
        XCTAssertFalse(VerseTourOfferStore(defaults: defaults, arguments: ["UI-TESTING"]).isEligible)
        XCTAssertTrue(VerseTourOfferStore(defaults: defaults,
                                          arguments: ["UI-TESTING", "UI-TESTING-VERSE-TOUR"]).isEligible)
        VerseTourSwitches.existingUserVerseOffer = false
        XCTAssertFalse(store.isEligible)
    }

    func testStartingTheStepsAnyOtherWayResolvesTheOffer() {
        defaults.set(true, forKey: "hasCompletedOnboarding")
        store.decideIfNeeded()
        let e = OnboardingEngine(store: OnboardingProgressStore(defaults: defaults), arguments: [])
        e.startReplay(picks: [])
        XCTAssertEqual(store.state, .started)
        XCTAssertFalse(store.isEligible)
    }
}
