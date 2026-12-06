import XCTest

/// The agenda a user lands on: which sections there are and in what order,
/// and what a row shows.
final class AgendaTests: XCTestCase {
    func testSectionsRunFromOverdueToUndatedInOrder() {
        let app = launchApp()
        XCTAssertTrue(app.task("歯医者の予約").waitForExistence(timeout: 10))
        for header in ["期限切れ", "今日", "明日"] {
            XCTAssertTrue(app.staticTexts[header].exists, "section \(header)")
        }
        XCTAssertTrue(app.staticTexts[app.dayText(Date())].exists, "today shows its date")
        // Overdue by day, today by time then priority, then tomorrow.
        app.assertOrder([
            app.staticTexts["期限切れ"], app.task("見積書を送る"), app.task("ゴミ出し（資源）"),
            app.staticTexts["今日"], app.task("歯医者の予約"), app.task("会議室を予約"), app.task("週報を書く"),
            app.staticTexts["明日"], app.task("電球を買う"),
        ])
        // Which tasks the agenda leaves out is a rule of the core
        // (AgendaTests.testFinishedArchivedAndFarTasksAreLeftOut). It is not
        // checked here: rows off screen do not exist in the accessibility
        // tree, so an absence check here would pass even when the rule broke.

        scrollUntilHittable(app.staticTexts["日付なし"], in: app, "the 日付なし section")
        app.assertOrder(
            [
                app.staticTexts["日付なし"], app.task("Rust の本を読む"), app.task("写真を整理する"),
                app.task("引っ越し先の候補を探す"),
            ], atLeast: 3)
    }

    func testARowShowsOnlyTheCircleTheTimeAndTheTitle() {
        let app = launchApp()
        XCTAssertTrue(app.task("歯医者の予約").waitForExistence(timeout: 10))
        XCTAssertTrue(app.doneCircle("歯医者の予約").exists, "a row starts with its circle")
        XCTAssertTrue(app.hasRow("歯医者の予約", showing: "10:00"), "a timed task shows its time")
        XCTAssertTrue(app.hasRow("会議室を予約", showing: "15:00"))
        XCTAssertFalse(
            app.list.descendants(matching: .any).matching(
                NSPredicate(format: "label CONTAINS %@ AND label MATCHES %@", "週報を書く", ".*\\d{1,2}:\\d{2}.*")
            ).firstMatch.exists,
            "a task without a clock time shows no time")
        for text in ["#", "+1w", "締切"] {
            XCTAssertFalse(
                app.list.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", text)).firstMatch.exists,
                "no \(text) on a row")
        }
        XCTAssertTrue(app.hasRow("会議室を予約", showing: "競合"), "a conflict is marked on its row")
    }
}
