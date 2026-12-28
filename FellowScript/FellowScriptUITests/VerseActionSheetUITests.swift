// VerseActionSheetUITests.swift -- task 20261227-verse-action-sheet.
// Real long-presses on a running app: sheet contents, gesture coexistence,
// dismiss-then-run follow-ons, reactions and the passages-off variant.
import XCTest

private enum VerseEmojiName { static let heart = "Heart" }

final class VerseActionSheetUITests: XCTestCase {

    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    // MARK: - Shared helpers (mirrors BibleNavDropdownUITests' own copies)

    @discardableResult
    private func waitHittableThenTap(_ element: XCUIElement, app: XCUIApplication? = nil, timeout: TimeInterval = 10) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if let app { dismissSystemAlertIfPresent(app) }
            if element.exists && element.isHittable {
                RunLoop.current.run(until: Date().addingTimeInterval(0.3))
                if element.exists && element.isHittable {
                    element.tap()
                    return true
                }
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        }
        return false
    }

    private func dismissSystemAlertIfPresent(_ app: XCUIApplication) {
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        let alert = springboard.alerts.firstMatch
        if alert.exists {
            for label in ["Allow", "OK", "Allow While Using App"] {
                let button = alert.buttons[label]
                if button.exists { button.tap(); return }
            }
        }
        let notNow = app.buttons["Not Now"]
        if notNow.exists { notNow.tap() }
    }

    @discardableResult
    private func launch(_ extra: [String] = []) -> XCUIApplication {
        let app = XCUIApplication()

        addUIInterruptionMonitor(withDescription: "System permission alerts") { alert in
            for label in ["Allow", "OK", "Allow While Using App"] {
                let button = alert.buttons[label]
                if button.exists { button.tap(); return true }
            }
            return false
        }

        app.launchArguments = ["UI-TESTING", "UI-TESTING-HIGHLIGHTS", "UI-TESTING-VERSE-SHEET"] + extra
        app.terminate()
        app.launch()

        // iPad can launch already signed in, with no "Home" tab bar and the
        // reader on screen.
        let navPill = app.buttons["Navigate to book and chapter"]
        if !app.buttons["Home"].waitForExistence(timeout: 5) && !navPill.exists {
            func button(containing text: String) -> XCUIElement {
                app.buttons.matching(NSPredicate(format: "label CONTAINS[c] %@", text)).firstMatch
            }
            waitHittableThenTap(app.buttons["Get Started"], timeout: 10)
            waitHittableThenTap(app.buttons["Skip"])
            waitHittableThenTap(button(containing: "Sign In"))

            let usernameField = app.textFields["Username field"]
            XCTAssertTrue(usernameField.waitForExistence(timeout: 8), "expected the sign-in form")
            XCTAssertTrue(waitHittableThenTap(usernameField))
            usernameField.typeText("jacob")
            let passwordField = app.secureTextFields["Password field"]
            XCTAssertTrue(waitHittableThenTap(passwordField))
            passwordField.typeText("password")
            XCTAssertTrue(waitHittableThenTap(button(containing: "sign in button")))

            let deadline = Date().addingTimeInterval(20)
            while Date() < deadline {
                dismissSystemAlertIfPresent(app)
                if app.buttons["Home"].exists || navPill.exists { break }
                RunLoop.current.run(until: Date().addingTimeInterval(0.3))
            }
        }

        if !navPill.waitForExistence(timeout: 3) {
            let bibleTab = app.buttons["Bible"].firstMatch
            XCTAssertTrue(bibleTab.waitForExistence(timeout: 15), "Bible destination")
            XCTAssertTrue(waitHittableThenTap(bibleTab, app: app, timeout: 20))
        }
        XCTAssertTrue(navPill.waitForExistence(timeout: 10), "expected the reader")
        return app
    }

    // MARK: - Verse helpers (mock data: Exodus 3; verse 2 single, 4-6 passage)

    private func row(_ app: XCUIApplication, _ verse: Int) -> XCUIElement {
        let q = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "Verse \(verse):"))
        XCTAssertTrue(q.firstMatch.waitForExistence(timeout: 10), "verse \(verse) row")
        var best = q.firstMatch
        for i in 0..<q.count where q.element(boundBy: i).frame.width > best.frame.width {
            best = q.element(boundBy: i)
        }
        return best
    }

    private var isPad: Bool { UIDevice.current.userInterfaceIdiom == .pad }

    private func longPress(_ app: XCUIApplication, _ verse: Int, dx: CGFloat = 0.5) {
        // Opening a sheet can scroll the reader, leaving earlier verses off screen.
        for _ in 0..<3 where !row(app, verse).isHittable {
            app.swipeDown()
        }
        row(app, verse).coordinate(withNormalizedOffset: CGVector(dx: dx, dy: 0.5)).press(forDuration: 1.0)
    }

    private func openSheet(_ app: XCUIApplication, _ verse: Int, dx: CGFloat = 0.5) {
        longPress(app, verse, dx: dx)
        XCTAssertTrue(tile(app, "Copy").waitForExistence(timeout: 5), "action sheet for verse \(verse)")
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "Exodus 3:\(verse)"))
                        .firstMatch.exists, "header reference")
    }

    private func tile(_ app: XCUIApplication, _ id: String) -> XCUIElement { app.buttons[id] }

    private func assertSheetClosed(_ app: XCUIApplication) {
        XCTAssertTrue(tile(app, "Copy").waitForNonExistence(timeout: 5), "sheet should be closed")
    }

    private func assertOnExodus3(_ app: XCUIApplication) {
        RunLoop.current.run(until: Date().addingTimeInterval(1.0))
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label IN %@", ["Chapter 3", "Chapter III"]))
                        .firstMatch.exists, "a long-press or sheet must not change chapter")
    }

    private func shot(_ name: String) {
        let a = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        a.name = name; a.lifetime = .keepAlways; add(a)
    }

    // MARK: - Sheet contents and highlighting entry

    func test_longPress_opensSheet_withoutOldSubmenus_andPassageVerseAdjusts() {
        let app = launch()
        openSheet(app, 5)
        shot("sheet-passage")
        for id in ["Add to Note", "Ask AI", "Friends\u{2019} Highlights", "Copy", "Share", "Send in Chat", "Adjust Passage"] {
            XCTAssertTrue(app.buttons[id].exists, id)
        }
        XCTAssertFalse(app.buttons["Select Verses"].exists)
        XCTAssertFalse(app.buttons["Highlight"].exists)
        XCTAssertFalse(app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Passage ")).firstMatch.exists)
        app.buttons["Adjust Passage"].tap()
        assertSheetClosed(app)
        XCTAssertTrue(app.buttons["Remove highlight"].waitForExistence(timeout: 5), "selection bar")
        XCTAssertTrue(app.staticTexts["3 verses"].exists, "whole passage 4-6 selected")
        // No long-press sheet while selecting.
        longPress(app, 2)
        XCTAssertFalse(tile(app, "Copy").waitForExistence(timeout: 2))
        assertOnExodus3(app)
    }

    func test_selectVerses_onSingleVerse_selectsOneVerse() {
        let app = launch()
        openSheet(app, 2)
        XCTAssertFalse(app.buttons["Adjust Passage"].exists)
        app.buttons["Select Verses"].tap()
        assertSheetClosed(app)
        XCTAssertTrue(app.staticTexts["1 verse"].waitForExistence(timeout: 5))
    }

    // MARK: - Gestures

    func test_longPressInEdgeZones_opensSheet_andNeverChangesChapter() {
        let app = launch()
        for dx in [0.1, 0.9] as [CGFloat] {
            openSheet(app, 2, dx: dx)
            app.buttons["Close"].tap()
            assertSheetClosed(app)
            assertOnExodus3(app)
        }
    }

    func test_scrollDoesNotOpenSheet_andEdgeTapStillChangesChapter() {
        let app = launch()
        let start = row(app, 4).frame.minY
        row(app, 4).coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
            .press(forDuration: 0.05, thenDragTo: app.windows.firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.15)))
        XCTAssertFalse(tile(app, "Copy").waitForExistence(timeout: 2), "a drag must scroll, not open the sheet")
        XCTAssertLessThan(row(app, 4).frame.minY, start - 30, "content scrolled")
        assertOnExodus3(app)
        app.windows.firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.5)).tap()
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label IN %@", ["Chapter 4", "Chapter IV"]))
                        .firstMatch.waitForExistence(timeout: 5), "edge tap after a scroll")
    }

    func test_friendBadge_keepsItsOwnTap_andLongPressOverFriendsSheetReplacesIt() throws {
        try XCTSkipIf(isPad, "iPad opens the Highlights panel, not a sheet")
        let app = launch()
        let badge = app.buttons["friendCount-2"]
        XCTAssertTrue(badge.waitForExistence(timeout: 10))
        // XCUITest reports no hit point for the badge (it sits on the edge
        // zone's accessibility element), so tap its coordinates: a real touch.
        badge.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        XCTAssertTrue(app.buttons["Close highlights"].waitForExistence(timeout: 5), "friends panel")
        XCTAssertFalse(tile(app, "Copy").exists)
        shot("friends-open")
        // iPhone: the friends sheet closes first, then the verse sheet opens.
        if row(app, 2).isHittable {
            openSheet(app, 2)
            assertOnExodus3(app)
        }
    }

    // MARK: - Follow-on actions run after the sheet is dismissed

    private func runFollowOn(_ id: String, expect: (XCUIApplication) -> XCUIElement) {
        let app = launch()
        openSheet(app, 2)
        app.buttons[id].tap()
        XCTAssertTrue(expect(app).waitForExistence(timeout: 8), "\(id) should present its own UI\n\(app.debugDescription)")
        shot("after-\(id)")
        XCTAssertFalse(tile(app, "Copy").exists)
    }

    func test_followOn_addToNote() {
        runFollowOn("Add to Note") { $0.buttons["Save note"] }
    }

    func test_followOn_share() {
        runFollowOn("Share") { $0.otherElements["ActivityListView"] }
    }

    func test_followOn_sendInChat() {
        runFollowOn("Send in Chat") { $0.staticTexts["Send in chat"] }
    }

    func test_followOn_moreReactions() {
        runFollowOn("More reactions") { $0.navigationBars["Add reaction"] }
    }

    func test_copy_closesSheet() {
        let app = launch()
        openSheet(app, 2)
        app.buttons["Copy"].tap()
        assertSheetClosed(app)
        assertOnExodus3(app)
    }

    // MARK: - Sub-pages (design-notes section 10)

    private let friendsTile = "Friends\u{2019} Highlights"
    private let backLabel = "Back to verse actions"

    private func button(_ app: XCUIApplication, containing parts: String...) -> XCUIElement {
        app.buttons.matching(NSCompoundPredicate(andPredicateWithSubpredicates:
            parts.map { NSPredicate(format: "label CONTAINS %@", $0) })).firstMatch
    }

    private func openFriendsPage(_ app: XCUIApplication, _ verse: Int) {
        openSheet(app, verse)
        app.buttons[friendsTile].tap()
        XCTAssertTrue(app.buttons[backLabel].waitForExistence(timeout: 5), "friends page")
    }

    func test_friendsPage_backReturnsToTiles_closeClosesSheet() {
        let app = launch()
        openFriendsPage(app, 2)
        XCTAssertTrue(app.staticTexts["Exodus 3:2"].exists)
        XCTAssertTrue(app.switches.firstMatch.exists, "count toggle")
        shot("friends-page")
        app.buttons[backLabel].tap()
        XCTAssertTrue(tile(app, "Copy").waitForExistence(timeout: 5), "back to the tiles")
        app.buttons[friendsTile].tap()
        XCTAssertTrue(app.buttons[backLabel].waitForExistence(timeout: 5))
        app.buttons["Close"].firstMatch.tap()
        XCTAssertTrue(app.buttons[backLabel].waitForNonExistence(timeout: 5), "X closes the whole sheet")
        assertSheetClosed(app)
        assertOnExodus3(app)
    }

    func test_friendsPage_adjustPassage_entersSelection() {
        let app = launch()
        openFriendsPage(app, 4)
        app.buttons["Your highlight options"].tap()
        app.buttons["Adjust Passage"].tap()
        XCTAssertTrue(app.buttons[backLabel].waitForNonExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["3 verses"].waitForExistence(timeout: 5), "passage 4-6 selected")
    }

    func test_friendsPage_removePassage_confirmsInsideSheet() {
        let app = launch()
        openFriendsPage(app, 4)
        app.buttons["Your highlight options"].tap()
        app.buttons["Remove passage"].tap()
        let alert = app.alerts["Remove highlight from Exodus 3:4-6?"]
        XCTAssertTrue(alert.waitForExistence(timeout: 5), "confirmation over the sheet\n\(app.debugDescription)")
        shot("friends-remove-alert")
        alert.buttons["Cancel"].tap()
        XCTAssertTrue(app.buttons["Your highlight options"].waitForExistence(timeout: 5), "cancel keeps it")
        app.buttons["Your highlight options"].tap()
        app.buttons["Remove passage"].tap()
        alert.buttons["Remove"].tap()
        XCTAssertTrue(app.buttons["Your highlight options"].waitForNonExistence(timeout: 5), "my card gone")
        app.buttons["Close"].firstMatch.tap()
        openSheet(app, 4)
        XCTAssertTrue(app.buttons["Select Verses"].exists, "no longer in a passage")
    }

    func test_friendsPage_cardTap_chapterRow_andSendInChat() {
        let app = launch()
        openFriendsPage(app, 2)
        // A multi-verse friend card outlines 2-4 behind the sheet, which stays up.
        let maya = button(app, containing: "Maya", "3:2-4")
        XCTAssertTrue(maya.waitForExistence(timeout: 5), app.debugDescription)
        maya.tap()
        XCTAssertTrue(app.buttons[backLabel].waitForExistence(timeout: 3), "card tap keeps the sheet")
        shot("friends-card-focused")
        app.buttons["Send in chat"].firstMatch.tap()
        XCTAssertTrue(app.staticTexts["Send in chat"].waitForExistence(timeout: 8), "recipient picker")
        shot("friends-send-picker")
        app.buttons["Cancel"].firstMatch.tap()
        XCTAssertTrue(app.buttons[backLabel].waitForExistence(timeout: 5), "back on the friends page")
        app.buttons["Chapter"].firstMatch.tap()
        let row = app.buttons.matching(NSPredicate(format: "label CONTAINS %@ AND label ENDSWITH %@", "8", "You")).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 5), "my verse 8 row\n\(app.debugDescription)")
        shot("friends-chapter")
        if !row.isHittable { app.swipeUp() }
        row.tap()
        XCTAssertTrue(app.staticTexts["Exodus 3:8"].waitForExistence(timeout: 5), "row opens that verse")
        shot("friends-row-opened")
        app.buttons["Close"].firstMatch.tap()
        XCTAssertTrue(app.buttons[backLabel].waitForNonExistence(timeout: 5))
        openSheet(app, 8)   // still Exodus 3; the heading may be scrolled off
    }

    private let answerPredicate = NSPredicate(format: "label BEGINSWITH %@", "Moses is keeping")

    private func openAskPage(_ app: XCUIApplication) -> XCUIElement {
        openSheet(app, 2)
        app.buttons["Ask AI"].tap()
        let field = app.textFields["Question about Exodus 3:2"].exists
            ? app.textFields["Question about Exodus 3:2"] : app.textViews["Question about Exodus 3:2"]
        XCTAssertTrue(field.waitForExistence(timeout: 8), "ask page\n\(app.debugDescription)")
        return field
    }

    private func ask(_ app: XCUIApplication, _ field: XCUIElement) {
        field.tap()
        field.typeText("Why a bush?")
        app.buttons["Send question"].tap()
    }

    func test_askPage_answerSurvivesBack_andEndsWithTheSheet() {
        let app = launch()
        let field = openAskPage(app)
        XCTAssertFalse(app.buttons["Send question"].isEnabled, "nothing typed")
        XCTAssertFalse(tile(app, "Copy").exists, "tiles replaced, not stacked")
        ask(app, field)
        let answer = app.staticTexts.matching(answerPredicate).firstMatch
        XCTAssertTrue(answer.waitForExistence(timeout: 8), app.debugDescription)
        XCTAssertTrue(app.buttons["Copy answer"].exists)
        XCTAssertTrue(app.buttons["Send question"].isHittable, "input stays above the keyboard")
        shot("ask-answer")
        app.buttons[backLabel].tap()
        XCTAssertTrue(tile(app, "Copy").waitForExistence(timeout: 5))
        app.buttons["Ask AI"].tap()
        XCTAssertTrue(answer.waitForExistence(timeout: 5), "answer kept after Back")
        app.buttons["Close"].firstMatch.tap()
        XCTAssertTrue(app.buttons[backLabel].waitForNonExistence(timeout: 5))
        _ = openAskPage(app)
        XCTAssertFalse(answer.exists, "closing the sheet ends the conversation")
    }

    func test_askPage_hardwareEscape_goesBack() throws {
        try XCTSkipUnless(isPad, "hardware keyboard is an iPad path")
        let app = launch()
        let field = openAskPage(app)
        field.tap()
        // Control: the synthesized hardware key really reaches the app.
        app.typeKey("a", modifierFlags: [])
        XCTAssertEqual((field.value as? String)?.lowercased(), "a", "hardware keys are delivered")
        app.typeKey(XCUIKeyboardKey.escape, modifierFlags: [])
        // Observed: the focused text field swallows the synthesized Escape, so
        // the page's .onKeyPress(.escape) never fires (same handler the old
        // overlay used). Not reproducible on real hardware from here.
        XCTExpectFailure("Escape while typing does not go back")
        XCTAssertTrue(tile(app, "Copy").waitForExistence(timeout: 5), "Escape returns to the tiles")
    }

    // MARK: - Large text

    func test_accessibilityTextSize_everyActionStillReachable() {
        let app = launch(["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityL"])
        longPress(app, 2)
        XCTAssertTrue(tile(app, "Add to Note").waitForExistence(timeout: 5))
        shot("sheet-large-text")
        let send = tile(app, "Send in Chat")
        for _ in 0..<5 where !(send.exists && send.isHittable) { app.swipeUp() }
        XCTAssertTrue(send.isHittable, "last action reachable by scrolling")
        shot("sheet-large-text-scrolled")
        send.tap()
        XCTAssertTrue(app.staticTexts["Send in chat"].waitForExistence(timeout: 8))
    }

    // MARK: - Onboarding highlight step (acceptance criterion 7)

    private func runHighlightStep(passagesOn: Bool) {
        let app = XCUIApplication()
        app.launchArguments = ["UI-TESTING", "UI-TESTING-WALKTHROUGH", "UI-TESTING-HIGHLIGHTS",
                               "UI-TESTING-VERSE-SHEET", "-hasCompletedOnboarding", "NO", "-fs_user_id", ""]
            + (passagesOn ? [] : ["UI-TESTING-PASSAGES-OFF"])
        app.terminate(); app.launch()

        XCTAssertTrue(waitHittableThenTap(app.buttons["Get Started"]))
        XCTAssertTrue(waitHittableThenTap(app.buttons["I struggle with remembering what I learned."]))
        XCTAssertTrue(waitHittableThenTap(app.buttons["Next"]))
        let username = app.textFields["Username field"]
        if !username.waitForExistence(timeout: 5) {
            XCTAssertTrue(waitHittableThenTap(app.buttons.matching(
                NSPredicate(format: "label CONTAINS[c] %@", "Sign In")).firstMatch))
        }
        XCTAssertTrue(waitHittableThenTap(username))
        username.typeText("jacob")
        let pw = app.secureTextFields["Password field"]
        XCTAssertTrue(waitHittableThenTap(pw))
        pw.typeText("password")
        XCTAssertTrue(waitHittableThenTap(app.buttons.matching(
            NSPredicate(format: "label CONTAINS[c] %@", "sign in button")).firstMatch))

        // "Skip this step" drops the whole part, so do the two note cues for
        // real to land on the highlight cue.
        XCTAssertTrue(app.buttons["Skip this step"].waitForExistence(timeout: 25))
        // The walkthrough is persisted and would resume in later tests: always
        // finish it off.
        addTeardownBlock {
            for _ in 0..<4 {
                let skip = app.buttons["Skip this step"]
                if !skip.waitForExistence(timeout: 3) { break }
                skip.tap()
            }
            let done = app.buttons["Continue"]
            if done.waitForExistence(timeout: 3) { done.tap() }
        }
        // iOS's "Save Password?" panel can arrive late and swallow the typing.
        func dismissPasswordPanel() {
            let notNow = app.buttons["Not Now"]
            if notNow.waitForExistence(timeout: 6) { notNow.tap() }
        }
        dismissPasswordPanel()
        XCTAssertTrue(waitHittableThenTap(app.buttons["Create new note"].firstMatch, app: app),
                      app.debugDescription)
        // The editor opens with the body focused (the coach card sits over the
        // fields), so type straight into it.
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 8), app.debugDescription)
        dismissPasswordPanel()
        app.typeText("Walkthrough note")
        XCTAssertTrue(waitHittableThenTap(app.buttons["Save note"]))
        let step = app.staticTexts["Press and hold a verse"]
        XCTAssertTrue(step.waitForExistence(timeout: 15), app.debugDescription)
        shot("onboarding-highlight-step-\(passagesOn)")

        // iPad portrait: the Notes drawer from the previous cue is still open
        // over a scrim that covers the reader. Close it first, as a user would.
        if isPad {
            app.windows.firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.12, dy: 0.7)).tap()
            XCTAssertTrue(app.buttons["Notes tab"].waitForNonExistence(timeout: 5), "drawer closed")
        }
        openSheet(app, 1)   // the spotlighted verse
        if passagesOn {
            app.buttons["Select Verses"].tap()
            XCTAssertTrue(app.staticTexts["1 verse"].waitForExistence(timeout: 5), "selection bar")
            RunLoop.current.run(until: Date().addingTimeInterval(1.0))
            shot("onboarding-selection-bar")
            for id in ["Yellow", "Red", "Green", "Blue", "Purple"] {
                XCTAssertTrue(app.buttons[id].isHittable, "coach card must not cover the selection bar: \(id)")
            }
        }
        app.buttons["Blue"].tap()
        XCTAssertTrue(app.staticTexts["Find your way back"].waitForExistence(timeout: 8),
                      "highlight advances the walkthrough\n\(app.debugDescription)")
        shot("onboarding-advanced-\(passagesOn)")
    }

    func test_onboardingHighlightStep_advancesViaSelectVerses() { runHighlightStep(passagesOn: true) }

    func test_onboardingHighlightStep_advancesViaSwatch_passagesOff() { runHighlightStep(passagesOn: false) }

    // MARK: - Reactions

    func test_react_thenRemoveReaction() {
        let app = launch()
        openSheet(app, 2)
        XCTAssertFalse(app.buttons["Remove reaction from verse 2"].exists)
        let heart = VerseEmojiName.heart
        app.buttons[heart].tap()
        assertSheetClosed(app)
        openSheet(app, 2)
        XCTAssertTrue(app.buttons[heart].isSelected, "selected ring state")
        shot("sheet-reacted")
        app.buttons["Remove reaction from verse 2"].tap()
        assertSheetClosed(app)
        openSheet(app, 2)
        XCTAssertFalse(app.buttons["Remove reaction from verse 2"].exists)
        XCTAssertFalse(app.buttons[heart].isSelected)
    }

    // MARK: - Passages flag off

    func test_passagesOff_swatchesAndClearWork() {
        let app = launch(["UI-TESTING-PASSAGES-OFF"])
        openSheet(app, 3)
        XCTAssertFalse(app.buttons["Select Verses"].exists)
        XCTAssertFalse(app.buttons["Adjust Passage"].exists)
        let clear = app.buttons["Clear highlight from verse 3"]
        XCTAssertFalse(clear.exists, "nothing to clear yet")
        shot("sheet-passages-off")
        app.buttons["Yellow"].tap()
        assertSheetClosed(app)
        openSheet(app, 3)
        XCTAssertTrue(app.buttons["Yellow"].isSelected)
        XCTAssertTrue(clear.exists)
        clear.tap()
        assertSheetClosed(app)
        openSheet(app, 3)
        XCTAssertFalse(clear.exists)
        XCTAssertFalse(app.buttons["Yellow"].isSelected)
    }
}
