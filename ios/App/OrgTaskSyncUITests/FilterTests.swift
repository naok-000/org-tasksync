import XCTest

/// Narrowing the agenda by file and by tag, and clearing the filter.
final class FilterTests: XCTestCase {
    func testFilteringByFileKeepsThatFilesTasks() {
        let app = launchApp()
        XCTAssertTrue(app.task("歯医者の予約").waitForExistence(timeout: 10))
        app.chooseFile("work.org")
        XCTAssertTrue(app.fileChip.waitForExistence(timeout: 5))
        XCTAssertTrue(app.task("見積書を送る").exists)
        XCTAssertFalse(app.task("歯医者の予約").exists, "a home.org task is filtered out")
    }

    func testFilteringByTagKeepsTheTasksWithThatTag() {
        let app = launchApp()
        XCTAssertTrue(app.task("見積書を送る").waitForExistence(timeout: 10))
        app.chooseTag("健康")
        XCTAssertTrue(app.tagChip.waitForExistence(timeout: 5))
        XCTAssertTrue(app.task("歯医者の予約").exists)
        XCTAssertFalse(app.task("見積書を送る").exists, "a task without the tag is filtered out")
    }

    /// 年末調整の書類 is the one task with the tag #仕事 outside work.org.
    func testAFileAndATagCombineAndEachCapsuleClearsItsOwn() {
        let app = launchApp()
        XCTAssertTrue(app.task("歯医者の予約").waitForExistence(timeout: 10))
        app.chooseFile("work.org")
        app.chooseTag("仕事")
        XCTAssertTrue(app.fileChip.waitForExistence(timeout: 5))
        XCTAssertTrue(app.tagChip.exists)
        XCTAssertTrue(app.task("週報を書く").exists)
        XCTAssertFalse(app.task("年末調整の書類").exists, "the tag matches it, the file does not")
        XCTAssertFalse(app.task("歯医者の予約").exists)

        app.fileChip.tap()
        XCTAssertFalse(app.fileChip.exists)
        XCTAssertTrue(app.task("年末調整の書類").waitForExistence(timeout: 5), "the tag alone matches it")
        XCTAssertTrue(app.task("会議室を予約").exists)
        XCTAssertFalse(app.task("歯医者の予約").exists, "the tag filter alone still hides it")

        app.tagChip.tap()
        XCTAssertTrue(app.task("歯医者の予約").waitForExistence(timeout: 5))
    }

    func testShowAllClearsTheFilter() {
        let app = launchApp()
        XCTAssertTrue(app.task("歯医者の予約").waitForExistence(timeout: 10))
        app.chooseFile("work.org")
        XCTAssertTrue(app.fileChip.waitForExistence(timeout: 5))
        app.buttons["filter"].tap()
        app.buttons["filter.clear"].tap()
        XCTAssertTrue(app.task("歯医者の予約").waitForExistence(timeout: 5))
        XCTAssertFalse(app.fileChip.exists)
    }
}
