import XCTest

/// Opens every screen on the demo data, checks what it shows and keeps a
/// screenshot of it as an attachment. CI exports the attachments, one PNG per
/// screen and appearance (`<screen>-light`, `<screen>-dark`), and the agenda
/// at a large accessibility text size (`agenda-accessibility-light`).
///
/// The demo tasks are dated from the day the test runs: 見積書を送る is due
/// two days ago, 歯医者の予約 is today at 10:00, and so on (DemoStore.swift).
final class ScreenTests: XCTestCase {
    private var app: XCUIApplication!

    override func setUp() {
        continueAfterFailure = false
    }

    func testScreensInLightAppearance() {
        launch("light")
        tour("light")
    }

    func testScreensInDarkAppearance() {
        launch("dark")
        tour("dark")
    }

    func testAgendaAtAccessibilityTextSize() {
        launch(
            "light",
            "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityL")
        XCTAssertTrue(row("歯医者の予約").waitForExistence(timeout: 10))
        shoot("agenda-accessibility", "light")
    }

    func testTheFilterNarrowsTheList() {
        launch("light")
        XCTAssertTrue(row("歯医者の予約").waitForExistence(timeout: 10))
        XCTAssertTrue(row("見積書を送る").exists)
        chooseFilter("work.org")
        XCTAssertTrue(row("見積書を送る").waitForExistence(timeout: 5))
        XCTAssertFalse(row("歯医者の予約").exists, "a home.org task is filtered out")
        XCTAssertTrue(app.buttons["filter-chip.file"].exists)
        chooseFilter("#仕事")
        XCTAssertTrue(app.buttons["filter-chip.tag"].exists)
        XCTAssertTrue(row("週報を書く").exists)
        app.buttons["filter-chip.file"].tap()
        XCTAssertFalse(app.buttons["filter-chip.file"].exists)
        XCTAssertTrue(row("会議室を予約").exists)
        XCTAssertFalse(row("歯医者の予約").exists, "the tag filter alone still hides it")
        app.buttons["filter-chip.tag"].tap()
        XCTAssertTrue(row("歯医者の予約").waitForExistence(timeout: 5))
    }

    func testCaptureStartsWithNoDateAndAddsAnUndatedTask() {
        launch("light")
        XCTAssertTrue(row("歯医者の予約").waitForExistence(timeout: 10))
        app.buttons["capture"].tap()
        let title = app.textFields["capture-title"]
        XCTAssertTrue(title.waitForExistence(timeout: 5))
        XCTAssertTrue(app.segmentedControls.buttons["なし"].isSelected, "no date unless one is chosen")
        XCTAssertFalse(app.segmentedControls.buttons["予定"].exists, "no kind to choose without a date")
        title.typeText("電池を買う")
        app.buttons["capture-add"].tap()
        XCTAssertTrue(containing("「電池を買う」を日付なしで追加").waitForExistence(timeout: 5))
        let added = row("電池を買う")
        scrollTo(added)
        XCTAssertTrue(added.exists)
        XCTAssertGreaterThan(added.frame.minY, app.staticTexts["日付なし"].frame.minY)
    }

    func testQuickAddMakesAnUndatedTask() {
        launch("light")
        let field = app.textFields["quick-title"]
        XCTAssertTrue(field.waitForExistence(timeout: 10))
        field.tap()
        field.typeText("切手を買う")
        app.buttons["quick-send"].tap()
        XCTAssertTrue(containing("「切手を買う」を追加").waitForExistence(timeout: 5))
        scrollTo(row("切手を買う"))
        XCTAssertTrue(row("切手を買う").exists)
    }

