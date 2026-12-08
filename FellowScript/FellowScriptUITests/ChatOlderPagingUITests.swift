// ChatOlderPagingUITests.swift -- task 20261207-chat-pagination-cascade.
// Bug: scrolling past the first page of a chat loaded every older page at
// once and left the reader at the very top. This drives the real
// ChatThreadView in the simulator against MockDataService with
// UI-TESTING-PAGING (300-message DM with Sarah, pages of 30, 1.2 s per older
// page) and measures, from what is on screen:
//   * after one arrival at the top and an idle wait, the reader is still on
//     the message that was at the top (about #270), not at the start;
//   * the oldest loaded message is #240, i.e. exactly one page was loaded;
//   * coming back to the top loads exactly one more page.
import XCTest

final class ChatOlderPagingUITests: XCTestCase {

    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    @discardableResult
    private func waitHittableThenTap(_ element: XCUIElement, timeout: TimeInterval = 10, scrollContainer app: XCUIApplication? = nil) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if element.exists && element.isHittable {
                RunLoop.current.run(until: Date().addingTimeInterval(0.3))
                if element.exists && element.isHittable {
                    element.tap()
                    return true
                }
            }
            // Row exists but is off-screen (e.g. below the fold in the chat
            // list) rather than genuinely un-hittable -- nudge it into view,
            // matching the working idiom in NotesMessagesListScrollBlurUITests.
            if element.exists, let app {
                app.swipeUp()
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        }
        // Last resort: the element exists and is visually on-screen (has a
        // real frame) but XCUITest's isHittable heuristic never flips true --
        // this happens for a StaticText matched via `.any` whose parent List
        // row/cell is the actual interactive element. A raw coordinate tap
        // bypasses the hittability check and hits whatever is really at that
        // point on screen (the row), same as a real finger tap would.
        if element.exists, element.frame.width > 0, element.frame.height > 0 {
            element.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
            return true
        }
        return false
    }

    private func dismissSystemAlertIfPresent(_ app: XCUIApplication) {
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        let alert = springboard.alerts.firstMatch
        if alert.exists {
            for label in ["Allow", "OK", "Allow While Using App", "Allow Full Access", "Select Photos..."] {
                let button = alert.buttons[label]
                if button.exists { button.tap(); return }
            }
        }
        let notNow = app.buttons["Not Now"]
        if notNow.exists { notNow.tap() }
    }

    /// Mirrors AccountUITests.signInAndReachAccount, routed to the Chat tab
    /// -> "Chat with Sarah" DM thread instead of Account.
    private func signInAndReachChatThreadWithSarah() -> XCUIApplication {
        let app = XCUIApplication()

        addUIInterruptionMonitor(withDescription: "System permission alerts") { alert in
            for label in ["Allow", "OK", "Allow While Using App", "Allow Full Access", "Select Photos..."] {
                let button = alert.buttons[label]
                if button.exists { button.tap(); return true }
            }
            return false
        }

        app.launchArguments = ["UI-TESTING", "UI-TESTING-PAGING"]
        app.terminate()
        app.launch()

        if !app.buttons["Home"].waitForExistence(timeout: 5) {
            func onboardingButton(containing text: String) -> XCUIElement {
                app.buttons.matching(NSPredicate(format: "label CONTAINS[c] %@", text)).firstMatch
            }
            waitHittableThenTap(app.buttons["Get Started"], timeout: 10)
            waitHittableThenTap(app.buttons["Skip"])
            waitHittableThenTap(onboardingButton(containing: "Sign In"))

            let usernameField = app.textFields["Username field"]
            XCTAssertTrue(usernameField.waitForExistence(timeout: 8))
            XCTAssertTrue(waitHittableThenTap(usernameField))
            usernameField.typeText("jacob")

            let passwordField = app.secureTextFields["Password field"]
            XCTAssertTrue(passwordField.waitForExistence(timeout: 5))
            XCTAssertTrue(waitHittableThenTap(passwordField))
            passwordField.typeText("password")

            let submitButton = app.buttons.matching(
                NSPredicate(format: "label CONTAINS[c] %@", "sign in button")
            ).firstMatch
            XCTAssertTrue(submitButton.waitForExistence(timeout: 5))
            XCTAssertTrue(waitHittableThenTap(submitButton))

            let deadline = Date().addingTimeInterval(20)
            while Date() < deadline {
                dismissSystemAlertIfPresent(app)
                if app.buttons["Home"].exists { break }
                RunLoop.current.run(until: Date().addingTimeInterval(0.3))
            }
        }

        XCTAssertTrue(app.buttons["Home"].waitForExistence(timeout: 15), "expected Dashboard tab bar after sign-in")

        // iOS may raise a "Save Password?" sheet after sign-in; it swallows taps.
        if app.buttons["Not Now"].waitForExistence(timeout: 5) { app.buttons["Not Now"].tap() }
        RunLoop.current.run(until: Date().addingTimeInterval(0.8))
        let chatTab = app.buttons["Chat"]
        XCTAssertTrue(chatTab.waitForExistence(timeout: 5), "FloatingTabBar's Chat destination")
        var chatTabTapped = false
        let chatTabDeadline = Date().addingTimeInterval(20)
        while Date() < chatTabDeadline && !chatTabTapped {
            dismissSystemAlertIfPresent(app)
            if waitHittableThenTap(chatTab, timeout: 3) {
                chatTabTapped = true
            }
        }
        XCTAssertTrue(chatTabTapped, "expected the Chat tab to become hittable\n\(app.debugDescription)")
        RunLoop.current.run(until: Date().addingTimeInterval(0.6))

        let target = app.descendants(matching: .any).matching(
            NSPredicate(format: "label == %@", "Chat with Sarah")
        ).firstMatch
        XCTAssertTrue(target.waitForExistence(timeout: 15), "expected \"Chat with Sarah\" row on the Chat tab\n\(app.debugDescription)")
        // iOS may raise a "Save Password?" sheet over the list after sign-in.
        if app.buttons["Not Now"].waitForExistence(timeout: 3) { app.buttons["Not Now"].tap() }
        dismissSystemAlertIfPresent(app)
        // Tap the row's name text: the first match is the avatar, which opens the profile.
        let names = app.staticTexts.matching(NSPredicate(format: "label == %@", "Chat with Sarah"))
        let rowText = names.count > 1 ? names.element(boundBy: 1) : target
        XCTAssertTrue(waitHittableThenTap(rowText, scrollContainer: app), "expected \"Chat with Sarah\" row to be tappable")

        let composerField = app.textViews["Message input field"].exists
            ? app.textViews["Message input field"] : app.textFields["Message input field"]
        XCTAssertTrue(composerField.waitForExistence(timeout: 15), "expected ChatThreadView's composer to load\n\(app.debugDescription)")

        return app
    }

    // MARK: - Measurement helpers

    /// Message numbers whose bubble is on screen, in on-screen order (top first).
    private func visibleMessageNumbers(_ app: XCUIApplication) -> [Int] {
        let window = app.windows.firstMatch.frame
        let q = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", "Paging message "))
        var seen: [(y: CGFloat, n: Int)] = []
        for e in q.allElementsBoundByIndex {
            let f = e.frame
            guard f.height > 0, f.maxY > window.minY + 90, f.minY < window.maxY - 140 else { continue }
            let label = e.label
            guard let r = label.range(of: "Paging message ") else { continue }
            let digits = label[r.upperBound...].prefix { $0.isNumber }
            if let n = Int(digits) { seen.append((f.minY, n)) }
        }
        var out: [Int] = []
        for s in seen.sorted(by: { $0.y < $1.y }) where !out.contains(s.n) { out.append(s.n) }
        return out
    }

    private var earlierHeader: (XCUIApplication) -> XCUIElement {
        { app in app.descendants(matching: .any).matching(NSPredicate(format: "label IN %@", ["Earlier messages available", "Loading earlier messages"])).firstMatch }
    }

    /// One slow finger drag toward older messages, held at the end so there is
    /// no momentum.
    private func dragTowardOlder(_ app: XCUIApplication, distance: CGFloat = 0.35) {
        let w = app.windows.firstMatch
        let from = w.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.35))
        let to = w.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.35 + distance))
        from.press(forDuration: 0.05, thenDragTo: to, withVelocity: .slow, thenHoldForDuration: 0.3)
    }

    private func dragTowardNewer(_ app: XCUIApplication) {
        let w = app.windows.firstMatch
        let from = w.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.7))
        let to = w.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.35))
        from.press(forDuration: 0.05, thenDragTo: to, withVelocity: .slow, thenHoldForDuration: 0.3)
    }

    /// Drags toward older messages until the older-history header is on screen.
    /// Returns the visible message numbers at that moment (before any page can land).
    @discardableResult
    private func dragUntilHeaderVisible(_ app: XCUIApplication, maxDrags: Int = 40) -> [Int] {
        for _ in 0..<maxDrags {
            let h = earlierHeader(app)
            if h.exists, h.frame.height > 0, h.frame.minY > app.windows.firstMatch.frame.minY + 60 {
                return visibleMessageNumbers(app)
            }
            dragTowardOlder(app)
        }
        XCTFail("older-history header never came on screen\n\(app.debugDescription)")
        return []
    }

    private func log(_ s: String) {
        print("[PAGING-MEASURE] \(s)")
        XCTContext.runActivity(named: s) { _ in }
    }

    func test_oneArrivalAtTop_loadsExactlyOnePage_andKeepsPosition() {
        let app = signInAndReachChatThreadWithSarah()
        XCTAssertTrue(app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", "Paging message 299")).firstMatch.waitForExistence(timeout: 15),
                      "expected the paged mock DM\n\(app.debugDescription)")
        RunLoop.current.run(until: Date().addingTimeInterval(2.0)) // bottom pin settles

        // 1) First arrival at the top.
        log("after open, visible: \(visibleMessageNumbers(app)), header on screen: \(earlierHeader(app).exists && earlierHeader(app).frame.minY > 60)")
        let atHeader = dragUntilHeaderVisible(app)
        log("first arrival at header, visible: \(atHeader)")
        XCTAssertEqual(atHeader.first, 270, "nothing may load before the reader reaches the top: #270 must sit under the header")
        RunLoop.current.run(until: Date().addingTimeInterval(8.0)) // room for several chained pages
        let afterMerge = visibleMessageNumbers(app)
        let startShown = app.descendants(matching: .any)["Start of conversation"].exists
        log("8 s after first arrival, visible: \(afterMerge), start-of-conversation shown: \(startShown)")
        XCTAssertFalse(startShown, "one arrival at the top must not page all the way to the start")
        guard let top = afterMerge.first else { return XCTFail("nothing visible after merge") }
        XCTAssertTrue((265...275).contains(top),
                      "reader must stay on the message that was at the top (#270), got #\(top)")

        // 2) Exactly one page loaded: scrolling up to the header again shows
        // #240 directly under it (before the next page can land).
        let second = dragUntilHeaderVisible(app)
        log("second arrival at header, visible: \(second)")
        XCTAssertEqual(second.first, 240, "exactly one older page (#240-#269) must have been loaded by the first arrival")

        // 3) That second arrival loads exactly one more page and keeps the reader on #240.
        RunLoop.current.run(until: Date().addingTimeInterval(4.0))
        let afterSecond = visibleMessageNumbers(app)
        log("4 s after second arrival, visible: \(afterSecond)")
        if let t2 = afterSecond.first {
            XCTAssertTrue((235...245).contains(t2), "reader must stay on #240 after the second page, got #\(t2)")
        } else { XCTFail("nothing visible after second merge") }
        let third = dragUntilHeaderVisible(app)
        log("third arrival at header, visible: \(third)")
        XCTAssertEqual(third.first, 210, "the second arrival must load exactly one more page")
    }
}
