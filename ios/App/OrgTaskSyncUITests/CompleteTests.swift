import XCTest

/// Marking a task done, taking it back, and completing a repeating task.
final class CompleteTests: XCTestCase {
    func testCompletingATaskTakesItOffTheAgendaAndUndoBringsItBack() {
        let app = launchApp()
        XCTAssertTrue(app.task("歯医者の予約").waitForExistence(timeout: 10))
        app.doneCircle("歯医者の予約").tap()
        XCTAssertTrue(app.buttons["元に戻す"].waitForExistence(timeout: 5))
        // The row was on the first screen, in the section it still would be in.
        XCTAssertTrue(app.task("歯医者の予約").waitForNonExistence(timeout: 3), "it left the agenda")
        app.buttons["元に戻す"].tap()
        XCTAssertTrue(app.task("歯医者の予約").waitForExistence(timeout: 5))
    }

    func testCompletingARepeatingTaskKeepsItWithItsNextDate() {
        let app = launchApp()
        XCTAssertTrue(app.task("週報を書く").waitForExistence(timeout: 10))
        app.doneCircle("週報を書く").tap()
        let toast = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "「週報を書く」を次回")).firstMatch
        XCTAssertTrue(toast.waitForExistence(timeout: 5), "the toast names the next date")
        XCTAssertFalse(app.buttons["元に戻す"].exists, "a repeating task has no undo here")
        // A week later: the last dated section, above 日付なし.
        let nextWeek = Calendar.current.date(byAdding: .day, value: 7, to: Date())!
        scrollUntilHittable(app.task("週報を書く"), in: app, "the repeating task under its new day")
        XCTAssertTrue(app.staticTexts[app.dayText(nextWeek)].exists, "its new day has a section")
        // The new date itself is the core's (RepeatTests); the screen shows the section for it.
        app.assertOrder([app.staticTexts[app.dayText(nextWeek)], app.task("週報を書く")], atLeast: 2)
    }
}
