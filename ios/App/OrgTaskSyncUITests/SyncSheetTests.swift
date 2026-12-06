import XCTest

/// The sync sheet opened from the toolbar.
final class SyncSheetTests: XCTestCase {
    func testTheSheetShowsUnsentEditsAndSyncingClearsThem() {
        let app = launchApp()
        XCTAssertTrue(app.task("歯医者の予約").waitForExistence(timeout: 10))
        app.buttons["sync"].tap()
        XCTAssertTrue(app.staticTexts["1件が未送信"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["最終同期"].exists)
        app.buttons["今すぐ同期"].tap()
        XCTAssertTrue(app.staticTexts["同期済み"].waitForExistence(timeout: 5))
    }
}
