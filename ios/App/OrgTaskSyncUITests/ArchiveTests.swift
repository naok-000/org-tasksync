import XCTest

/// Archiving from the agenda and bringing a task back from アーカイブ, both by swipe.
final class ArchiveTests: XCTestCase {
    func testArchivedTasksAreListedApartFromTheAgenda() {
        let app = launchApp()
        XCTAssertTrue(app.task("歯医者の予約").waitForExistence(timeout: 10))
        app.openMenuEntry("アーカイブ")
        XCTAssertTrue(app.navigationBars["アーカイブ"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.task("旧ブログを移行する").exists)
        // The archive holds one task, so the whole list is on screen.
        XCTAssertFalse(app.task("歯医者の予約").exists)
    }

    func testSwipingARowOnTheAgendaArchivesIt() {
        let app = launchApp()
        XCTAssertTrue(app.task("歯医者の予約").waitForExistence(timeout: 10))
        app.task("歯医者の予約").swipeLeft()
        app.buttons["アーカイブ"].tap()
        XCTAssertTrue(app.staticTexts["「歯医者の予約」をアーカイブ"].waitForExistence(timeout: 5))
        // The row was on the first screen, in the section it still would be in.
        XCTAssertTrue(app.task("歯医者の予約").waitForNonExistence(timeout: 3), "it left the agenda")
        app.openMenuEntry("アーカイブ")
        XCTAssertTrue(app.navigationBars["アーカイブ"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.task("歯医者の予約").waitForExistence(timeout: 5))
    }

    func testSwipingAnArchivedRowBringsItBackToTheOutline() {
        let app = launchApp()
        XCTAssertTrue(app.task("歯医者の予約").waitForExistence(timeout: 10))
        app.openMenuEntry("アーカイブ")
        XCTAssertTrue(app.task("旧ブログを移行する").waitForExistence(timeout: 5))
        app.task("旧ブログを移行する").swipeLeft()
        app.buttons["戻す"].tap()
        XCTAssertTrue(app.staticTexts["アーカイブはありません"].waitForExistence(timeout: 5))
        app.goBack()
        app.openMenuEntry("ファイル別")
        XCTAssertTrue(app.navigationBars["ファイル別"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.task("旧ブログを移行する").waitForExistence(timeout: 5), "it is in the outline again")
    }
}
