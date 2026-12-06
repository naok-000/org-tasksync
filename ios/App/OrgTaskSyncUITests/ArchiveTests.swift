import XCTest

/// Archiving from the agenda and bringing a task back from アーカイブ, both by swipe.
final class ArchiveTests: XCTestCase {
    func testArchivedTasksAreListedApartFromTheAgenda() {
        step("1")
        let app = launchApp()
        step("2")
        XCTAssertTrue(app.task("歯医者の予約").waitForExistence(timeout: 10))
        step("3")
        app.openMenuEntry("アーカイブ")
        step("4")
        XCTAssertTrue(app.navigationBars["アーカイブ"].waitForExistence(timeout: 5))
        step("5")
        XCTAssertTrue(app.task("旧ブログを移行する").exists)
        // The archive holds one task, so the whole list is on screen.
        step("6")
        XCTAssertFalse(app.task("歯医者の予約").exists)
    }

    func testSwipingARowOnTheAgendaArchivesIt() {
        step("7")
        let app = launchApp()
        step("8")
        XCTAssertTrue(app.task("歯医者の予約").waitForExistence(timeout: 10))
        step("9")
        app.task("歯医者の予約").swipeLeft()
        step("10")
        app.buttons["アーカイブ"].tap()
        step("11")
        XCTAssertTrue(app.staticTexts["「歯医者の予約」をアーカイブ"].waitForExistence(timeout: 5))
        // The row was on the first screen, in the section it still would be in.
        step("12")
        XCTAssertTrue(app.task("歯医者の予約").waitForNonExistence(timeout: 3), "it left the agenda")
        step("13")
        app.openMenuEntry("アーカイブ")
        step("14")
        XCTAssertTrue(app.navigationBars["アーカイブ"].waitForExistence(timeout: 5))
        step("15")
        XCTAssertTrue(app.task("歯医者の予約").waitForExistence(timeout: 5))
    }

    func testSwipingAnArchivedRowBringsItBackToTheOutline() {
        step("16")
        let app = launchApp()
        step("17")
        XCTAssertTrue(app.task("歯医者の予約").waitForExistence(timeout: 10))
        step("18")
        app.openMenuEntry("アーカイブ")
        step("19")
        XCTAssertTrue(app.task("旧ブログを移行する").waitForExistence(timeout: 5))
        step("20")
        app.task("旧ブログを移行する").swipeLeft()
        step("21")
        app.buttons["戻す"].tap()
        step("22")
        XCTAssertTrue(app.staticTexts["アーカイブはありません"].waitForExistence(timeout: 5))
        step("23")
        app.goBack()
        step("24")
        app.openMenuEntry("ファイル別")
        step("25")
        XCTAssertTrue(app.navigationBars["ファイル別"].waitForExistence(timeout: 5))
        step("26")
        XCTAssertTrue(app.task("旧ブログを移行する").waitForExistence(timeout: 5), "it is in the outline again")
    }
}
