// NoteViewerBackgroundUITests.swift -- task 20261227-note-viewer-background.
// The iPhone note viewer sheet must show the same ground as the group chat page
// (warmBloomBackground()). Samples the clear side margins of both screens at the
// same heights and compares RGB. The old viewer ground (flat bgPage with a
// bottom-centre glow) is off by far more than the tolerance near the top.
// Also covers the scrolled state (no separate-toned band). MockDataService only.

import XCTest

final class NoteViewerBackgroundUITests: XCTestCase {
    /// Allows for the sheet's ground starting lower than the full-screen page's.
    private let tolerance = 4

    override func setUpWithError() throws { continueAfterFailure = true }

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

    /// The group card (its texts carry the row label "Open group: <name>").
    private func groupRow(_ name: String, _ app: XCUIApplication) -> XCUIElement {
        app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "Open group: \(name)")).firstMatch
    }

    private func pause(_ s: TimeInterval) { RunLoop.current.run(until: Date().addingTimeInterval(s)) }

    private func openGroup(_ app: XCUIApplication) {
        _ = groupRow("Wednesday Night Study", app).waitForExistence(timeout: 6)
        let row = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "Open group: Wednesday Night Study")).element(boundBy: 1)
        let chips = app.buttons["Announcements"]
        for _ in 0..<3 where !chips.exists {
            dismissSystemAlert(app)
            if row.exists { row.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap() }
            _ = chips.waitForExistence(timeout: 6)
        }
        XCTAssertTrue(chips.exists, "group chat open")
        pause(2)
    }

    private func drag(_ app: XCUIApplication, from: CGFloat, to: CGFloat) {
        let a = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: from))
        let b = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: to))
        a.press(forDuration: 0.05, thenDragTo: b)
        pause(1.2)
    }

    private func launch() -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["UI-TESTING"]
        app.terminate(); app.launch()
        signedIn(app)
        return app
    }

    private func tab(_ name: String, _ app: XCUIApplication) {
        XCTAssertTrue(tap(app.buttons.matching(NSPredicate(format: "label BEGINSWITH[c] %@", name)).firstMatch, app, timeout: 30), "\(name) tab")
        pause(2.5)
    }

    /// RGB 4pt in from the left and right edges at each height fraction.
    private func margins(_ app: XCUIApplication, _ heights: [CGFloat], _ name: String) -> [(String, [Int])] {
        let shot = app.screenshot()
        let attachment = XCTAttachment(screenshot: shot)
        attachment.name = name; attachment.lifetime = .keepAlways; add(attachment)
        guard let image = shot.image.cgImage else { XCTFail("no screenshot image"); return [] }
        let w = image.width, h = image.height
        var data = [UInt8](repeating: 0, count: w * h * 4)
        data.withUnsafeMutableBytes { raw in
            let context = CGContext(data: raw.baseAddress, width: w, height: h, bitsPerComponent: 8,
                                    bytesPerRow: w * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
            context?.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        }
        let inset = Int(4 * shot.image.scale)
        return heights.flatMap { fy in
            [("left", inset), ("right", w - 1 - inset)].map { side, x in
                let i = (Int(fy * CGFloat(h)) * w + x) * 4
                return ("\(side) y=\(fy)", [Int(data[i]), Int(data[i + 1]), Int(data[i + 2])])
            }
        }
    }

    private func assertSameGround(_ actual: [(String, [Int])], _ expected: [(String, [Int])], _ what: String) {
        XCTAssertEqual(actual.count, expected.count)
        for (a, e) in zip(actual, expected) {
            let off = zip(a.1, e.1).map { abs($0 - $1) }.max() ?? 0
            print("[NoteViewerBackgroundUITests] \(what) \(a.0): \(a.1) vs \(e.1)")
            XCTAssertLessThanOrEqual(off, tolerance, "\(what) \(a.0): \(a.1) vs \(e.1)")
        }
    }

    private func openNote(_ title: String, _ app: XCUIApplication) {
        let row = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS[c] %@", title)).firstMatch
        for _ in 0..<6 where !(row.exists && row.isHittable) { drag(app, from: 0.75, to: 0.40) }
        XCTAssertTrue(tap(row, app), "row \(title)")
        XCTAssertTrue(app.buttons["Close"].waitForExistence(timeout: 8), "viewer \(title)")
        pause(2)
    }

    // Toolbar area and body against the group chat; the chat's bottom band has
    // its own composer backdrop, so the bottom is compared with the Notes list.
    private let upper: [CGFloat] = [0.10, 0.16, 0.30, 0.45, 0.60, 0.72]
    private let bottom: [CGFloat] = [0.90, 0.97]

    func test_noteViewerGround_matchesGroupChatPage() {
        let app = launch()
        tab("Chat", app)
        let groups = app.buttons.matching(NSPredicate(format: "label CONTAINS[c] %@", "Groups")).firstMatch
        tap(groups, app, timeout: 12)
        openGroup(app)
        let chat = margins(app, upper, "reference-group-chat")

        // Relaunch: the open chat hides the tab bar.
        let notes = launch()
        tab("Notes", notes)
        let list = margins(notes, bottom, "reference-notes-list")
        openNote("Grace and Truth", notes)
        assertSameGround(margins(notes, upper, "viewer"), chat, "viewer vs group chat")
        assertSameGround(margins(notes, bottom, "viewer-bottom"), list, "viewer vs notes list")
    }

    func test_noteViewerGround_holdsWhenScrolled() {
        let app = launch()
        tab("Notes", app)
        openNote("Long-Form Study Notes", app)
        let heights = upper + bottom
        let top = margins(app, heights, "long-top")
        drag(app, from: 0.70, to: 0.40)
        assertSameGround(margins(app, heights, "long-scrolled"), top, "scrolled vs top")
    }
}
