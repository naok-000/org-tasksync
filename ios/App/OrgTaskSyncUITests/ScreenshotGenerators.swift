import XCTest

/// Not tests of the app. These generate the screenshots CI uploads, and XCTest
/// only runs them because it runs every `test` method. What the screens do is
/// checked by the journey tests (`AgendaTests` and the others), not here.
///
/// One screenshot per screen and appearance, each method starting the app and
/// navigating to its screen itself, so one broken screen hides no other. CI
/// exports the attachments as `<screen>-<appearance>.png`, and the agenda at a
/// large accessibility text size as `agenda-accessibility-light.png`.
///
/// A method waits only until its screen is up, so a screen that does not load
/// still fails the run instead of producing an empty image.
final class ScreenshotGenerators: XCTestCase {
    func testAgendaLight() { agenda("light") }
    func testAgendaDark() { agenda("dark") }
    func testAgendaAtAccessibilityTextSize() {
        let app = launchApp(textSize: "UICTContentSizeCategoryAccessibilityL")
        XCTAssertTrue(app.task("歯医者の予約").waitForExistence(timeout: 10))
        screenshot("agenda-accessibility-light")
    }

    func testAgendaWithTheLaterRegionClosedLight() { laterClosed("light") }
    func testAgendaWithTheLaterRegionClosedDark() { laterClosed("dark") }
    func testAgendaWithTheLaterRegionOpenLight() { laterOpen("light") }
    func testAgendaWithTheLaterRegionOpenDark() { laterOpen("dark") }

    func testFilteredAgendaLight() { filtered("light") }
    func testFilteredAgendaDark() { filtered("dark") }
    func testCaptureWithADateLight() { capture("light") }
    func testCaptureWithADateDark() { capture("dark") }
    func testTaskDetailLight() { detail("light") }
    func testTaskDetailDark() { detail("dark") }
    func testTaskDetailWithAConflictLight() { conflict("light") }
    func testTaskDetailWithAConflictDark() { conflict("dark") }
    func testFilesLight() { files("light") }
    func testFilesDark() { files("dark") }
    func testArchiveLight() { archive("light") }
    func testArchiveDark() { archive("dark") }
    func testSyncSheetLight() { sync("light") }
    func testSyncSheetDark() { sync("dark") }

    /// The app icon as the home screen shows it, in the simulator's own
    /// appearance.
    func testHomeScreen() {
        _ = launchApp()
        XCUIDevice.shared.press(.home)
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        XCTAssertTrue(
            springboard.icons["Org TaskSync"].waitForExistence(timeout: 10),
            "the home screen did not show the app")
        screenshot("home")
    }

    private func start(_ appearance: String) -> XCUIApplication {
        let app = launchApp(appearance: appearance)
        XCTAssertTrue(app.task("歯医者の予約").waitForExistence(timeout: 10), "the agenda did not load")
        return app
    }

    private func agenda(_ appearance: String) {
        _ = start(appearance)
        screenshot("agenda-\(appearance)")
    }

    private func laterClosed(_ appearance: String) {
        let app = start(appearance)
        scrollUntilHittable(app.laterRegion, in: app, "the header of the later region")
        screenshot("agenda-later-closed-\(appearance)")
    }

    private func laterOpen(_ appearance: String) {
        let app = start(appearance)
        app.toggleLaterRegion(self)
        scrollUntilHittable(app.task("引っ越し先の候補を探す"), in: app, "the end of the region")
        screenshot("agenda-later-open-\(appearance)")
    }

    private func filtered(_ appearance: String) {
        let app = start(appearance)
        app.chooseFile("work.org")
        app.chooseTag("仕事")
        XCTAssertTrue(app.tagChip.waitForExistence(timeout: 5))
        screenshot("agenda-filter-\(appearance)")
    }

    private func capture(_ appearance: String) {
        let app = start(appearance)
        app.buttons["capture"].tap()
        let title = app.textFields["capture-title"]
        XCTAssertTrue(title.waitForExistence(timeout: 5))
        title.typeText("電話をかける")
        app.segmentedControls.buttons["明日"].tap()
        XCTAssertTrue(app.segmentedControls.buttons["期限"].waitForExistence(timeout: 5))
        screenshot("capture-\(appearance)")
    }

    private func detail(_ appearance: String) {
        let app = start(appearance)
        app.task("見積書を送る").tap()
        XCTAssertTrue(app.navigationBars["タスク"].waitForExistence(timeout: 5))
        screenshot("task-detail-\(appearance)")
    }

    private func conflict(_ appearance: String) {
        let app = start(appearance)
        app.task("会議室を予約").tap()
        XCTAssertTrue(app.staticTexts["タイトルが端末ごとに違います"].waitForExistence(timeout: 5))
        screenshot("task-detail-conflict-\(appearance)")
    }

    private func files(_ appearance: String) {
        let app = start(appearance)
        app.openMenuEntry("ファイル別")
        XCTAssertTrue(app.navigationBars["ファイル別"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.task("ゴミ出し（資源）").waitForExistence(timeout: 5))
        screenshot("files-\(appearance)")
    }

    private func archive(_ appearance: String) {
        let app = start(appearance)
        app.openMenuEntry("アーカイブ")
        XCTAssertTrue(app.navigationBars["アーカイブ"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.task("旧ブログを移行する").waitForExistence(timeout: 5))
        screenshot("archive-\(appearance)")
    }

    private func sync(_ appearance: String) {
        let app = start(appearance)
        app.buttons["sync"].tap()
        XCTAssertTrue(app.staticTexts["1件が未送信"].waitForExistence(timeout: 5))
        screenshot("sync-\(appearance)")
    }
}