    func testCompletingARepeatingTaskKeepsItWithItsNewDate() {
        launch("light")
        let weekly = row("週報を書く")
        XCTAssertTrue(weekly.waitForExistence(timeout: 10))
        let todayY = app.staticTexts["今日"].frame.minY
        XCTAssertGreaterThan(weekly.frame.minY, todayY)
        app.buttons["done.週報を書く"].tap()
        let toast = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "「週報を書く」を次回")).firstMatch
        XCTAssertTrue(toast.waitForExistence(timeout: 5), "the toast names the next date")
        XCTAssertFalse(app.buttons["元に戻す"].exists, "a repeating task did not leave the list")
        // A week later: the last dated section, above 日付なし.
        let next = Calendar.current.date(byAdding: .day, value: 7, to: Date())!
        XCTAssertTrue(app.staticTexts[dateText(next)].waitForExistence(timeout: 5))
        scrollTo(app.staticTexts["日付なし"])
        XCTAssertTrue(weekly.exists)
        XCTAssertLessThan(weekly.frame.minY, app.staticTexts["日付なし"].frame.minY)
        if row("本を返す").exists { XCTAssertLessThan(row("本を返す").frame.minY, weekly.frame.minY) }
    }

    func testCompletingATaskTakesItOffTheAgendaAndCanBeUndone() {
        launch("light")
        XCTAssertTrue(row("歯医者の予約").waitForExistence(timeout: 10))
        app.buttons["done.歯医者の予約"].tap()
        XCTAssertTrue(app.buttons["元に戻す"].waitForExistence(timeout: 5))
        XCTAssertFalse(row("歯医者の予約").exists)
        app.buttons["元に戻す"].tap()
        XCTAssertTrue(row("歯医者の予約").waitForExistence(timeout: 5))
    }

    // MARK: Screens

    private func tour(_ suffix: String) {
        agenda(suffix)
        filtered(suffix)
        taskDetail(suffix)
        conflict(suffix)
        capture(suffix)
        files(suffix)
        archive(suffix)
        syncSheet(suffix)
    }

    private func agenda(_ suffix: String) {
        XCTAssertTrue(row("歯医者の予約").waitForExistence(timeout: 10))
        for header in ["期限切れ", "今日", "明日"] {
            XCTAssertTrue(app.staticTexts[header].exists, header)
        }
        XCTAssertTrue(app.staticTexts[dateText(Date())].exists, "today shows its date")
        // Sections and rows in order: overdue by day, today by time then
        // priority, tomorrow, later days.
        assertOrder([
            app.staticTexts["期限切れ"], row("見積書を送る"), row("ゴミ出し（資源）"),
            app.staticTexts["今日"], row("歯医者の予約"), row("会議室を予約"), row("週報を書く"),
            app.staticTexts["明日"], row("電球を買う"),
        ])
        XCTAssertFalse(row("電気代を払う").exists, "DONE is not on the agenda")
        XCTAssertFalse(row("旧ブログを移行する").exists, "archived is not on the agenda")
        XCTAssertFalse(row("出張の手配をする").exists, "nine days away is beyond the week")
        // A row is the circle, the time when there is one, and the title.
        XCTAssertEqual(row("週報を書く").label, "週報を書く")
        XCTAssertTrue(row("歯医者の予約").label.contains("10:00"))
        XCTAssertTrue(row("会議室を予約").label.contains("15:00"))
        for text in ["#", "+1w", "締切"] {
            XCTAssertFalse(
                app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", text)).firstMatch.exists,
                "no \(text) on a row")
        }
        XCTAssertTrue(row("会議室を予約").label.contains("競合"), "a conflict is marked")
        shoot("agenda", suffix)

        scrollTo(app.staticTexts["日付なし"])
        assertOrder([
            app.staticTexts["日付なし"], row("Rust の本を読む"), row("写真を整理する"),
            row("引っ越し先の候補を探す"), row("牛乳を買う"),
        ])
        app.swipeDown()
        app.swipeDown()
    }

    private func filtered(_ suffix: String) {
        chooseFilter("work.org")
        chooseFilter("#仕事")
        XCTAssertTrue(app.buttons["filter-chip.file"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["filter-chip.tag"].exists)
        XCTAssertFalse(row("歯医者の予約").exists)
        shoot("agenda-filter", suffix)
        app.buttons["filter-chip.file"].tap()
        app.buttons["filter-chip.tag"].tap()
        XCTAssertTrue(row("歯医者の予約").waitForExistence(timeout: 5))
    }

    private func taskDetail(_ suffix: String) {
        row("見積書を送る").tap()
        XCTAssertTrue(app.navigationBars["タスク"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["期限"].exists)
        XCTAssertFalse(app.staticTexts["タイトルが端末ごとに違います"].exists)
        shoot("task-detail", suffix)
        back()
    }

    private func conflict(_ suffix: String) {
        row("会議室を予約").tap()
        XCTAssertTrue(app.staticTexts["タイトルが端末ごとに違います"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["第2会議室を予約"].exists, "the older value is listed")
        XCTAssertEqual(app.buttons.matching(identifier: "これにする").count, 2)
        shoot("task-detail-conflict", suffix)
        back()
    }

    private func capture(_ suffix: String) {
        app.buttons["capture"].tap()
        let title = app.textFields["capture-title"]
        XCTAssertTrue(title.waitForExistence(timeout: 5))
        XCTAssertTrue(app.segmentedControls.buttons["なし"].isSelected)
        title.typeText("電話をかける")
        app.segmentedControls.buttons["明日"].tap()
        XCTAssertTrue(app.segmentedControls.buttons["期限"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.segmentedControls.buttons["期限"].isSelected, "期限 is the default kind")
        shoot("capture", suffix)
        app.buttons["キャンセル"].tap()
    }

    private func files(_ suffix: String) {
        app.buttons["more"].tap()
        app.buttons["ファイル別"].tap()
        if !app.navigationBars["ファイル別"].waitForExistence(timeout: 5) { shoot("files-failure", suffix) }
        XCTAssertTrue(app.navigationBars["ファイル別"].exists)
        XCTAssertTrue(containing("ゴミ出し").waitForExistence(timeout: 5))
        XCTAssertTrue(containing("電気代を払う").exists, "finished tasks stay in the outline")
        shoot("files", suffix)
        scrollTo(containing("案件Aの対応"))
        XCTAssertTrue(containing("案件Aの対応").exists)
        XCTAssertTrue(containing("見積書を送る").exists, "children are disclosed")
        back()
    }

    private func archive(_ suffix: String) {
        app.buttons["more"].tap()
        app.buttons["アーカイブ"].tap()
        XCTAssertTrue(app.navigationBars["アーカイブ"].waitForExistence(timeout: 5))
        XCTAssertTrue(row("旧ブログを移行する").exists)
        XCTAssertFalse(row("歯医者の予約").exists)
        shoot("archive", suffix)
        back()
    }

    private func syncSheet(_ suffix: String) {
        app.buttons["sync"].tap()
        XCTAssertTrue(app.staticTexts["1件が未送信"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["最終同期"].exists)
        shoot("sync", suffix)
        app.buttons["今すぐ同期"].tap()
        XCTAssertTrue(app.staticTexts["同期済み"].waitForExistence(timeout: 5))
    }

    // MARK: Helpers

    private func launch(_ appearance: String, _ extra: String...) {
        app = XCUIApplication()
        app.launchArguments =
            ["-demo", "-appearance", appearance, "-AppleLanguages", "(ja)", "-AppleLocale", "ja_JP"]
            + extra
        app.launch()
    }

    /// The row of a task: its link, found by identifier whatever its type.
    private func row(_ title: String) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: "row.\(title)").firstMatch
    }

    /// Any element whose label contains the text.
    private func containing(_ text: String) -> XCUIElement {
        app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", text)).firstMatch
    }

    /// `12月6日（日）`, as the agenda writes a day.
    private func dateText(_ date: Date) -> String {
        let c = Calendar.current.dateComponents([.month, .day, .weekday], from: date)
        let names = ["日", "月", "火", "水", "木", "金", "土"]
        return "\(c.month!)月\(c.day!)日（\(names[c.weekday! - 1])）"
    }

    /// The elements that exist must run top to bottom in this order, and at
    /// least four of them must be on the screen.
    private func assertOrder(_ elements: [XCUIElement], line: UInt = #line) {
        let found = elements.filter { $0.exists }
        XCTAssertGreaterThanOrEqual(found.count, 4, line: line)
        let ys = found.map { $0.frame.minY }
        XCTAssertEqual(ys, ys.sorted(), "out of order: \(found.map(\.label))", line: line)
    }

    /// Swipes the list up until the element is on screen. The keyboard is
    /// put away first, and the swipe is on the list itself. Gives up with a
    /// screenshot of where it stopped.
    private func scrollTo(_ element: XCUIElement, line: UInt = #line) {
        if app.keyboards.count > 0 {
            app.tap()  // not on a control: ends editing
            if app.keyboards.count > 0, app.keyboards.buttons["Return"].exists { app.keyboards.buttons["Return"].tap() }
        }
        let list = app.collectionViews.firstMatch
        var tries = 0
        while !(element.exists && element.isHittable) && tries < 12 {
            (list.exists ? list : app).swipeUp()
            tries += 1
        }
        if !(element.exists && element.isHittable) { shoot("scroll-gave-up", "debug") }
    }

    /// Opens the filter menu and chooses the entry that starts with `name`.
    private func chooseFilter(_ name: String) {
        app.buttons["filter"].tap()
        let item = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", name)).firstMatch
        XCTAssertTrue(item.waitForExistence(timeout: 5), name)
        item.tap()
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
