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

        // The region after the week comes last.
        app.scrollToBottom()
        XCTAssertTrue(app.laterRegion.exists, "the region after the week ends the agenda")
    }

    func testTasksBeyondTheWeekAndUndatedOnesAreInOneRegionThatStartsClosed() {
        let app = launchApp()
        XCTAssertTrue(app.task("歯医者の予約").waitForExistence(timeout: 10))
        scrollUntilHittable(app.laterRegion, in: app, "the later region")
        // Closed: the header is on screen and none of what it holds is. The
        // header is the last thing in the list, so a row it held would show.
        for title in ["出張の手配をする", "健康診断を受ける", "Rust の本を読む", "写真を整理する", "引っ越し先の候補を探す"] {
            XCTAssertFalse(app.task(title).exists, "\(title) shows while the region is closed")
        }
        app.laterRegion.tap()
        scrollUntilHittable(app.task("引っ越し先の候補を探す"), in: app, "the last undated task")
        // The later tasks by date, then 日付なし, then the undated ones.
        app.assertOrder([
            app.task("出張の手配をする"), app.task("健康診断を受ける"), app.staticTexts["日付なし"],
            app.task("Rust の本を読む"), app.task("写真を整理する"), app.task("引っ越し先の候補を探す"),
        ])
        // A later row shows its day, and the time when it has one; an undated row shows neither.
        let day = Calendar.current.dateComponents(
            [.month, .day], from: Calendar.current.date(byAdding: .day, value: 20, to: Date())!)
        XCTAssertTrue(app.hasRow("健康診断を受ける", showing: "\(day.month!)月\(day.day!)日"))
        XCTAssertTrue(app.hasRow("健康診断を受ける", showing: "09:30"))
        XCTAssertFalse(app.hasRow("Rust の本を読む", showing: "月"), "an undated row shows no day")
        // Closing it again takes the rows away.
        app.laterRegion.tap()
        XCTAssertTrue(app.task("Rust の本を読む").waitForNonExistence(timeout: 5))
    }

    func testARowShowsOnlyTheCircleTheTimeAndTheTitle() {
        let app = launchApp()
        XCTAssertTrue(app.task("歯医者の予約").waitForExistence(timeout: 10))
        XCTAssertTrue(app.doneCircle("歯医者の予約").exists, "a row starts with its circle")
        XCTAssertTrue(app.hasRow("歯医者の予約", showing: "10:00"), "a timed task shows its time")
        XCTAssertTrue(app.hasRow("会議室を予約", showing: "15:00"))
        XCTAssertFalse(
            app.list.descendants(matching: .any).matching(
                NSPredicate(format: "identifier == %@ AND label MATCHES %@", "row.週報を書く", ".*\\d{1,2}:\\d{2}.*")
            ).firstMatch.exists,
            "a task without a clock time shows no time")
        // Tags, priority, dates and repeats are for the detail screen, not the row.
        let overdue = Calendar.current.dateComponents(
            [.month, .day], from: Calendar.current.date(byAdding: .day, value: -2, to: Date())!)
        let hidden = [
            ("見積書を送る", ["#", "仕事", "メール", "A", "\(overdue.month!)月\(overdue.day!)日", "\(overdue.month!)/\(overdue.day!)"]),
            ("週報を書く", ["#", "仕事", "B", "+1w", "1w"]),
        ]
        for (title, texts) in hidden {
            let label = app.task(title).label
            for text in texts {
                XCTAssertFalse(label.contains(text), "\(title) shows \(text) on its row: \(label)")
            }
        }
        XCTAssertTrue(app.hasRow("会議室を予約", showing: "競合"), "a conflict is marked on its row")
    }
}
