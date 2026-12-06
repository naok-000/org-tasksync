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
        let toast = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "「週報を書く」を次回")).firstMatch
        XCTAssertTrue(toast.waitForExistence(timeout: 5), "the toast names the next date")
        XCTAssertFalse(app.buttons["元に戻す"].exists, "a repeating task did not leave the list")
        // A week later: the last dated section, above 日付なし.
        let nextWeek = Calendar.current.date(byAdding: .day, value: 7, to: Date())!
        XCTAssertTrue(app.staticTexts[app.dayText(nextWeek)].waitForExistence(timeout: 5))
        scrollUntilHittable(app.staticTexts["日付なし"], in: app, "the 日付なし section")
        XCTAssertTrue(app.task("週報を書く").exists)
        XCTAssertLessThan(app.task("週報を書く").frame.minY, app.staticTexts["日付なし"].frame.minY)
        if app.task("本を返す").exists {
            XCTAssertLessThan(app.task("本を返す").frame.minY, app.task("週報を書く").frame.minY)
        }
    }
}
