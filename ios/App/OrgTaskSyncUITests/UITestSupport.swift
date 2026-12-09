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

    /// A task's row, found by its identifier `row.<title>`: the whole title,
    /// so `会議室を予約` is not taken for `第2会議室を予約`. It is looked for in
    /// the list only, so a toast naming the task is not taken for it.
    func task(_ title: String) -> XCUIElement { list.descendants(matching: .any).matching(identifier: "row.\(title)").firstMatch }

    /// Whether a row shows the title together with the other text.
    func hasRow(_ title: String, showing text: String) -> Bool {
        list.descendants(matching: .any).matching(
            NSPredicate(format: "identifier == %@ AND label CONTAINS %@", "row.\(title)", text)
        ).firstMatch.exists
    }

    /// The element with this accessibility identifier, wherever it is.
    func element(_ id: String) -> XCUIElement { descendants(matching: .any).matching(identifier: id).firstMatch }

    /// The toast under the agenda. Its text is not checked: the tests look at
    /// what the action did.
    var toast: XCUIElement { element("toast") }

    /// How many conflict candidates the task detail offers to keep.
    var candidateButtons: Int {
        buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "choose.")).count
    }

    /// The circle of a task: it has no text, so the row's title names it.
    func doneCircle(_ title: String) -> XCUIElement { buttons["done.\(title)"] }

    /// Opens the filter menu and chooses a file.
    func chooseFile(_ name: String) { chooseFilter("filter.file.\(name)") }

    /// Opens the filter menu and chooses a tag, given without the `#`.
    func chooseTag(_ name: String) { chooseFilter("filter.tag.\(name)") }

    private func chooseFilter(_ id: String) {
        buttons["filter"].tap()
        let item = buttons[id]
        XCTAssertTrue(item.waitForExistence(timeout: 5), "filter menu entry \(id)")
        item.tap()
    }

    /// The capsule under the title that clears the file filter.
    var fileChip: XCUIElement { buttons["filter-chip.file"] }

    /// The capsule under the title that clears the tag filter.
    var tagChip: XCUIElement { buttons["filter-chip.tag"] }

    /// The header of the region after the week, which holds the tasks dated
    /// further ahead and the undated ones. It starts closed.
    var laterRegion: XCUIElement { buttons["later-region"] }

    /// Scrolls to the region's header and taps it.
    func toggleLaterRegion(_ test: XCTestCase) {
        test.scrollUntilHittable(laterRegion, in: self, "the header of the later region")
        laterRegion.tap()
    }

    /// Swipes the list up to its end, where the region after the week is.
    func scrollToBottom() {
        for _ in 0..<4 { list.swipeUp() }
    }

    /// Opens an entry of the ⋯ menu.
    func openMenuEntry(_ name: String) {
        buttons["more"].tap()
        buttons[name].tap()
    }

    func goBack() { navigationBars.buttons.element(boundBy: 0).tap() }

    /// Every element must be on screen, and they must run top to bottom in
    /// this order.
    func assertOrder(_ elements: [XCUIElement], line: UInt = #line) {
        for element in elements {
            XCTAssertTrue(element.exists, "not on screen: \(element)", line: line)
        }
        let ys = elements.map { $0.frame.minY }
        XCTAssertEqual(ys, ys.sorted(), "out of order: \(elements.map(\.label))", line: line)
    }
}
