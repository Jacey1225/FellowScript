// ChatBackgroundMatchUITests.swift -- task 20261226-chat-background-match.
// Pixel proof against MockDataService: the group chat's bottom area (chip row,
// input row, bottom safe area) has the same ground as the Chat list behind it.
// Sampled at the far left edge, where no control or card is drawn.

import XCTest

final class ChatBackgroundMatchUITests: XCTestCase {
    override func setUpWithError() throws { continueAfterFailure = true }

    private func pause(_ s: TimeInterval) { RunLoop.current.run(until: Date().addingTimeInterval(s)) }

    private func dismissAlert(_ app: XCUIApplication) {
        let alert = XCUIApplication(bundleIdentifier: "com.apple.springboard").alerts.firstMatch
        if alert.exists { for l in ["Allow", "OK", "Allow While Using App"] where alert.buttons[l].exists { alert.buttons[l].tap(); return } }
        if app.buttons["Not Now"].exists { app.buttons["Not Now"].tap() }
    }

    private func tap(_ e: XCUIElement, _ app: XCUIApplication, timeout: TimeInterval = 10) {
        let end = Date().addingTimeInterval(timeout)
        while Date() < end {
            dismissAlert(app)
            if e.exists && e.isHittable { pause(0.3); if e.exists && e.isHittable { e.tap(); return } }
            pause(0.2)
        }
    }

    private func button(_ app: XCUIApplication, _ format: String, _ text: String) -> XCUIElement {
        app.buttons.matching(NSPredicate(format: format, text)).firstMatch
    }

    private func signIn(_ app: XCUIApplication) {
        if app.buttons["Home"].waitForExistence(timeout: 6) { return }
        if app.buttons["Get Started"].waitForExistence(timeout: 8) {
            tap(app.buttons["Get Started"], app)
            tap(app.buttons["Skip"], app)
        }
        tap(button(app, "label CONTAINS[c] %@", "Sign In"), app)
        let u = app.textFields["Username field"]; _ = u.waitForExistence(timeout: 10)
        tap(u, app); u.typeText("jacob")
        let p = app.secureTextFields["Password field"]
        tap(p, app); p.typeText("password")
        tap(button(app, "label CONTAINS[c] %@", "sign in button"), app)
        let end = Date().addingTimeInterval(20)
        while Date() < end && !app.buttons["Home"].exists { dismissAlert(app); pause(0.3) }
    }

    /// RGB at each height (points above the screen bottom), 6pt in from the left.
    private func sample(_ app: XCUIApplication, _ name: String, heights: [CGFloat]) throws -> [[Int]] {
        pause(1.5)
        let shot = XCUIScreen.main.screenshot()
        let a = XCTAttachment(screenshot: shot); a.name = name; a.lifetime = .keepAlways; add(a)
        let cg = try XCTUnwrap(shot.image.cgImage)
        let scale = CGFloat(cg.width) / app.frame.width
        return try heights.map { h in
            let rect = CGRect(x: 6 * scale, y: CGFloat(cg.height) - h * scale, width: 1, height: 1)
            let pixel = try XCTUnwrap(cg.cropping(to: rect))
            var rgba = [UInt8](repeating: 0, count: 4)
            let ctx = try XCTUnwrap(CGContext(data: &rgba, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                              space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            ctx.draw(pixel, in: CGRect(x: 0, y: 0, width: 1, height: 1))
            return rgba.prefix(3).map(Int.init)
        }
    }

    func test_groupChatBottomBand_matchesAppGround() throws {
        let app = XCUIApplication()
        app.launchArguments = ["UI-TESTING", "UI-TESTING-THREADS", "UI-TESTING-LONG-GROUP"]
        app.terminate(); app.launch()
        signIn(app)
        tap(button(app, "label BEGINSWITH[c] %@", "Chat"), app, timeout: 30)
        tap(button(app, "label CONTAINS[c] %@", "Groups"), app, timeout: 12)
        let rows = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "Open group: Wednesday Night Study"))
        XCTAssertTrue(rows.firstMatch.waitForExistence(timeout: 10))
        let heights: [CGFloat] = [8, 40, 70, 100, 130]
        let list = try sample(app, "ground-chat-list", heights: heights)

        let chips = app.buttons["Announcements"]
        for _ in 0..<3 where !chips.exists {
            dismissAlert(app)
            rows.element(boundBy: 1).coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
            _ = chips.waitForExistence(timeout: 5)
        }
        XCTAssertTrue(chips.exists, "group chat open")
        let chat = try sample(app, "ground-group-chat", heights: heights)

        for (i, h) in heights.enumerated() {
            print("[ChatBackgroundMatch] h=\(Int(h)) list=\(list[i]) chat=\(chat[i])")
            for c in 0..<3 {
                XCTAssertLessThanOrEqual(abs(chat[i][c] - list[i][c]), 4,
                                         "\(Int(h))pt above the bottom: chat \(chat[i]) vs app ground \(list[i])")
            }
        }
    }
}
