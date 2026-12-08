// ThreadBadgeSpacingUITests.swift -- task 20261208-chat-thread-badge-spacing,
// testing step 6. Drives the real app against MockDataService (no network):
//   * Groups list: with UI-TESTING-THREAD-BADGE the mock serves
//     thread_unread_count 1 for "Wednesday Night Study" and 0 for "Sunday
//     Prayer Circle". The collapsed Threads folder row of the first must report
//     unread threads (the red dot; its value carries ", unread threads") before
//     the dropdown is ever expanded, and the second must not. Without the seam
//     (aggregate unknown) no folder row reports unread.
//   * Group chat bottom gap: with UI-TESTING-LONG-GROUP the history fills the
//     screen, so after the initial pin the newest message must sit clear of the
//     bottom fade ramp above the chip row (the crowding bug).
// Screenshots go to $FS_SHOT_DIR (prefix $FS_SHOT_TAG) for the before/after proof.
// Run on a freshly installed app: the badge state is disk-cached per user.

import XCTest

final class ThreadBadgeSpacingUITests: XCTestCase {
    private let env = ProcessInfo.processInfo.environment
    private var outDir: String { env["FS_SHOT_DIR"] ?? "/private/tmp/fs-thread-badge-shots" }
    private var tag: String { env["FS_SHOT_TAG"] ?? "run" }

    override func setUpWithError() throws {
        continueAfterFailure = true
        try? FileManager.default.createDirectory(atPath: outDir, withIntermediateDirectories: true)
    }

    // MARK: helpers (same idioms as ChipRowBadgesCaptureUITests)

    private func shot(_ app: XCUIApplication, _ name: String) {
        RunLoop.current.run(until: Date().addingTimeInterval(0.8))
        let s = app.screenshot()
        try? s.pngRepresentation.write(to: URL(fileURLWithPath: "\(outDir)/\(tag)-\(name).png"))
        let a = XCTAttachment(screenshot: s); a.name = "\(tag)-\(name)"; a.lifetime = .keepAlways; add(a)
    }

    private func note(_ name: String, _ text: String) {
        print("[ThreadBadgeSpacingUITests] \(tag) \(name): \(text)")
        try? text.write(toFile: "\(outDir)/\(tag)-\(name).txt", atomically: true, encoding: .utf8)
    }

    private func dismissSystemAlert(_ app: XCUIApplication) {
        let alert = XCUIApplication(bundleIdentifier: "com.apple.springboard").alerts.firstMatch
        if alert.exists { for l in ["Allow", "OK", "Allow While Using App"] where alert.buttons[l].exists { alert.buttons[l].tap(); return } }
        if app.buttons["Not Now"].exists { app.buttons["Not Now"].tap() }
    }

    @discardableResult
    private func tap(_ e: XCUIElement, _ app: XCUIApplication, timeout: TimeInterval = 10) -> Bool {
        let end = Date().addingTimeInterval(timeout)
        while Date() < end {
            dismissSystemAlert(app)
            if e.exists && e.isHittable { RunLoop.current.run(until: Date().addingTimeInterval(0.3)); if e.exists && e.isHittable { e.tap(); return true } }
            RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        }
        return false
    }

    private func onboardingButton(_ app: XCUIApplication, _ text: String) -> XCUIElement {
        app.buttons.matching(NSPredicate(format: "label CONTAINS[c] %@", text)).firstMatch
    }

    private func signedIn(_ app: XCUIApplication) {
        if app.buttons["Home"].waitForExistence(timeout: 6) { return }
        if app.buttons["Get Started"].waitForExistence(timeout: 8) {
            tap(app.buttons["Get Started"], app)
            tap(app.buttons["Skip"], app)
        }
        tap(onboardingButton(app, "Sign In"), app)
        let u = app.textFields["Username field"]; _ = u.waitForExistence(timeout: 10)
        tap(u, app); u.typeText("jacob")
        let p = app.secureTextFields["Password field"]
        tap(p, app); p.typeText("password")
        tap(app.buttons.matching(NSPredicate(format: "label CONTAINS[c] %@", "sign in button")).firstMatch, app)
        let end = Date().addingTimeInterval(20)
        while Date() < end { dismissSystemAlert(app); if app.buttons["Home"].exists { break }; RunLoop.current.run(until: Date().addingTimeInterval(0.3)) }
    }

