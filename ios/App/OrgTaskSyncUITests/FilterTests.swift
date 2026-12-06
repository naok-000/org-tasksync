import XCTest

/// The filter menu and capsules. Which tasks a file or tag keeps is tested in
/// the Swift core (`AgendaTests.testFilterByFileTagAndBoth`); these tests prove
/// that a menu choice reaches the core and its answer is shown.
///
/// Every list below is short once filtered (at most three rows and their
/// headers), so it is fully on screen and an absent row is really absent.
final class FilterTests: XCTestCase {
    func testChoosingAFileNarrowsTheListAndShowAllClearsIt() {
        let app = launchApp()
        XCTAssertTrue(app.task("歯医者の予約").waitForExistence(timeout: 10))
        app.chooseFilter("work.org")
        XCTAssertTrue(app.filterCapsule("work.org").waitForExistence(timeout: 5))
        XCTAssertTrue(app.task("見積書を送る").exists)
        XCTAssertTrue(app.task("歯医者の予約").waitForNonExistence(timeout: 3), "a home.org task is filtered out")

        app.buttons["filter"].tap()
        app.buttons["すべて表示"].tap()
        XCTAssertTrue(app.task("歯医者の予約").waitForExistence(timeout: 5))
        XCTAssertFalse(app.filterCapsule("work.org").exists)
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
        XCTAssertTrue(app.filterCapsule("work.org").waitForNonExistence(timeout: 3))
        XCTAssertTrue(app.filterCapsule("#仕事").exists, "the tag stays")
        XCTAssertFalse(app.task("歯医者の予約").exists, "the tag filter alone still hides it")

        app.filterCapsule("#仕事").tap()
        XCTAssertTrue(app.task("歯医者の予約").waitForExistence(timeout: 5))
    }
}
