import XCTest

/// The capture sheet: no date unless one is chosen, and the kind of date.
final class CaptureTests: XCTestCase {
    private func openCapture(_ app: XCUIApplication) -> XCUIElement {
        XCTAssertTrue(app.task("歯医者の予約").waitForExistence(timeout: 10))
        app.buttons["capture"].tap()
        let title = app.textFields["capture-title"]
        XCTAssertTrue(title.waitForExistence(timeout: 5))
        return title
    }

    func testCaptureStartsWithNoDateAndAddsAnUndatedTask() {
        let app = launchApp()
        let title = openCapture(app)
        XCTAssertTrue(app.segmentedControls.buttons["なし"].isSelected, "no date unless one is chosen")
        XCTAssertFalse(app.segmentedControls.buttons["予定"].exists, "no kind to choose without a date")
        title.typeText("電池を買う")
        app.buttons["capture-add"].tap()
        app.toggleLaterRegion(self)
        scrollUntilHittable(app.task("電池を買う"), in: app, "the new task")
        XCTAssertGreaterThan(app.task("電池を買う").frame.minY, app.staticTexts["日付なし"].frame.minY)
    }

    func testChoosingADateRevealsDeadlineAndScheduledAndSavesTheChosenKindOnThatDay() {
        let app = launchApp()
        let title = openCapture(app)
        title.typeText("電話をかける")
        app.segmentedControls.buttons["明日"].tap()
        XCTAssertTrue(app.segmentedControls.buttons["期限"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.segmentedControls.buttons["期限"].isSelected, "期限 is the default kind")
        app.segmentedControls.buttons["予定"].tap()
        app.buttons["capture-add"].tap()
        XCTAssertTrue(app.task("電話をかける").waitForExistence(timeout: 10))
        XCTAssertGreaterThan(app.task("電話をかける").frame.minY, app.staticTexts["明日"].frame.minY)
        if app.task("年末調整の書類").exists {
            XCTAssertLessThan(app.task("電話をかける").frame.minY, app.task("年末調整の書類").frame.minY)
        }
        // The saved task has a scheduled date and no deadline.
        app.task("電話をかける").tap()
        XCTAssertTrue(app.element("detail-title").waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["add-date.deadline"].exists, "no deadline was saved")
        XCTAssertFalse(app.buttons["add-date.scheduled"].exists, "a scheduled date was saved")
    }

    func testCancelLeavesTheAgendaUnchanged() {
        let app = launchApp()
        let title = openCapture(app)
        title.typeText("やめた用事")
        app.buttons["キャンセル"].tap()
        XCTAssertTrue(app.task("歯医者の予約").waitForExistence(timeout: 5))
        // A task without a date would sit in the region after the week.
        app.toggleLaterRegion(self)
        app.scrollToBottom()
        XCTAssertTrue(app.task("Rust の本を読む").exists, "the end of the agenda is on screen")
        XCTAssertFalse(app.task("やめた用事").exists)
        XCTAssertFalse(app.toast.exists)
    }
}
