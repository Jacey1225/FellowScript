// VerseWalkthroughUITests.swift -- testing gate for task 20261228-verse-onboarding.
// Drives the verse steps on the running app (iPhone and iPad), with a screenshot
// of every cue open and closed. Uninstall the app before running the suite.

import XCTest

final class VerseWalkthroughUITests: XCTestCase {

    override func setUpWithError() throws { continueAfterFailure = false }

    private var isPad: Bool { UIDevice.current.userInterfaceIdiom == .pad }

    private let flags = ["UI-TESTING", "UI-TESTING-HIGHLIGHTS", "UI-TESTING-VERSE-SHEET"]
    /// Arguments override the saved values at load: no walkthrough left over.
    private let noSavedFlow = ["-onboarding.progress.v1", "x", "-onboarding.chattour.progress.v1", "x",
                               "-onboarding.versetour.progress.v1", "x"]
    private let existingUser = ["UI-TESTING-VERSE-TOUR", "-hasCompletedOnboarding", "YES",
                                "-verseTourOfferState.v1", "eligible"]

    // MARK: - Helpers

    private func shot(_ name: String) {
        RunLoop.current.run(until: Date().addingTimeInterval(1.0))
        let a = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        a.name = name; a.lifetime = .keepAlways; add(a)
    }

