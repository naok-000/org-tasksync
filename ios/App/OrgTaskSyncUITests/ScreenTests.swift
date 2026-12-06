import XCTest

/// Opens every screen on the demo data, checks what it shows and keeps a
/// screenshot of it as an attachment. CI exports the attachments, one PNG per
/// screen and appearance (`<screen>-light`, `<screen>-dark`).
final class ScreenTests: XCTestCase {
    private var app: XCUIApplication!

    override func setUp() {
        continueAfterFailure = false
    }

    func testScreensInLightAppearance() {
        tour("light")
    }

    func testScreensInDarkAppearance() {
        tour("dark")
    }

    private func tour(_ suffix: String) {
        app = XCUIApplication()
        app.launchArguments = ["-demo", "-appearance", suffix]
        app.launch()

        agenda(suffix)
        taskDetail(suffix)
        conflict(suffix)
        tasks(suffix)
        archived(suffix)
        capture(suffix)
        settings(suffix)
    }

    // MARK: Screens

    private func agenda(_ suffix: String) {
        for header in ["Overdue", "Today", "Tomorrow"] {
            XCTAssertTrue(app.staticTexts[header].waitForExistence(timeout: 10), header)
        }
        // Date order: overdue first, then today by time, tomorrow, later.
        let expected = [
            "Fix the flaky sync test", "Submit expense report", "Prepare release notes",
            "Review pull requests", "Buy groceries", "Update the changelog",
            "Plan the offsite", "Renew passport",
        ]
        let found = expected.filter { app.staticTexts[$0].exists }
        XCTAssertGreaterThanOrEqual(found.count, 5)
        let ys = found.map { app.staticTexts[$0].frame.minY }
        XCTAssertEqual(ys, ys.sorted(), "agenda rows are out of order: \(found)")
        XCTAssertEqual(found.first, expected.first)
        XCTAssertFalse(app.staticTexts["Pay the electricity bill"].exists, "DONE is not on the agenda")
        XCTAssertFalse(app.staticTexts["Redesign the old website"].exists, "archived is not on the agenda")
        shoot("agenda", suffix)
    }

    private func taskDetail(_ suffix: String) {
        app.staticTexts["Prepare release notes"].tap()
        XCTAssertTrue(app.navigationBars["Task"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["Scheduled"].exists)
        XCTAssertTrue(app.staticTexts["Conflict in Title"].exists == false)
        shoot("task-detail", suffix)
        back()
    }

    private func conflict(_ suffix: String) {
        // The title shows the newest edit; the other device's stays as a conflict.
        reveal(app.staticTexts["Plan the offsite"])
        app.staticTexts["Plan the offsite"].tap()
        XCTAssertTrue(app.staticTexts["Conflict in Title"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["Plan team offsite"].exists, "the older value is listed")
        XCTAssertTrue(app.staticTexts["Plan the offsite"].exists, "the shown value is listed")
        XCTAssertEqual(app.buttons.matching(identifier: "Keep this").count, 2)
        shoot("task-detail-conflict", suffix)
        back()
    }

    private func tasks(_ suffix: String) {
        app.tabBars.buttons["Tasks"].tap()
        XCTAssertTrue(app.navigationBars["Tasks"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["Ship version 2.0"].exists)
        XCTAssertTrue(app.staticTexts["Prepare release notes"].exists, "children are disclosed")
        shoot("tasks", suffix)
        app.swipeUp()
        XCTAssertTrue(app.staticTexts["Archived"].exists)
        shoot("tasks-end", suffix)
    }

    private func archived(_ suffix: String) {
        app.staticTexts["Archived"].tap()
        XCTAssertTrue(app.staticTexts["Redesign the old website"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.staticTexts["Buy groceries"].exists)
        shoot("archived", suffix)
        back()
    }

    private func capture(_ suffix: String) {
        app.buttons["Capture"].tap()
        XCTAssertTrue(app.navigationBars["New Task"].waitForExistence(timeout: 5))
        let title = app.textFields["Title"]
        title.tap()
        title.typeText("Call the plumber")
        shoot("capture", suffix)
        app.buttons["Cancel"].tap()
    }

    private func settings(_ suffix: String) {
        app.tabBars.buttons["Settings"].tap()
        XCTAssertTrue(app.navigationBars["Settings"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["Edits not sent"].exists)
        XCTAssertTrue(app.staticTexts["Last sync"].exists)
        shoot("settings", suffix)
    }

    // MARK: Helpers

    private func reveal(_ element: XCUIElement) {
        var tries = 0
        while !element.exists && tries < 5 {
            app.swipeUp()
            tries += 1
        }
    }

    private func back() {
        app.navigationBars.buttons.element(boundBy: 0).tap()
    }

    private func shoot(_ screen: String, _ suffix: String) {
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = "\(screen)-\(suffix)"
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
