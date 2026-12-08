// NoteEditorChromeInteractionUITests.swift — testing gate for task
// 20261207-note-editor-header-overlap.
//
// Complements NoteEditorHeaderLayoutUITests (frame assertions) with the part
// Jacey actually reported: "overlapping interactions". In the shipped 2.10.8
// (161) editor the cancel (xmark) chip was drawn under the format toolbar, so
// tapping it did nothing. These tests drive real taps on the top chrome of the
// nested NoteDetailView -> Edit presentation (the path that broke) and check
// each control does its own job, then close the editor through the chip.
// The iPad test spot-checks the inline (workspace) editor for no regression.
import XCTest
import UIKit

final class NoteEditorChromeInteractionUITests: XCTestCase {

    override func setUpWithError() throws { continueAfterFailure = false }

    private var isPad: Bool { UIDevice.current.userInterfaceIdiom == .pad }

    // MARK: - Helpers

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
        if notNow.exists && notNow.isHittable { notNow.tap() }
    }

    @discardableResult
    private func tapWhenHittable(_ element: XCUIElement, _ app: XCUIApplication, timeout: TimeInterval = 15) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            dismissSystemAlertIfPresent(app)
            if element.exists && element.isHittable { element.tap(); return true }
            RunLoop.current.run(until: Date().addingTimeInterval(0.3))
        }
        return false
    }

    private func waitGone(_ element: XCUIElement, timeout: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if !element.exists { return true }
            RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        }
        return !element.exists
    }

    private func shot(_ app: XCUIApplication, _ name: String) {
        let a = XCTAttachment(screenshot: app.screenshot())
        a.name = name
        a.lifetime = .keepAlways
        add(a)
    }

    private func launch() -> XCUIApplication {
        let app = XCUIApplication()
        addUIInterruptionMonitor(withDescription: "System permission alerts") { alert in
            for label in ["Allow", "OK", "Allow While Using App"] {
                let button = alert.buttons[label]
                if button.exists { button.tap(); return true }
            }
            return false
        }
        app.launchArguments = ["UI-TESTING", "UI-TESTING-NOTE-CHARS"]
        app.terminate()
        app.launch()
        return app
    }

    /// Walks onboarding + sign-in until `ready` exists (phone tab bar or iPad rail).
    private func signIn(_ app: XCUIApplication, ready: XCUIElement) {
        if ready.waitForExistence(timeout: 4) { return }
        let username = app.textFields["Username field"]
        let advance: [XCUIElement] = [
            app.buttons["Get Started"],
            app.buttons["Skip"],
            app.buttons.matching(NSPredicate(format: "label ==[c] %@", "sign in")).firstMatch,
            app.buttons.matching(NSPredicate(format: "label CONTAINS[c] %@", "Sign In")).firstMatch,
        ]
        let walk = Date().addingTimeInterval(60)
        while Date() < walk, !username.exists {
            dismissSystemAlertIfPresent(app)
            for b in advance where b.exists && b.isHittable { b.tap(); break }
            RunLoop.current.run(until: Date().addingTimeInterval(0.8))
        }
        XCTAssertTrue(username.waitForExistence(timeout: 8), "expected the sign-in form.\n\(app.debugDescription)")
        let password = app.secureTextFields["Password field"]
        let submit = app.buttons.matching(NSPredicate(format: "label CONTAINS[c] %@", "sign in button")).firstMatch
        if isPad {
            // iPad: the keyboard shrinks the sign-in scroll view so the password
            // field is never hittable. Username's return key moves focus to the
            // password field (AuthCardView onSubmit) and password's return submits.
            focusAndType(username, "jacob\n", app)
            XCTAssertTrue(password.waitForExistence(timeout: 5))
            let focusBy = Date().addingTimeInterval(3)
            while Date() < focusBy, (password.value(forKey: "hasKeyboardFocus") as? Bool) != true {
                RunLoop.current.run(until: Date().addingTimeInterval(0.2))
            }
            if (password.value(forKey: "hasKeyboardFocus") as? Bool) == true {
                password.typeText("password\n")
            } else {
                focusAndType(password, "password\n", app)
            }
            RunLoop.current.run(until: Date().addingTimeInterval(1.0))
        } else {
            focusAndType(username, "jacob", app)
            XCTAssertTrue(password.waitForExistence(timeout: 5))
            focusAndType(password, "password", app)
        }
        if !ready.exists && submit.exists && submit.isHittable { submit.tap() }
        let deadline = Date().addingTimeInterval(25)
        while Date() < deadline, !ready.exists {
            dismissSystemAlertIfPresent(app)
            RunLoop.current.run(until: Date().addingTimeInterval(0.3))
        }
        XCTAssertTrue(ready.waitForExistence(timeout: 10), "sign-in did not finish.\n\(app.debugDescription)")
        // The "Save Password?" sheet can follow sign-in; clear it before any tab tap.
        let settle = Date().addingTimeInterval(6)
        while Date() < settle {
            let notNow = app.buttons["Not Now"]
            if notNow.exists && notNow.isHittable { notNow.tap() }
            else if !app.staticTexts["Save Password?"].exists { break }
            RunLoop.current.run(until: Date().addingTimeInterval(0.4))
        }
    }

    /// Taps a text field until it owns the keyboard, then types.
    private func focusAndType(_ field: XCUIElement, _ text: String, _ app: XCUIApplication) {
        for _ in 0..<5 {
            tapWhenHittable(field, app, timeout: 5)
            RunLoop.current.run(until: Date().addingTimeInterval(0.6))
            if (field.value(forKey: "hasKeyboardFocus") as? Bool) == true { break }
        }
        field.typeText(text)
    }

    /// Opens the Notes tab/rail and waits for `row`, re-tapping if a tap was swallowed.
    private func openNotes(_ app: XCUIApplication, tab: XCUIElement, row: XCUIElement) {
        for _ in 0..<4 {
            tapWhenHittable(tab, app)
            if row.waitForExistence(timeout: 5) { return }
        }
        XCTFail("Notes list never showed \(row).\n\(app.debugDescription)")
    }

    private func noteRow(_ app: XCUIApplication, _ title: String) -> XCUIElement {
        app.descendants(matching: .any)
            .matching(NSPredicate(format: "label BEGINSWITH %@", "Note: \(title)")).firstMatch
    }

    // MARK: - iPhone: nested NoteDetailView -> Edit (the path Jacey hit)

    /// Every top-chrome control in the nested edit presentation receives its own
    /// tap: the verse "+" opens the verse picker, Bold toggles, and the cancel
    /// chip (the one that sat under the toolbar in 161) closes the editor.
    func test_detailEdit_topChromeControlsReceiveTheirOwnTaps() throws {
        try XCTSkipIf(isPad, "iPhone presentation path")
        let app = launch()
        signIn(app, ready: app.buttons["Notes"])
        let row = noteRow(app, "Long-Form Study Notes")
        openNotes(app, tab: app.buttons["Notes"], row: row)
        XCTAssertTrue(tapWhenHittable(row, app))
        let editPill = app.buttons["Edit"]
        XCTAssertTrue(editPill.waitForExistence(timeout: 8), "expected NoteDetailView's Edit pill")
        XCTAssertTrue(tapWhenHittable(editPill, app))

        let cancel = app.buttons["Cancel and discard changes"]
        XCTAssertTrue(cancel.waitForExistence(timeout: 10), "editor did not open")
        RunLoop.current.run(until: Date().addingTimeInterval(1.5))
        shot(app, "interaction-detail-edit-opened")

        // The cancel chip's centre must hit the chip itself, not a row drawn over it.
        let window = app.windows.firstMatch.frame
        XCTAssertGreaterThanOrEqual(cancel.frame.minY, 50, "cancel chip under the Dynamic Island: \(cancel.frame)")
        XCTAssertTrue(cancel.isHittable, "cancel chip not hittable")
        XCTAssertTrue(window.contains(cancel.frame), "cancel chip off screen: \(cancel.frame)")

        // Verse row "+": opens the verse picker, which closes again.
        let addVerse = app.buttons["Attach a Bible verse"]
        if addVerse.exists {
            XCTAssertTrue(tapWhenHittable(addVerse, app, timeout: 5), "verse '+' not tappable")
            let closePicker = app.buttons["Close verse picker"]
            XCTAssertTrue(closePicker.waitForExistence(timeout: 5), "verse picker did not open from the verse row")
            shot(app, "interaction-detail-edit-verse-picker")
            XCTAssertTrue(tapWhenHittable(closePicker, app, timeout: 5))
            XCTAssertTrue(waitGone(closePicker, timeout: 5), "verse picker did not close")
        }

        // Format toolbar: Bold receives its own tap (and the editor stays open).
        let bold = app.buttons["Bold"]
        XCTAssertTrue(tapWhenHittable(bold, app, timeout: 5), "Bold not tappable")
        XCTAssertTrue(cancel.exists, "tapping Bold must not close the editor")

        // Cancel chip closes the editor (discard confirmation if the tap dirtied it).
        XCTAssertTrue(tapWhenHittable(cancel, app, timeout: 5), "cancel chip not tappable")
        let discard = app.buttons["Discard"]
        if discard.waitForExistence(timeout: 2) { discard.tap() }
        XCTAssertTrue(waitGone(cancel, timeout: 8), "cancel chip tap did not close the editor.\n\(app.debugDescription)")
        XCTAssertTrue(editPill.waitForExistence(timeout: 5), "expected to land back on NoteDetailView")
        shot(app, "interaction-detail-edit-closed-back-on-detail")
    }

    /// Opening the nested editor repeatedly: the 161 overlap was a layout race
    /// (1 in 6 opens), so open/close the same path several times in one launch
    /// and check the header stays above the verse row and toolbar every time.
    func test_detailEdit_repeatedOpens_headerNeverOverlapsRowsBelow() throws {
        try XCTSkipIf(isPad, "iPhone presentation path")
        let app = launch()
        signIn(app, ready: app.buttons["Notes"])
        let row = noteRow(app, "Long-Form Study Notes")
        openNotes(app, tab: app.buttons["Notes"], row: row)
        XCTAssertTrue(tapWhenHittable(row, app))
        let editPill = app.buttons["Edit"]
        let cancel = app.buttons["Cancel and discard changes"]
        let bold = app.buttons["Bold"]
        let verseRow = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label BEGINSWITH %@ OR label == %@",
                                  "Verse reference:", "Attach a Bible verse")).firstMatch
        for i in 1...6 {
            XCTAssertTrue(tapWhenHittable(editPill, app), "open \(i): Edit pill not tappable")
            XCTAssertTrue(cancel.waitForExistence(timeout: 10), "open \(i): editor did not open")
            RunLoop.current.run(until: Date().addingTimeInterval(1.2))
            let report = "open \(i): cancel=\(cancel.frame) verse=\(verseRow.frame) bold=\(bold.frame)"
            print("NOTE-EDITOR-REOPEN " + report)
            XCTAssertGreaterThanOrEqual(cancel.frame.minY, 50, report)
            XCTAssertLessThanOrEqual(cancel.frame.maxY, verseRow.frame.minY + 0.5, report)
            XCTAssertLessThanOrEqual(verseRow.frame.maxY, bold.frame.minY + 0.5, report)
            if i == 6 { shot(app, "interaction-detail-edit-reopen-6") }
            XCTAssertTrue(tapWhenHittable(cancel, app, timeout: 5), "open \(i): cancel not tappable")
            let discard = app.buttons["Discard"]
            if discard.waitForExistence(timeout: 1.5) { discard.tap() }
            XCTAssertTrue(waitGone(cancel, timeout: 8), "open \(i): editor did not close")
        }
    }

    // MARK: - iPad: inline workspace editor (must be unchanged)

    func test_ipad_inlineEditor_chromeStackedAndCancelWorks() throws {
        try XCTSkipUnless(isPad, "iPad inline path")
        // Portrait: the sign-in form keeps its password field above the
        // keyboard, and an 11" iPad is still regular width (inline editor).
        XCUIDevice.shared.orientation = .portrait
        let app = launch()
        let railMessages = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Messages")).firstMatch
        signIn(app, ready: railMessages)
        RunLoop.current.run(until: Date().addingTimeInterval(2.0))
        let notesRail = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Notes")).firstMatch
        let create = app.buttons["Create new note"].firstMatch
        openNotes(app, tab: notesRail, row: create)
        XCTAssertTrue(tapWhenHittable(create, app))
        let cancel = app.buttons["Cancel and discard changes"]
        XCTAssertTrue(cancel.waitForExistence(timeout: 10), "inline editor did not open.\n\(app.debugDescription)")
        RunLoop.current.run(until: Date().addingTimeInterval(1.5))
        shot(app, "ipad-inline-editor-new")

        let bold = app.buttons["Bold"]
        let verseRow = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label BEGINSWITH %@ OR label == %@",
                                  "Verse reference:", "Attach a Bible verse")).firstMatch
        let report = "ipad inline: cancel=\(cancel.frame) verse=\(verseRow.frame) bold=\(bold.frame)"
        print("NOTE-EDITOR-IPAD " + report)
        XCTAssertTrue(cancel.isHittable, report)
        XCTAssertTrue(bold.exists, report)
        if verseRow.exists {
            XCTAssertLessThanOrEqual(cancel.frame.maxY, verseRow.frame.minY + 0.5, report)
            XCTAssertLessThanOrEqual(verseRow.frame.maxY, bold.frame.minY + 0.5, report)
        } else {
            XCTAssertLessThanOrEqual(cancel.frame.maxY, bold.frame.minY + 0.5, report)
        }

        XCTAssertTrue(tapWhenHittable(cancel, app, timeout: 5))
        let discard = app.buttons["Discard"]
        if discard.waitForExistence(timeout: 1.5) { discard.tap() }
        XCTAssertTrue(waitGone(cancel, timeout: 8), "inline cancel did not close the editor")
        shot(app, "ipad-inline-editor-closed")
    }
}
