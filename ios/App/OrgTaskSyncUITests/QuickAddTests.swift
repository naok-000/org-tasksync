import XCTest

/// The quick-add bar at the bottom of the agenda.
final class QuickAddTests: XCTestCase {
    func testQuickAddMakesAnUndatedTask() {
        let app = launchApp()
        let field = app.textFields["quick-title"]
        XCTAssertTrue(field.waitForExistence(timeout: 10))
        field.tap()
        field.typeText("切手を買う")
        app.buttons["quick-send"].tap()
        // An undated task sits in the region after the week, which starts closed.
        app.toggleLaterRegion(self)
        scrollUntilHittable(app.task("切手を買う"), in: app, "the new task")
        XCTAssertGreaterThan(app.task("切手を買う").frame.minY, app.staticTexts["日付なし"].frame.minY)
    }
}
