// NoteEditorHeaderLayoutUITests.swift — real-layout regression guard for task
// 20261207-note-editor-header-overlap.
//
// The 20261206 fix for "editor header under the Dynamic Island" was pinned by
// source-string tests only and shipped broken: in the shipped 2.10.8 (161)
// editor the verse row sat under the status bar and the header's cancel chip
// was drawn behind the format toolbar. This test drives the real app on a
// (Dynamic Island) simulator and asserts actual element frames for every
// iPhone presentation path of NoteEditorView:
//   - NoteDetailView -> Edit (nested sheet, full-screen-cover adaptation)
//   - NotesListView row context menu -> Edit (single-level sheet)
//   - NotesListView "Create new note" (single-level sheet)
//   - BibleReaderView verse long-press -> "Add to Note" (single-level sheet)
// It also attaches a screenshot of each path (kept always) as visual proof.
import XCTest

final class NoteEditorHeaderLayoutUITests: XCTestCase {

    override func setUpWithError() throws {
        // Run every path even if one fails, so a run always yields all screenshots.
        continueAfterFailure = true
    }

    // MARK: - Helpers

    private func dismissSystemAlertIfPresent(_ app: XCUIApplication) {
        // iOS's "Save Password?" panel after sign-in covers the tab bar.
        let notNow = app.buttons["Not Now"]
        if notNow.exists { notNow.tap() }
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        let alert = springboard.alerts.firstMatch
        guard alert.exists else { return }
        for label in ["Allow", "OK", "Allow While Using App"] {
            let button = alert.buttons[label]
            if button.exists { button.tap(); return }
        }
    }

