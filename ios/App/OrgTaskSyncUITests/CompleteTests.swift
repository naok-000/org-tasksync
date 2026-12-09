import XCTest

/// Marking a task done, taking it back, and completing a repeating task.
final class CompleteTests: XCTestCase {
    func testCompletingATaskTakesItOffTheAgendaAndUndoBringsItBack() {
        let app = launchApp()
        XCTAssertTrue(app.task("歯医者の予約").waitForExistence(timeout: 10))
        app.doneCircle("歯医者の予約").tap()
        XCTAssertTrue(app.buttons["元に戻す"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.task("歯医者の予約").exists)
        app.buttons["元に戻す"].tap()
        XCTAssertTrue(app.task("歯医者の予約").waitForExistence(timeout: 5))
    }

    func testCompletingARepeatingTaskKeepsItWithItsNextDate() {
        let app = launchApp()
        XCTAssertTrue(app.task("週報を書く").waitForExistence(timeout: 10))
        XCTAssertGreaterThan(app.task("週報を書く").frame.minY, app.staticTexts["今日"].frame.minY)
        app.doneCircle("週報を書く").tap()
        XCTAssertTrue(app.toast.waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["元に戻す"].exists, "a repeating task did not leave the list")
        // A week later: below every task of the week and above the region after it.
        scrollUntilHittable(app.laterRegion, in: app, "the later region")
        app.assertOrder([app.task("本を返す"), app.task("週報を書く"), app.laterRegion])
    }
}
