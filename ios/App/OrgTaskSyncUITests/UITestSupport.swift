import XCTest

/// What every journey and screenshot test shares: launching the app on the
/// demo data, finding a task as a user reads it, scrolling to it, and keeping
/// a screenshot.
///
/// The demo tasks are dated from the day the test runs: 見積書を送る is due
/// two days ago, 歯医者の予約 is today at 10:00, and so on (DemoStore.swift).
extension XCTestCase {
    /// Starts the app fresh in Japanese on the demo data.
    func launchApp(
        appearance: String = "light", textSize: String? = nil
    ) -> XCUIApplication {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments =
            ["-demo", "-appearance", appearance, "-AppleLanguages", "(ja)", "-AppleLocale", "ja_JP"]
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

    /// Marks a step in the CI log, whose lines carry a timestamp, so a slow
    /// step shows as a gap between two marks.
    func step(_ name: String) {
        print("STEP \(name)")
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

    /// A task's row, found by the title the user reads. A row is one button in
    /// the list whose label holds the title (and its time or conflict mark),
    /// so only the list's buttons are searched, not every element, and a toast
    /// naming the task is not taken for it.
    func task(_ title: String) -> XCUIElement {
        list.buttons.matching(NSPredicate(format: "label CONTAINS %@", title)).firstMatch
    }

    /// Whether a row's label, as VoiceOver reads it, holds the text (its time,
    /// or the conflict mark).
    func hasRow(_ title: String, showing text: String) -> Bool {
        let row = task(title)
        return row.exists && row.label.contains(text)
    }

    /// The circle of a task: it has no text, so the row's title names it.
    func doneCircle(_ title: String) -> XCUIElement { buttons["done.\(title)"] }

    /// Opens the filter menu and chooses the entry that starts with `name`.
    func chooseFilter(_ name: String) {
        buttons["filter"].tap()
        let item = buttons.matching(NSPredicate(format: "label BEGINSWITH %@", name)).firstMatch
        XCTAssertTrue(item.waitForExistence(timeout: 3), "filter menu entry \(name)")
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

    /// The elements on screen must run top to bottom in this order, and at
    /// least `atLeast` of them must be on screen. Elements scrolled out of
    /// the list do not exist and are skipped, so this proves order only among
    /// the ones found; the rules themselves are the core's tests.
    func assertOrder(_ elements: [XCUIElement], atLeast: Int = 4, line: UInt = #line) {
        let found = elements.filter { $0.exists }
        XCTAssertGreaterThanOrEqual(found.count, atLeast, "too few of the elements are on screen", line: line)
        let ys = found.map { $0.frame.minY }
        XCTAssertEqual(ys, ys.sorted(), "out of order: \(found.map(\.label))", line: line)
    }

    /// Swipes to the bottom of the agenda, so its last section is on screen.
    func scrollToEnd() {
        for _ in 0..<3 { list.swipeUp(velocity: .fast) }
    }
}