    private func tapWhenHittable(_ element: XCUIElement, app: XCUIApplication, timeout: TimeInterval = 20) {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            dismissSystemAlertIfPresent(app)
            if element.exists && element.isHittable { element.tap(); return }
            RunLoop.current.run(until: Date().addingTimeInterval(0.3))
        }
        XCTFail("\(element) never became hittable within \(timeout)s\n\(app.debugDescription)")
    }

    private func launchSignedIn() -> XCUIApplication {
        let app = XCUIApplication()
        addUIInterruptionMonitor(withDescription: "System permission alerts") { alert in
            for label in ["Allow", "OK", "Allow While Using App"] {
                let button = alert.buttons[label]
                if button.exists { button.tap(); return true }
            }
            return false
        }
        // UI-TESTING-NOTE-CHARS: the mock returns a per-note char limit so the
        // editor shows its character counter row, as it does in production.
        app.launchArguments = ["UI-TESTING", "UI-TESTING-NOTE-CHARS"]
        app.terminate()
        app.launch()

        if !app.buttons["Home"].waitForExistence(timeout: 3) {
            if app.buttons["Get Started"].waitForExistence(timeout: 8) { app.buttons["Get Started"].tap() }
            if app.buttons["Skip"].waitForExistence(timeout: 5) { app.buttons["Skip"].tap() }
            // The welcome screen's CTA reads "SIGN IN" on current builds.
            let signInCta = app.buttons.matching(NSPredicate(format: "label ==[c] %@", "sign in")).firstMatch
            if signInCta.waitForExistence(timeout: 5) { signInCta.tap() }
            let username = app.textFields["Username field"]
            XCTAssertTrue(username.waitForExistence(timeout: 8), "expected the sign-in form")
            username.tap(); username.typeText("jacob")
            let password = app.secureTextFields["Password field"]
            XCTAssertTrue(password.waitForExistence(timeout: 5))
            password.tap(); password.typeText("password")
            let submit = app.buttons.matching(NSPredicate(format: "label CONTAINS[c] %@", "sign in button")).firstMatch
            XCTAssertTrue(submit.waitForExistence(timeout: 5))
            submit.tap()
            let deadline = Date().addingTimeInterval(20)
            while Date() < deadline, !app.buttons["Notes"].exists {
                dismissSystemAlertIfPresent(app)
                RunLoop.current.run(until: Date().addingTimeInterval(0.3))
            }
        }
        let notesTab = app.buttons["Notes"]
        XCTAssertTrue(notesTab.waitForExistence(timeout: 8), "expected the tab bar.\n\(app.debugDescription)")
        tapWhenHittable(notesTab, app: app)
        return app
    }

    private func noteRow(_ app: XCUIApplication, _ title: String) -> XCUIElement {
        app.descendants(matching: .any)
            .matching(NSPredicate(format: "label BEGINSWITH %@", "Note: \(title)")).firstMatch
    }

    private func attachScreenshot(_ app: XCUIApplication, name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    /// Asserts the editor's top chrome is stacked in order, below the status
    /// bar / Dynamic Island, with nothing overlapping, then screenshots it.
    private func assertEditorChromeLayout(_ app: XCUIApplication, path: String) {
        let cancel = app.buttons["Cancel and discard changes"]
        XCTAssertTrue(cancel.waitForExistence(timeout: 10), "[\(path)] editor did not open.\n\(app.debugDescription)")
        // Let the presentation animation and the async char-limit load settle.
        RunLoop.current.run(until: Date().addingTimeInterval(1.5))
        attachScreenshot(app, name: "note-editor-\(path)")

        let verse   = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label BEGINSWITH %@", "Verse reference:")).firstMatch
        let addVerse = app.buttons["Attach a Bible verse"]
        let bold    = app.buttons["Bold"]
        let counter = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label CONTAINS %@", " characters (~")).firstMatch
        let title   = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label == %@", "Note title")).firstMatch
        let window  = app.windows.firstMatch.frame

        let verseRow = verse.exists ? verse : addVerse
        func f(_ e: XCUIElement) -> String { e.exists ? NSCoder.string(for: e.frame) : "missing" }
        let report = "[\(path)] window=\(NSCoder.string(for: window)) cancel=\(f(cancel)) verseRow=\(f(verseRow)) "
                   + "bold=\(f(bold)) counter=\(f(counter)) title=\(f(title))"
        print("NOTE-EDITOR-LAYOUT " + report)
        XCTContext.runActivity(named: report) { _ in }

        XCTAssertTrue(verseRow.exists, "[\(path)] verse row missing")
        XCTAssertTrue(bold.exists, "[\(path)] format toolbar missing")
        XCTAssertTrue(counter.exists, "[\(path)] char counter missing")
        XCTAssertTrue(title.exists, "[\(path)] title field missing")

        // Header clears the status bar / Dynamic Island (safe-area top is
        // 59-62pt on Dynamic Island iPhones; a page-sheet card starts lower).
        XCTAssertGreaterThanOrEqual(cancel.frame.minY, 50, "[\(path)] cancel chip under the status bar. \(report)")
        XCTAssertTrue(cancel.isHittable, "[\(path)] cancel chip not hittable. \(report)")
        // Rows stack top to bottom without overlap.
        XCTAssertLessThanOrEqual(cancel.frame.maxY, verseRow.frame.minY + 0.5, "[\(path)] header overlaps verse row. \(report)")
        XCTAssertLessThanOrEqual(verseRow.frame.maxY, bold.frame.minY + 0.5, "[\(path)] verse row overlaps toolbar. \(report)")
        XCTAssertLessThanOrEqual(bold.frame.maxY, counter.frame.minY + 0.5, "[\(path)] toolbar overlaps char counter. \(report)")
        XCTAssertLessThanOrEqual(counter.frame.maxY, title.frame.minY + 0.5, "[\(path)] char counter overlaps writing card. \(report)")
        // Save FAB inside the screen, bottom-right.
        let save = app.buttons["Save note"]
        XCTAssertTrue(save.exists, "[\(path)] Save FAB missing")
        if save.exists {
            XCTAssertTrue(window.contains(save.frame), "[\(path)] Save FAB off screen: \(f(save))")
            XCTAssertGreaterThan(save.frame.midX, window.midX, "[\(path)] Save FAB not on the right")
            XCTAssertGreaterThan(save.frame.midY, window.midY, "[\(path)] Save FAB not at the bottom")
        }
    }

    // MARK: - Paths

    /// NoteDetailView -> Edit: the nested sheet-on-sheet path Jacey hit.
    func test_editFromNoteDetail_chromeStacksBelowStatusBar() {
        let app = launchSignedIn()
        let row = noteRow(app, "Long-Form Study Notes")
        XCTAssertTrue(row.waitForExistence(timeout: 8), "expected the long note row.\n\(app.debugDescription)")
        tapWhenHittable(row, app: app)
        let edit = app.buttons["Edit"]
        XCTAssertTrue(edit.waitForExistence(timeout: 8), "expected NoteDetailView's Edit pill")
        tapWhenHittable(edit, app: app)
        assertEditorChromeLayout(app, path: "detail-edit")
    }

    /// NotesListView row context menu -> Edit (single-level sheet).
    func test_editFromListContextMenu_chromeStacksBelowStatusBar() {
        let app = launchSignedIn()
        let row = noteRow(app, "Long-Form Study Notes")
        XCTAssertTrue(row.waitForExistence(timeout: 8))
        // Coordinate press: the row's label element reports not-hittable even
        // when the row is on screen, which makes element.press fail.
        row.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).press(forDuration: 1.0)
        let edit = app.buttons["Edit"]
        XCTAssertTrue(edit.waitForExistence(timeout: 5), "expected the context-menu Edit item.\n\(app.debugDescription)")
        edit.tap()
        assertEditorChromeLayout(app, path: "list-context-edit")
    }

    /// NotesListView "Create new note" (single-level sheet).
    func test_newNote_chromeStacksBelowStatusBar() {
        let app = launchSignedIn()
        let create = app.buttons["Create new note"].firstMatch
        XCTAssertTrue(create.waitForExistence(timeout: 8), "expected Create new note.\n\(app.debugDescription)")
        tapWhenHittable(create, app: app)
        assertEditorChromeLayout(app, path: "list-new")
    }

    /// BibleReaderView verse long-press -> action sheet -> "Add to Note".
    func test_addToNoteFromBible_chromeStacksBelowStatusBar() {
        let app = launchSignedIn()
        let bibleTab = app.buttons["Bible"]
        XCTAssertTrue(bibleTab.waitForExistence(timeout: 8))
        tapWhenHittable(bibleTab, app: app)
        let verse = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "Verse 1:")).firstMatch
        XCTAssertTrue(verse.waitForExistence(timeout: 15), "expected verse 1 in the Bible reader.\n\(app.debugDescription)")
        verse.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).press(forDuration: 1.0)
        let addToNote = app.buttons.matching(NSPredicate(format: "label == %@ OR label == %@",
                                                         "Add to Note", "Add verse 1 to note")).firstMatch
        XCTAssertTrue(addToNote.waitForExistence(timeout: 5), "expected the verse action sheet.\n\(app.debugDescription)")
        addToNote.tap()
        assertEditorChromeLayout(app, path: "bible-add-to-note")
    }
}
