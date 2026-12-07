import XCTest

/// What every journey and screenshot test shares: launching the app on the
/// demo data, finding a task as a user reads it, scrolling to it, and keeping
/// a screenshot.
///
/// The demo tasks are dated from the day the test runs: 見積書を送る is due
/// two days ago, 歯医者の予約 is today at 10:00, and so on (DemoStore.swift).
extension XCTestCase {
    /// Starts the app fresh in Japanese on the demo data. A toast stays for a
    /// minute, so a slow runner still finds it.
    func launchApp(
        appearance: String = "light", textSize: String? = nil
    ) -> XCUIApplication {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments =
            [
                "-demo", "-appearance", appearance, "-toastSeconds", "60",
                "-AppleLanguages", "(ja)", "-AppleLocale", "ja_JP",
            ]
            + (textSize.map { ["-UIPreferredContentSizeCategoryName", $0] } ?? [])
        app.launch()
        return app
    }

    /// Swipes the list up until the element can be tapped. The keyboard is put
    /// away first. When it gives up it keeps a screenshot and fails, naming
    /// what it was looking for.
    func scrollUntilHittable(_ element: XCUIElement, in app: XCUIApplication, _ what: String) {
        if app.keyboards.count > 0, app.staticTexts["アジェンダ"].exists {
            // The large title is no control; tapping it ends editing.
            app.staticTexts["アジェンダ"].tap()
        }
        var swipes = 0
        while !(element.exists && element.isHittable) && swipes < 12 {
            app.list.swipeUp()
            swipes += 1
        }
        if !(element.exists && element.isHittable) {
            screenshot("scroll-gave-up")
            XCTFail("gave up scrolling to \(what) after \(swipes) swipes")
        }
    }

    func screenshot(_ name: String) {
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}

extension XCUIApplication {
    /// The screen's list.
    var list: XCUIElement { collectionViews.firstMatch }

    /// A task's row, found by the title the user reads. It is looked for in
    /// the list only, so a toast naming the task is not taken for it.
    func task(_ title: String) -> XCUIElement {
        list.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", title)).firstMatch
    }

    /// Whether a row shows the title together with the other text.
    func hasRow(_ title: String, showing text: String) -> Bool {
        list.descendants(matching: .any).matching(
            NSPredicate(format: "label CONTAINS %@ AND label CONTAINS %@", title, text)
        ).firstMatch.exists
    }

    /// The circle of a task: it has no text, so the row's title names it.
    func doneCircle(_ title: String) -> XCUIElement { buttons["done.\(title)"] }

    /// Opens the filter menu and chooses the entry that starts with `name`.
    func chooseFilter(_ name: String) {
        buttons["filter"].tap()
        let item = buttons.matching(NSPredicate(format: "label BEGINSWITH %@", name)).firstMatch
        XCTAssertTrue(item.waitForExistence(timeout: 5), "filter menu entry \(name)")
        item.tap()
    }

    /// The capsule under the title that clears a filter, as VoiceOver names it.
    func filterCapsule(_ name: String) -> XCUIElement { buttons["\(name)の絞り込みを解除"] }

    /// Opens an entry of the ⋯ menu.
    func openMenuEntry(_ name: String) {
        buttons["more"].tap()
        buttons[name].tap()
    }

    func goBack() { navigationBars.buttons.element(boundBy: 0).tap() }

    /// `12月6日（日）`, as the agenda writes a day.
    func dayText(_ date: Date) -> String {
        let c = Calendar.current.dateComponents([.month, .day, .weekday], from: date)
        let names = ["日", "月", "火", "水", "木", "金", "土"]
        return "\(c.month!)月\(c.day!)日（\(names[c.weekday! - 1])）"
    }

    /// The elements that exist must run top to bottom in this order, and at
    /// least `atLeast` of them must be on the screen.
    func assertOrder(_ elements: [XCUIElement], atLeast: Int = 4, line: UInt = #line) {
        let found = elements.filter { $0.exists }
        XCTAssertGreaterThanOrEqual(found.count, atLeast, "too few of the elements are on screen", line: line)
        let ys = found.map { $0.frame.minY }
        XCTAssertEqual(ys, ys.sorted(), "out of order: \(found.map(\.label))", line: line)
    }
}
