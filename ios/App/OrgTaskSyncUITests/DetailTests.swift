import XCTest

/// A task opened from the agenda: edits are saved with 保存 or dropped with
/// キャンセル, and a field the devices disagree on is shown with its candidates.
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

    /// Types " 2" at the end of the title.
    private func appendToTitle(_ title: String, in app: XCUIApplication) {
        let field = input(holding: title, in: app)
        XCTAssertTrue(field.exists)
        // Tap to the right of the text so the cursor lands at its end.
        field.coordinate(withNormalizedOffset: CGVector(dx: 0.98, dy: 0.5)).tap()
        field.typeText(" 2")
    }

    func testSavingShowsTheChangedTitleInTheAgenda() {
        let app = launchApp()
        open("見積書を送る", in: app)
        XCTAssertEqual(app.candidateButtons, 0, "no conflict on this task")
        // The task has a deadline and no scheduled date.
        XCTAssertTrue(app.buttons["add-date.scheduled"].exists)
        XCTAssertFalse(app.buttons["add-date.deadline"].exists)
        XCTAssertFalse(app.buttons["保存"].isEnabled, "nothing to save yet")
        appendToTitle("見積書を送る", in: app)
        XCTAssertTrue(app.buttons["保存"].isEnabled)
        app.buttons["保存"].tap()
        XCTAssertTrue(app.task("見積書を送る 2").waitForExistence(timeout: 5), "the agenda shows the new title")
        XCTAssertFalse(app.task("見積書を送る").exists)
    }

    func testDiscardingAChangedTitleKeepsTheOldOne() {
        let app = launchApp()
        open("見積書を送る", in: app)
        appendToTitle("見積書を送る", in: app)
        app.buttons["キャンセル"].tap()
        let discard = app.buttons["変更を破棄"]
        XCTAssertTrue(discard.waitForExistence(timeout: 5), "changes are not thrown away unasked")
        discard.tap()
        XCTAssertTrue(app.task("見積書を送る").waitForExistence(timeout: 5), "the old title is back")
        XCTAssertFalse(app.task("見積書を送る 2").exists)
    }

    func testCancelWithoutChangesLeavesAtOnce() {
        let app = launchApp()
        open("見積書を送る", in: app)
        app.buttons["キャンセル"].tap()
        XCTAssertFalse(app.buttons["変更を破棄"].exists, "nothing to discard, so no question")
        XCTAssertTrue(app.task("見積書を送る").waitForExistence(timeout: 5))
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
        app.buttons["キャンセル"].tap()
        XCTAssertTrue(app.task("第2会議室を予約").waitForExistence(timeout: 5), "the chosen value is the title")
        XCTAssertFalse(app.task("会議室を予約").exists, "the other value is not")
        XCTAssertFalse(app.hasRow("第2会議室を予約", showing: "競合"), "the row no longer marks a conflict")
    }
}
