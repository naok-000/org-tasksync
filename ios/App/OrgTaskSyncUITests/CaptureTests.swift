import XCTest

/// The capture sheet: no date unless one is chosen, and the kind of date.
final class CaptureTests: XCTestCase {
    private func openCapture(_ app: XCUIApplication) -> XCUIElement {
        XCTAssertTrue(app.task("歯医者の予約").waitForExistence(timeout: 10))
        app.buttons["capture"].tap()
        let title = app.textFields["何をしますか？"]
        XCTAssertTrue(title.waitForExistence(timeout: 5))
        return title
    }

    func testCaptureStartsWithNoDateAndAddsAnUndatedTask() {
        let app = launchApp()
        let title = openCapture(app)
        XCTAssertTrue(app.segmentedControls.buttons["なし"].isSelected, "no date unless one is chosen")
        XCTAssertFalse(app.segmentedControls.buttons["予定"].exists, "no kind to choose without a date")
        title.typeText("電池を買う")
        app.navigationBars["新規タスク"].buttons["追加"].tap()
        let toastSeen = app.staticTexts["「電池を買う」を日付なしで追加"].waitForExistence(timeout: 10)
        if !toastSeen { screenshot("toast-missing") }
        scrollUntilHittable(app.task("電池を買う"), in: app, "the new task")
        XCTAssertGreaterThan(app.task("電池を買う").frame.minY, app.staticTexts["日付なし"].frame.minY)
        XCTAssertTrue(toastSeen, "the toast says it was added without a date")
    }

    func testChoosingADateRevealsDeadlineAndScheduledAndPutsTheTaskOnThatDay() {
        let app = launchApp()
        let title = openCapture(app)
        title.typeText("電話をかける")
        app.segmentedControls.buttons["明日"].tap()
        XCTAssertTrue(app.segmentedControls.buttons["期限"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.segmentedControls.buttons["期限"].isSelected, "期限 is the default kind")
        app.segmentedControls.buttons["予定"].tap()
        app.navigationBars["新規タスク"].buttons["追加"].tap()
        let toastSeen = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "予定で追加")).firstMatch
            .waitForExistence(timeout: 10)
        if !toastSeen { screenshot("toast-missing") }
        XCTAssertTrue(app.task("電話をかける").waitForExistence(timeout: 5))
        XCTAssertGreaterThan(app.task("電話をかける").frame.minY, app.staticTexts["明日"].frame.minY)
        if app.task("年末調整の書類").exists {
            XCTAssertLessThan(app.task("電話をかける").frame.minY, app.task("年末調整の書類").frame.minY)
        }
        XCTAssertTrue(toastSeen, "the toast says it was added as scheduled")
    }

    func testCancelLeavesTheAgendaUnchanged() {
        let app = launchApp()
        let title = openCapture(app)
        title.typeText("やめた用事")
        app.buttons["キャンセル"].tap()
        XCTAssertTrue(app.task("歯医者の予約").waitForExistence(timeout: 5))
        XCTAssertFalse(app.task("やめた用事").exists)
    }
}