    private func launchToGroups(_ args: [String]) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["UI-TESTING", "UI-TESTING-THREADS"] + args
        app.terminate(); app.launch()
        signedIn(app)
        XCTAssertTrue(tap(app.buttons.matching(NSPredicate(format: "label BEGINSWITH[c] %@", "Chat")).firstMatch, app, timeout: 30), "Chat tab")
        let groupsSeg = app.buttons.matching(NSPredicate(format: "label CONTAINS[c] %@", "Groups")).firstMatch
        if !tap(groupsSeg, app, timeout: 12), groupsSeg.waitForExistence(timeout: 5) {
            groupsSeg.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        }
        XCTAssertTrue(groupRow("Wednesday Night Study", app).waitForExistence(timeout: 8))
        RunLoop.current.run(until: Date().addingTimeInterval(1.5))
        if env["FS_DUMP_TREE"] == "1" { try? app.debugDescription.write(toFile: "\(outDir)/\(tag)-tree.txt", atomically: true, encoding: .utf8) }
        return app
    }

    /// The group card (its texts carry the row label "Open group: <name>").
    private func groupRow(_ name: String, _ app: XCUIApplication) -> XCUIElement {
        app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "Open group: \(name)")).firstMatch
    }

    /// The Threads folder toggle that sits directly under the named group's card.
    private func folderToggle(under groupName: String, _ app: XCUIApplication) -> XCUIElement? {
        let title = groupRow(groupName, app)
        guard title.waitForExistence(timeout: 5) else { return nil }
        let toggles = app.buttons.matching(identifier: "group-row-threads-toggle").allElementsBoundByIndex
        return toggles.filter { $0.frame.minY > title.frame.minY }.min { $0.frame.minY < $1.frame.minY }
    }

    private func value(_ e: XCUIElement?) -> String { (e?.value as? String) ?? "<none>" }

    // MARK: tests (alphabetical order is the run order; 1 must run on a fresh install)

    /// Warm-up: the first launch after install only signs in (no badge seam, so
    /// no aggregate is cached; the first post-sign-in tab tap is flaky).
    func test_0_signIn() {
        let app = XCUIApplication()
        app.launchArguments = ["UI-TESTING", "UI-TESTING-THREADS"]
        app.terminate(); app.launch()
        signedIn(app)
    }

    func test_1_groupsList_unknownAggregate_showsNoFolderDot() {
        let app = launchToGroups([])
        shot(app, "badge-groups-no-aggregate")
        let toggle = folderToggle(under: "Wednesday Night Study", app)
        XCTAssertNotNil(toggle, "Threads folder row exists")
        note("badge-no-aggregate-value", value(toggle))
        XCTAssertFalse(value(toggle).contains("unread"), "nil aggregate (field missing) must not show a dot")
    }

    func test_2_groupsList_collapsedFolderRow_showsDotOnlyForGroupWithUnreadThreads() {
        let app = launchToGroups(["UI-TESTING-THREAD-BADGE"])
        XCTAssertTrue(groupRow("Sunday Prayer Circle", app).waitForExistence(timeout: 8))
        shot(app, "badge-groups-collapsed")
        let wed = folderToggle(under: "Wednesday Night Study", app)
        let sun = folderToggle(under: "Sunday Prayer Circle", app)
        note("badge-collapsed-values", "Wednesday=\(value(wed)) Sunday=\(value(sun))")
        XCTAssertEqual(value(wed), "Collapsed, unread threads", "collapsed folder row must flag unread threads before expanding")
        XCTAssertEqual(value(sun), "Collapsed", "group with no unread threads shows no dot")

        // Expanded: the dropdown rows agree (first thread unread), dot stays.
        if let wed { tap(wed, app) }
        RunLoop.current.run(until: Date().addingTimeInterval(1.5))
        shot(app, "badge-groups-expanded")
        let wedAfter = folderToggle(under: "Wednesday Night Study", app)
        note("badge-expanded-value", value(wedAfter))
        XCTAssertEqual(value(wedAfter), "Expanded, unread threads")
    }

    func test_3_groupChat_newestMessageClearsFadeRampAboveChips() {
        let app = launchToGroups(["UI-TESTING-LONG-GROUP"])
        // The row's texts are not hittable on their own (the row button is); tap the card.
        // Index 0 is the avatar (its own tap target); index 1 is the title.
        _ = groupRow("Wednesday Night Study", app).waitForExistence(timeout: 6)
        let row = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "Open group: Wednesday Night Study")).element(boundBy: 1)
        XCTAssertTrue(row.exists, "group row title")
        let newest = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "See everyone Wednesday")).firstMatch
        for _ in 0..<3 where !newest.exists {
            dismissSystemAlert(app)
            if row.exists { row.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap() }
            _ = newest.waitForExistence(timeout: 5)
        }
        if env["FS_DUMP_TREE"] == "1" { try? app.debugDescription.write(toFile: "\(outDir)/\(tag)-chat-tree.txt", atomically: true, encoding: .utf8) }
        XCTAssertTrue(newest.waitForExistence(timeout: 10), "newest message rendered")
        // The chip row container is not exposed; its first chip marks its top edge.
        let chips = app.buttons["Announcements"]
        XCTAssertTrue(chips.waitForExistence(timeout: 6), "chip row shown")
        RunLoop.current.run(until: Date().addingTimeInterval(2.0))
        shot(app, "spacing-group-chat")
        let oldest = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "Earlier study note 0")).firstMatch
        let gap = chips.frame.minY - newest.frame.maxY
        note("spacing-gap", String(format: "newestTextMaxY=%.1f chipsMinY=%.1f gap=%.1f oldestVisible=%@",
                                   newest.frame.maxY, chips.frame.minY, gap, oldest.isHittable ? "yes" : "no"))
        XCTAssertTrue(newest.isHittable, "initial open pins to the bottom: newest message on screen")
        XCTAssertFalse(oldest.isHittable, "history fills the screen (otherwise the gap is not exercised)")
        // Expected gap = bubble padding + list bottom inset (+ any slot gap).
        // Before the fix the inset was 8pt, inside the 36pt fade ramp; it must
        // now exceed the whole ramp plus the 8pt opaque gap.
        let minimum = Double(env["FS_MIN_GAP"] ?? "") ?? 44
        XCTAssertGreaterThanOrEqual(gap, CGFloat(minimum), "newest message must clear the fade ramp above the chips")
    }
}
