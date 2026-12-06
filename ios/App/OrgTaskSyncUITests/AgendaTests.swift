import XCTest

/// The agenda a user lands on. The rules (which sections, their order, what is
/// left out) are tested in the Swift core (`TaskSyncCoreTests/AgendaTests`);
/// these tests only prove the screen shows what the core computed.
final class AgendaTests: XCTestCase {
    func testTheScreenShowsTheSectionsAndRowsInTheCoresOrder() {
        let app = launchApp()
        XCTAssertTrue(app.task("歯医者の予約").waitForExistence(timeout: 10))
        XCTAssertTrue(app.staticTexts[app.dayText(Date())].exists, "today shows its date")
        app.assertOrder([
            app.staticTexts["期限切れ"], app.task("見積書を送る"),
            app.staticTexts["今日"], app.task("歯医者の予約"),
            app.staticTexts["明日"], app.task("電球を買う"),
        ], atLeast: 6)
    }

    func testARowShowsOnlyTheCircleTheTimeAndTheTitle() {
        let app = launchApp()
        XCTAssertTrue(app.task("歯医者の予約").waitForExistence(timeout: 10))
        XCTAssertTrue(app.doneCircle("歯医者の予約").exists, "a row starts with its circle")
        XCTAssertTrue(app.hasRow("歯医者の予約", showing: "10:00"), "a timed task shows its time")
        XCTAssertTrue(app.hasRow("会議室を予約", showing: "15:00"))
        XCTAssertTrue(app.hasRow("会議室を予約", showing: "競合"), "a conflict is marked on its row")
        // These rows carry a tag or a date in the data, and are on screen: the
        // label is the title alone, with no time, tag, repeater or deadline.
        XCTAssertEqual(app.task("見積書を送る").label, "見積書を送る")
        XCTAssertEqual(app.task("週報を書く").label, "週報を書く")
    }
}
