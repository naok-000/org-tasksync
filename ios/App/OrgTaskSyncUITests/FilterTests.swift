import XCTest

/// Narrowing the agenda by file and by tag, and clearing the filter.
final class FilterTests: XCTestCase {
    func testFilteringByFileKeepsThatFilesTasks() {
        let app = launchApp()
        XCTAssertTrue(app.task("歯医者の予約").waitForExistence(timeout: 10))
        app.chooseFilter("work.org")
        XCTAssertTrue(app.filterCapsule("work.org").waitForExistence(timeout: 5))
        XCTAssertTrue(app.task("見積書を送る").exists)
        XCTAssertFalse(app.task("歯医者の予約").exists, "a home.org task is filtered out")
    }

    func testFilteringByTagKeepsTheTasksWithThatTag() {
        let app = launchApp()
        XCTAssertTrue(app.task("見積書を送る").waitForExistence(timeout: 10))
        app.chooseFilter("#健康")
        XCTAssertTrue(app.filterCapsule("#健康").waitForExistence(timeout: 5))
        XCTAssertTrue(app.task("歯医者の予約").exists)
        XCTAssertFalse(app.task("見積書を送る").exists, "a task without the tag is filtered out")
    }

    func testAFileAndATagCombineAndEachCapsuleClearsItsOwn() {
        let app = launchApp()
        XCTAssertTrue(app.task("歯医者の予約").waitForExistence(timeout: 10))
        app.chooseFilter("work.org")
        app.chooseFilter("#仕事")
        XCTAssertTrue(app.filterCapsule("work.org").waitForExistence(timeout: 5))
        XCTAssertTrue(app.filterCapsule("#仕事").exists)
        XCTAssertTrue(app.task("週報を書く").exists)
        XCTAssertFalse(app.task("歯医者の予約").exists)

        app.filterCapsule("work.org").tap()
        XCTAssertFalse(app.filterCapsule("work.org").exists)
        XCTAssertTrue(app.task("会議室を予約").exists)
        XCTAssertFalse(app.task("歯医者の予約").exists, "the tag filter alone still hides it")

        app.filterCapsule("#仕事").tap()
        XCTAssertTrue(app.task("歯医者の予約").waitForExistence(timeout: 5))
    }

    func testShowAllClearsTheFilter() {
        let app = launchApp()
        XCTAssertTrue(app.task("歯医者の予約").waitForExistence(timeout: 10))
        app.chooseFilter("work.org")
        XCTAssertTrue(app.filterCapsule("work.org").waitForExistence(timeout: 5))
        app.buttons["filter"].tap()
        app.buttons["すべて表示"].tap()
        XCTAssertTrue(app.task("歯医者の予約").waitForExistence(timeout: 5))
        XCTAssertFalse(app.filterCapsule("work.org").exists)
    }
}
