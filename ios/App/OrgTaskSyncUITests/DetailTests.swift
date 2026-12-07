import XCTest

/// A task opened from the agenda: edits are saved as they are made, and a
/// field the devices disagree on is shown with its candidates.
final class DetailTests: XCTestCase {
    private func open(_ title: String, in app: XCUIApplication) {
        XCTAssertTrue(app.task(title).waitForExistence(timeout: 10))
        app.task(title).tap()
        XCTAssertTrue(app.element("detail-title").waitForExistence(timeout: 5))
    }

    /// The text field or editor that holds this text. A field that grows
    /// with its text can be either.
    private func input(holding text: String, in app: XCUIApplication) -> XCUIElement {
        let predicate = NSPredicate(format: "value == %@", text)
        let field = app.textFields.matching(predicate).firstMatch
        return field.waitForExistence(timeout: 5) ? field : app.textViews.matching(predicate).firstMatch
    }

    func testAnEditedTitleIsSavedWithoutAnySaveButton() {
        let app = launchApp()
        open("見積書を送る", in: app)
        XCTAssertEqual(app.candidateButtons, 0, "no conflict on this task")
        // The task has a deadline and no scheduled date.
        XCTAssertTrue(app.buttons["add-date.scheduled"].exists)
        XCTAssertFalse(app.buttons["add-date.deadline"].exists)
        let title = input(holding: "見積書を送る", in: app)
        XCTAssertTrue(title.exists)
        // Tap to the right of the text so the cursor lands at its end.
        title.coordinate(withNormalizedOffset: CGVector(dx: 0.98, dy: 0.5)).tap()
        title.typeText(" 2")
        // Moving to another field ends the edit.
        input(holding: "仕事 メール", in: app).tap()
        app.goBack()
        XCTAssertTrue(app.task("見積書を送る 2").waitForExistence(timeout: 5), "the agenda shows the new title")
    }

    func testAConflictListsEveryCandidateAndChoosingOneResolvesIt() {
        let app = launchApp()
        XCTAssertTrue(app.task("会議室を予約").waitForExistence(timeout: 10))
        XCTAssertTrue(app.hasRow("会議室を予約", showing: "競合"))
        open("会議室を予約", in: app)
        XCTAssertEqual(app.candidateButtons, 2, "one button per candidate")
        // The older value is not the one shown: choosing it must change the title.
        let older = app.buttons["choose.第2会議室を予約"]
        XCTAssertTrue(older.exists, "the older value is listed")
        older.tap()
        XCTAssertTrue(older.waitForNonExistence(timeout: 5), "the conflict is gone")
        XCTAssertEqual(app.candidateButtons, 0)
        app.goBack()
        XCTAssertTrue(app.task("第2会議室を予約").waitForExistence(timeout: 5), "the chosen value is the title")
        XCTAssertFalse(app.task("会議室を予約").exists, "the other value is not")
        XCTAssertFalse(app.hasRow("第2会議室を予約", showing: "競合"), "the row no longer marks a conflict")
    }
}
