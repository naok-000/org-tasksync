import XCTest

/// A task opened from the agenda: edits are saved as they are made, and a
/// field the devices disagree on is shown with its candidates.
final class DetailTests: XCTestCase {
    private func open(_ title: String, in app: XCUIApplication) {
        XCTAssertTrue(app.task(title).waitForExistence(timeout: 10))
        app.task(title).tap()
        XCTAssertTrue(app.navigationBars["タスク"].waitForExistence(timeout: 5))
    }

    /// The text field or editor that holds this text. A field that grows
    /// with its text can be either.
    private func input(holding text: String, in app: XCUIApplication) -> XCUIElement {
        let predicate = NSPredicate(format: "value == %@", text)
        let field = app.textFields.matching(predicate).firstMatch
        return field.waitForExistence(timeout: 3) ? field : app.textViews.matching(predicate).firstMatch
    }

    func testAnEditedTitleIsSavedWithoutAnySaveButton() {
        let app = launchApp()
        open("見積書を送る", in: app)
        XCTAssertTrue(app.staticTexts["期限"].exists)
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
        app.task("会議室を予約").tap()
        XCTAssertTrue(app.staticTexts["タイトルが端末ごとに違います"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["第2会議室を予約"].exists, "the older value is listed")
        XCTAssertEqual(app.buttons.matching(identifier: "これにする").count, 2, "one button per candidate")
        app.buttons.matching(identifier: "これにする").firstMatch.tap()
        XCTAssertTrue(app.staticTexts["タイトルが端末ごとに違います"].waitForNonExistence(timeout: 5), "the conflict is gone")
        app.goBack()
        // Either candidate keeps 会議室を予約 in its title. The row is in
        // today's section, on the first screen.
        let row = app.buttons.matching(
            NSPredicate(format: "identifier BEGINSWITH 'row.' AND identifier CONTAINS %@", "会議室を予約")
        ).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 5))
        XCTAssertFalse(row.label.contains("競合"), "the row no longer marks a conflict")
    }
}
