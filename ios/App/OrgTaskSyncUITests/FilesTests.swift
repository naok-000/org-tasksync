import XCTest

/// ファイル別: the outline of tasks by file.
final class FilesTests: XCTestCase {
    func testTheOutlineListsTasksByFileWithChildrenUnderTheirParent() {
        let app = launchApp()
        XCTAssertTrue(app.task("歯医者の予約").waitForExistence(timeout: 10))
        app.openMenuEntry("ファイル別")
        XCTAssertTrue(app.navigationBars["ファイル別"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.task("ゴミ出し（資源）").waitForExistence(timeout: 5))
        XCTAssertTrue(app.task("電気代を払う").exists, "finished tasks stay in the outline")
        XCTAssertFalse(app.task("旧ブログを移行する").exists, "archived tasks are not in the outline")
        scrollUntilHittable(app.task("見積書を送る"), in: app, "the child task 見積書を送る")
        let parent = app.task("案件Aの対応"), child = app.task("見積書を送る")
        XCTAssertTrue(parent.exists)
        XCTAssertGreaterThan(child.frame.minY, parent.frame.minY, "the child is below its parent")
        XCTAssertGreaterThan(
            app.doneCircle("見積書を送る").frame.minX, app.doneCircle("案件Aの対応").frame.minX,
            "the child is indented under its parent")
    }
}