    @discardableResult
    private func tap(_ e: XCUIElement, timeout: TimeInterval = 10) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if e.exists && e.isHittable {
                RunLoop.current.run(until: Date().addingTimeInterval(0.4))
                if e.exists && e.isHittable { e.tap(); return true }
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        }
        return false
    }

    private func dismissAlerts(_ app: XCUIApplication) {
        let alert = XCUIApplication(bundleIdentifier: "com.apple.springboard").alerts.firstMatch
        if alert.exists { for l in ["Allow", "OK"] where alert.buttons[l].exists { alert.buttons[l].tap() } }
        if app.buttons["Not Now"].exists { app.buttons["Not Now"].tap() }
    }

    private func signInIfAsked(_ app: XCUIApplication) {
        let username = app.textFields["Username field"]
        if !username.waitForExistence(timeout: 4) {
            let signIn = app.buttons.matching(NSPredicate(format: "label CONTAINS[c] %@", "Sign In")).firstMatch
            if !signIn.waitForExistence(timeout: 3) { return }
            tap(signIn)
        }
        XCTAssertTrue(tap(username), app.debugDescription)
        username.typeText("jacob")
        let pw = app.secureTextFields["Password field"]
        XCTAssertTrue(tap(pw))
        pw.typeText("password")
        XCTAssertTrue(tap(app.buttons.matching(
            NSPredicate(format: "label CONTAINS[c] %@", "sign in button")).firstMatch))
        // "Save Password?" can arrive late.
        if app.buttons["Not Now"].waitForExistence(timeout: 6) { app.buttons["Not Now"].tap() }
    }

    private func openReader(_ app: XCUIApplication) {
        dismissAlerts(app)
        let pill = app.buttons["Navigate to book and chapter"]
        if !pill.waitForExistence(timeout: 5) { tap(app.buttons["Bible"].firstMatch, timeout: 20) }
        XCTAssertTrue(pill.waitForExistence(timeout: 10), "reader\n\(app.debugDescription)")
    }

    private func launch(_ args: [String]) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = args
        app.terminate(); app.launch()
        return app
    }

    private func launchExistingUser(_ extra: [String] = [], flags custom: [String]? = nil) -> XCUIApplication {
        let app = launch((custom ?? flags) + noSavedFlow + existingUser + extra)
        if app.buttons["Get Started"].waitForExistence(timeout: 4) {
            tap(app.buttons["Get Started"]); tap(app.buttons["Skip"])
        }
        signInIfAsked(app)
        openReader(app)
        return app
    }

    /// New user who skips the survey: the verse steps are the first part.
    private func launchNewUser(_ extra: [String] = []) -> XCUIApplication {
        let app = launch(flags + ["UI-TESTING-WALKTHROUGH", "-hasCompletedOnboarding", "NO", "-fs_user_id", ""] + extra)
        XCTAssertTrue(tap(app.buttons["Get Started"]))
        XCTAssertTrue(tap(app.buttons["Skip"]), app.debugDescription)
        signInIfAsked(app)
        XCTAssertTrue(app.buttons["Skip this step"].waitForExistence(timeout: 25), app.debugDescription)
        dismissAlerts(app)
        return app
    }

    private func card(_ app: XCUIApplication, _ text: String) -> XCUIElement {
        app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS[c] %@", text)).firstMatch
    }

    private func expect(_ app: XCUIApplication, _ text: String, _ why: String = "",
                        file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(card(app, text).waitForExistence(timeout: 8),
                      "expected '\(text)' \(why)\n\(app.debugDescription)", file: file, line: line)
    }

    private func row(_ app: XCUIApplication, _ verse: Int) -> XCUIElement {
        let q = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "Verse \(verse):"))
        XCTAssertTrue(q.firstMatch.waitForExistence(timeout: 10), "verse \(verse) row")
        var best = q.firstMatch
        for i in 0..<q.count where q.element(boundBy: i).frame.width > best.frame.width {
            best = q.element(boundBy: i)
        }
        return best
    }

    private func openSheet(_ app: XCUIApplication, _ verse: Int = 1) {
        for _ in 0..<3 where !row(app, verse).isHittable { app.swipeDown() }
        // The first line: at large text the middle of a verse is under the card.
        let target = row(app, verse)
        let dy = min(0.5, 30 / max(target.frame.height, 1))
        target.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: dy)).press(forDuration: 1.0)
        // Not a tile: at large text the grid starts below the fold.
        XCTAssertTrue(app.buttons["Close"].firstMatch.waitForExistence(timeout: 6),
                      "sheet for verse \(verse)\n\(app.debugDescription)")
        // Let the detent settle around the coach.
        RunLoop.current.run(until: Date().addingTimeInterval(1.0))
    }

    private func closeSheet(_ app: XCUIApplication) {
        XCTAssertTrue(tap(app.buttons["Close"].firstMatch), "Close\n\(app.debugDescription)")
        XCTAssertTrue(app.buttons["Copy"].waitForNonExistence(timeout: 5))
    }

    private let back = "Back to verse actions"

    // MARK: - Offer and the whole tour, open and closed

    func test_offer_fullTour_dismissAtEveryCue_thenNeverAgain() {
        let app = launchExistingUser()
        let showMe = app.buttons["verseTour.offer.start"]
        XCTAssertTrue(showMe.waitForExistence(timeout: 15), "offer\n\(app.debugDescription)")
        shot("t00-offer")
        XCTAssertTrue(tap(showMe))

        // 1 hold
        expect(app, "Touch and hold any verse")
        shot("t10-hold-closed")
        XCTAssertFalse(showMe.exists)
        openSheet(app)

        // 2 mark
        expect(app, "Mark what stands out")
        XCTAssertTrue(app.buttons["Close"].isHittable, "coach must not push Close away")
        shot("t20-mark-sheet")
        closeSheet(app)
        expect(app, "Hold a verse to open the menu", "closed mark card")
        shot("t21-mark-closed")
        openSheet(app)
        XCTAssertTrue(tap(app.buttons["Select Verses"]))
        expect(app, "Pick a color")
        for id in ["Yellow", "Red", "Green", "Blue", "Purple"] {
            XCTAssertTrue(app.buttons[id].isHittable, "coach must not cover \(id)")
        }
        shot("t22-mark-selection")
        XCTAssertTrue(tap(app.buttons["Cancel"].firstMatch))
        expect(app, "Hold a verse to open the menu", "after Cancel")
        openSheet(app)
        XCTAssertTrue(tap(app.buttons["Heart"]))

        // 3 page
        expect(app, "Open the menu again", "reaction advances to page")
        shot("t30-page-closed")
        openSheet(app)
        expect(app, "Look further")
        shot("t31-page-sheet")
        XCTAssertTrue(tap(app.buttons["Friends\u{2019} Highlights"]))
        expect(app, "Tap Back to return to the verse menu")
        XCTAssertTrue(app.buttons[back].isHittable)
        shot("t32-page-friends")
        closeSheet(app)
        expect(app, "Open the menu again", "X from a sub-page is not Back")
        openSheet(app)
        XCTAssertTrue(tap(app.buttons["Ask AI"]))
        expect(app, "No need to send a question")
        shot("t33-page-ask")
        XCTAssertTrue(tap(app.buttons[back]))

        // 4 more
        expect(app, "Also in this menu")
        XCTAssertTrue(app.buttons["Got it"].exists)
        XCTAssertFalse(app.buttons["Skip this step"].exists)
        shot("t40-more-sheet")
        closeSheet(app)
        expect(app, "Also in this menu", "closed")
        shot("t41-more-closed")
        openSheet(app)
        XCTAssertTrue(tap(app.buttons["Copy"]))
        expect(app, "Also in this menu", "Copy leaves the card")
        XCTAssertTrue(tap(app.buttons["Got it"]))
        XCTAssertTrue(card(app, "Also in this menu").waitForNonExistence(timeout: 5))
        XCTAssertFalse(card(app, "set up").exists, "no recap")
        shot("t50-done")

        // Relaunch on the persisted values (no override): never offered again.
        app.launchArguments = flags + ["UI-TESTING-VERSE-TOUR", "-hasCompletedOnboarding", "YES",
                                       "-onboarding.progress.v1", "x"]
        app.terminate(); app.launch()
        signInIfAsked(app)
        openReader(app)
        XCTAssertFalse(showMe.waitForExistence(timeout: 5), "offer must not come back")
        XCTAssertFalse(app.buttons["Skip this step"].exists)
    }

    func test_offer_notNow_staysGone() {
        let app = launchExistingUser()
        XCTAssertTrue(tap(app.buttons["verseTour.offer.dismiss"], timeout: 15))
        XCTAssertFalse(app.buttons["verseTour.offer.start"].exists)
        app.launchArguments = flags + ["UI-TESTING-VERSE-TOUR", "-hasCompletedOnboarding", "YES"] + noSavedFlow
        app.terminate(); app.launch()
        signInIfAsked(app)
        openReader(app)
        XCTAssertFalse(app.buttons["verseTour.offer.start"].waitForExistence(timeout: 5))
    }

    // MARK: - Flags off

    /// No reactions, no Ask AI, no passages: swatches and Friends only.
    func test_flagsOff_cardsOnlyNameWhatIsThere() {
        let app = launchExistingUser(flags: ["UI-TESTING", "UI-TESTING-HIGHLIGHTS", "UI-TESTING-PASSAGES-OFF"])
        XCTAssertTrue(tap(app.buttons["verseTour.offer.start"], timeout: 15))
        expect(app, "Touch and hold any verse")
        openSheet(app)
        expect(app, "Tap a color to highlight this verse")
        XCTAssertFalse(app.buttons["Select Verses"].exists)
        XCTAssertFalse(app.buttons["Ask AI"].exists)
        XCTAssertFalse(card(app, "emoji").exists)
        shot("f20-mark-flags-off")
        XCTAssertTrue(tap(app.buttons["Blue"]))
        expect(app, "Open the menu again")
        openSheet(app)
        expect(app, "See what friends highlighted here")
        XCTAssertFalse(card(app, "Ask AI").exists)
        shot("f31-page-friends-only")
        XCTAssertTrue(tap(app.buttons["Friends\u{2019} Highlights"]))
        XCTAssertTrue(tap(app.buttons[back]))
        expect(app, "Also in this menu")
        XCTAssertFalse(card(app, "beside the emojis").exists)
        shot("f40-more-flags-off")
        XCTAssertTrue(tap(app.buttons["Got it"]))
    }

    // MARK: - New user: skip, resume

    func test_newUser_skipOnHold_goesToMore_thenFriendsAndRecap() {
        let app = launchNewUser()
        expect(app, "Press and hold a verse")
        expect(app, "1 of 4")
        shot("n10-new-user-hold")
        XCTAssertTrue(tap(app.buttons["Skip this step"]))
        expect(app, "Also in this menu")
        shot("n40-new-user-more")
        XCTAssertTrue(tap(app.buttons["Got it"]))
        expect(app, "Part 2 of 2", "friends part follows")
        XCTAssertTrue(tap(app.buttons["Skip this step"]))
        expect(app, "set up")
        shot("n60-recap-all-skipped")
        XCTAssertTrue(tap(app.buttons["Continue"]))
    }

    /// Skip inside the sheet and on a sub-page; finishing the last card with the
    /// sheet still up must leave the friends step reachable.
    func test_newUser_skipInSheetAndSubPage_thenGotItInSheet_reachesFriends() {
        let app = launchNewUser()
        openSheet(app)
        expect(app, "Mark what stands out")
        XCTAssertTrue(tap(app.buttons["Skip this step"]))
        expect(app, "Look further", "skip on mark")
        XCTAssertTrue(tap(app.buttons["Ask AI"]))
        XCTAssertTrue(tap(app.buttons["Skip this step"]), app.debugDescription)
        XCTAssertTrue(app.buttons["Got it"].waitForExistence(timeout: 5), "skip on the sub-page")
        shot("n34-skipped-on-subpage")
        XCTAssertTrue(tap(app.buttons[back]))
        expect(app, "Also in this menu")
        XCTAssertTrue(tap(app.buttons["Got it"]))
        RunLoop.current.run(until: Date().addingTimeInterval(2.0))
        shot("n50-after-got-it-in-sheet")
        XCTAssertTrue(app.buttons["Copy"].waitForNonExistence(timeout: 5), "Got it closes the sheet")
        expect(app, "Part 2 of 2")
        let skip = app.buttons["Skip this step"]
        XCTAssertTrue(skip.isHittable, "friends card usable\n\(app.debugDescription)")
        shot("n51-friends-part")
        skip.tap()
        XCTAssertTrue(tap(app.buttons["Continue"]))
    }

    func test_newUser_killMidSteps_resumesOnSameCue() {
        let app = launchNewUser()
        openSheet(app)
        expect(app, "Mark what stands out")
        app.launchArguments = flags + ["UI-TESTING-WALKTHROUGH"]
        app.terminate(); app.launch()
        signInIfAsked(app)
        openReader(app)
        expect(app, "Hold a verse to open the menu", "same cue, closed")
        expect(app, "2 of 4")
        shot("n20-resumed")
        openSheet(app)
        XCTAssertTrue(tap(app.buttons["Skip this step"]))
        XCTAssertTrue(tap(app.buttons["Skip this step"]))
        XCTAssertTrue(tap(app.buttons["Got it"]))
        XCTAssertTrue(app.buttons["Copy"].waitForNonExistence(timeout: 5), "Got it closes the sheet")
        XCTAssertTrue(tap(app.buttons["Skip this step"]))
        XCTAssertTrue(tap(app.buttons["Continue"]))
    }

    // MARK: - Largest text

    func test_largestText_everyStepCanBeCompletedOrSkipped() {
        let app = launchExistingUser(["-UIPreferredContentSizeCategoryName",
                                      "UICTContentSizeCategoryAccessibilityXXXL"])
        XCTAssertTrue(app.buttons["verseTour.offer.start"].waitForExistence(timeout: 15))
        shot("x00-offer")
        XCTAssertTrue(tap(app.buttons["verseTour.offer.dismiss"]), "Not now reachable")
        app.launchArguments = flags + noSavedFlow + existingUser
            + ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"]
        app.terminate(); app.launch()
        signInIfAsked(app)
        openReader(app)
        XCTAssertTrue(tap(app.buttons["verseTour.offer.start"], timeout: 15), "Show me reachable")
        expect(app, "Touch and hold any verse")
        shot("x10-hold-closed")
        XCTAssertTrue(app.buttons["Skip this step"].isHittable)
        openSheet(app)
        expect(app, "Mark what stands out")
        shot("x20-mark-sheet")
        XCTAssertTrue(app.buttons["Close"].isHittable, "Close still on screen")
        let select = app.buttons["Select Verses"]
        for _ in 0..<5 where !select.isHittable { app.swipeUp() }
        XCTAssertTrue(tap(select), "Select Verses reachable by scrolling")
        expect(app, "Pick a color")
        shot("x22-mark-selection")
        XCTAssertTrue(app.buttons["Skip this step"].isHittable, "skip in selection bar")
        for id in ["Yellow", "Red", "Green", "Blue", "Purple"] {
            XCTAssertTrue(app.buttons[id].isHittable, "color \(id) on screen")
        }
        XCTAssertTrue(tap(app.buttons["Blue"]))
        expect(app, "Open the menu again")
        shot("x30-page-closed")
        openSheet(app)
        let ask = app.buttons["Ask AI"]
        for _ in 0..<6 where !ask.isHittable { app.swipeUp() }
        XCTAssertTrue(tap(ask), "Ask AI reachable")
        shot("x33-page-ask")
        XCTAssertTrue(app.buttons["Skip this step"].isHittable, "skip on the sub-page")
        XCTAssertTrue(tap(app.buttons[back]), "Back reachable")
        expect(app, "Also in this menu")
        shot("x40-more-sheet")
        let gotIt = app.buttons["Got it"]
        for _ in 0..<5 where !gotIt.isHittable { app.swipeDown() }
        XCTAssertTrue(tap(gotIt), "Got it reachable")
    }

    // MARK: - Follow-up 1: selection copy, Got it, compact offer

    /// Selecting verses on the page and last steps: the card names nothing that is
    /// off screen, its way back works, and Got it there clears the selection.
    func test_selectionBar_saysOnlyHowToGetBack_andGotItClearsIt() {
        let app = launchExistingUser()
        XCTAssertTrue(tap(app.buttons["verseTour.offer.start"], timeout: 15))
        openSheet(app)
        XCTAssertTrue(tap(app.buttons["Skip this step"]))
        expect(app, "Look further")
        XCTAssertTrue(tap(app.buttons["Select Verses"]))
        expect(app, "Back to the verse menu")
        expect(app, "Tap Cancel, then hold a verse")
        XCTAssertFalse(card(app, "Open Friends").exists, app.debugDescription)
        XCTAssertFalse(card(app, "or Ask AI").exists)
        XCTAssertTrue(app.buttons["Skip this step"].isHittable)
        shot("s30-page-selection")
        XCTAssertTrue(tap(app.buttons["Cancel"].firstMatch))
        expect(app, "Open the menu again", "Cancel returns to the step")
        openSheet(app)
        expect(app, "Look further")
        XCTAssertTrue(tap(app.buttons["Select Verses"]))
        XCTAssertTrue(tap(app.buttons["Skip this step"]), "skip from the selection bar")
        XCTAssertTrue(app.buttons["Got it"].waitForExistence(timeout: 5))
        expect(app, "Back to the verse menu", "last card while selecting")
        XCTAssertFalse(card(app, "Also in this menu").exists)
        shot("s40-more-selection")
        XCTAssertTrue(tap(app.buttons["Got it"]))
        XCTAssertTrue(app.buttons["Yellow"].waitForNonExistence(timeout: 5), "selection cleared")
        XCTAssertTrue(app.buttons["Got it"].waitForNonExistence(timeout: 5))
        XCTAssertFalse(card(app, "Back to the verse menu").exists)
    }

    /// The offer tour's end, with Got it tapped on a sub-page of the open sheet.
    func test_offerTourEnd_gotItOnSubPage_closesSheetAndLeavesReader() {
        let app = launchExistingUser()
        XCTAssertTrue(tap(app.buttons["verseTour.offer.start"], timeout: 15))
        openSheet(app)
        XCTAssertTrue(tap(app.buttons["Skip this step"]))
        XCTAssertTrue(tap(app.buttons["Skip this step"]))
        expect(app, "Also in this menu")
        XCTAssertTrue(tap(app.buttons["Friends\u{2019} Highlights"]))
        XCTAssertTrue(tap(app.buttons["Got it"]))
        XCTAssertTrue(app.buttons[back].waitForNonExistence(timeout: 5), "sheet closed")
        XCTAssertFalse(app.buttons["Copy"].exists)
        XCTAssertFalse(app.buttons["Skip this step"].exists)
        XCTAssertFalse(card(app, "set up").exists, "no recap")
        XCTAssertTrue(app.buttons["Navigate to book and chapter"].isHittable)
        shot("s50-offer-end")
    }

    /// "remember" has chapter cues after the verse steps: Got it in the sheet must
    /// leave the chapterMenu card and its target usable.
    func test_remember_gotItInSheet_leavesChapterMenuUsable() {
        // Build-168 save, old index 2: resumes on the first verse step.
        let json = #"{"mode":"firstRun","phase":"walking","picks":["remember"],"partIndex":0,"cueIndex":2,"completed":[],"skipped":[]}"#
        let plistData = "<" + Data(json.utf8).map { String(format: "%02x", $0) }.joined() + ">"
        let app = launch(flags + ["UI-TESTING-WALKTHROUGH", "-hasCompletedOnboarding", "YES",
                                  "-onboarding.progress.v1", plistData])
        signInIfAsked(app)
        openReader(app)
        expect(app, "Press and hold a verse")
        openSheet(app)
        XCTAssertTrue(tap(app.buttons["Skip this step"]))
        XCTAssertTrue(tap(app.buttons["Skip this step"]))
        XCTAssertTrue(tap(app.buttons["Got it"]))
        XCTAssertTrue(app.buttons["Copy"].waitForNonExistence(timeout: 5), "Got it closes the sheet")
        expect(app, "Find your way back")
        let pill = app.buttons["Navigate to book and chapter"]
        XCTAssertTrue(pill.isHittable, "chapter title usable\n\(app.debugDescription)")
        shot("s60-remember-chapter-menu")
        XCTAssertTrue(tap(pill))
        XCTAssertTrue(card(app, "Find your way back").waitForNonExistence(timeout: 8))
    }

    /// Full card at default size; title and buttons only, low on the screen, at
    /// accessibility sizes. VoiceOver keeps the body in the title's label.
    func test_offerCard_compactOnlyAtAccessibilitySizes() {
        let body = NSPredicate(format: "label BEGINSWITH %@", "Press and hold a verse to")
        for (size, compact) in [("UICTContentSizeCategoryL", false),
                                ("UICTContentSizeCategoryAccessibilityM", true),
                                ("UICTContentSizeCategoryAccessibilityXXXL", true)] {
            let app = launchExistingUser(["-UIPreferredContentSizeCategoryName", size])
            let showMe = app.buttons["verseTour.offer.start"]
            let notNow = app.buttons["verseTour.offer.dismiss"]
            XCTAssertTrue(showMe.waitForExistence(timeout: 15), size)
            let title = app.staticTexts.matching(
                NSPredicate(format: "label BEGINSWITH %@", "Verses have a new menu")).firstMatch
            XCTAssertTrue(title.exists, size)
            XCTAssertEqual(app.staticTexts.matching(body).count, compact ? 0 : 1, size)
            XCTAssertEqual(title.label.contains("It takes about a minute"), compact, "\(size): \(title.label)")
            for b in [showMe, notNow] {
                XCTAssertTrue(b.isHittable, "\(size) \(b)")
                XCTAssertGreaterThanOrEqual(b.frame.height, 43.5, size)
                XCTAssertGreaterThanOrEqual(b.frame.width, 43.5, size)
                XCTAssertTrue(app.windows.firstMatch.frame.contains(b.frame), "\(size) clipped")
            }
            let height = app.windows.firstMatch.frame.height
            let cardHeight = max(showMe.frame.maxY, notNow.frame.maxY) - title.frame.minY
            XCTAssertLessThan(cardHeight, height * 0.4, "\(size) card too tall")
            XCTAssertGreaterThan(title.frame.minY - row(app, 1).frame.minY, 44,
                                 "\(size): first verse hidden")
            shot("s70-offer-\(size)")
        }
    }

    // MARK: - iPad portrait drawer

    func test_iPadPortrait_unsavedNoteKeepsDrawer_andClosesAfterSave() throws {
        try XCTSkipUnless(isPad, "iPad drawer only")
        XCUIDevice.shared.orientation = .portrait
        let app = launchNewUser()
        openSheet(app)
        XCTAssertTrue(tap(app.buttons["Add to Note"]))
        XCTAssertTrue(app.buttons["Save note"].waitForExistence(timeout: 8))
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 8), app.debugDescription)
        app.typeText("unsaved draft")
        shot("d10-drawer-draft")
        XCTAssertTrue(tap(app.buttons["Skip this step"]), "skip mark with the drawer open")
        expect(app, "Save or close your note to reach the verse")
        XCTAssertTrue(app.buttons["Save note"].exists, "draft kept")
        XCTAssertEqual(app.alerts.count, 0, "no discard alert")
        shot("d20-drawer-held-open")
        XCTAssertTrue(tap(app.buttons["Save note"]))
        XCTAssertTrue(app.buttons["Notes tab"].waitForNonExistence(timeout: 8),
                      "drawer closes once saved\n\(app.debugDescription)")
        shot("d30-drawer-closed")
        openSheet(app)
        expect(app, "Look further")
        XCTAssertTrue(tap(app.buttons["Skip this step"]))
        XCTAssertTrue(tap(app.buttons["Got it"]))
        XCTAssertTrue(app.buttons["Copy"].waitForNonExistence(timeout: 5), "Got it closes the sheet")
        XCTAssertTrue(tap(app.buttons["Skip this step"]))
        XCTAssertTrue(tap(app.buttons["Continue"]))
    }
}
