import XCTest

/// Sync through the real libgit2 on the simulator, with no demo data: the
/// phone as two devices, `a` and `b`, over one bare repository the app makes
/// in its own cache (`-testRemote`), because a test cannot rely on reaching a
/// host path. Every run names its repository and state folders anew, so a
/// retry starts clean. The same app is launched again for each device: its
/// state folder (`-stateName`) is the launch's own, so `b` starts with
/// nothing but the store.
final class RealStoreTests: XCTestCase {
    func launchDevice(_ device: String, run: String, autoSync: Bool = true, more: [String] = []) -> XCUIApplication {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = [
            "-appearance", "light", "-toastSeconds", "60",
            "-AppleLanguages", "(ja)", "-AppleLocale", "ja_JP",
            "-deviceName", device, "-testRemote", run, "-stateName", "\(device)-\(run)",
        ] + (autoSync ? [] : ["-noAutoSync", "YES"]) + more
        app.launch()
        return app
    }

    /// Adds an undated task with the quick-add bar.
    func quickAdd(_ title: String, in app: XCUIApplication) {
        let field = app.textFields["quick-title"]
        XCTAssertTrue(field.waitForExistence(timeout: 10))
        field.tap()
        field.typeText(title)
        app.buttons["quick-send"].tap()
        XCTAssertTrue(app.task(title).waitForExistence(timeout: 10), "\(title) is shown at once")
    }

    /// Syncs from the sync sheet and waits until the store has everything:
    /// the sync is done and nothing is left unsent.
    func syncNow(_ app: XCUIApplication) {
        app.buttons["sync"].tap()
        let now = app.buttons["今すぐ同期"]
        XCTAssertTrue(now.waitForExistence(timeout: 10))
        now.tap()
        let status = app.element("sync-status")
        let synced = NSPredicate(format: "value == %@", "synced")
        expectation(for: synced, evaluatedWith: status)
        waitForExpectations(timeout: 60)
        let unsent = app.element("unsent")
        expectation(for: NSPredicate(format: "exists == false"), evaluatedWith: unsent)
        waitForExpectations(timeout: 30)
        app.buttons["閉じる"].tap()
    }

    func testTwoDevicesShareTasksThroughTheGitStore() {
        let run = UUID().uuidString.prefix(8).lowercased()

        let a = launchDevice("a", run: run)
        quickAdd("from a", in: a)
        syncNow(a)
        a.terminate()

        let b = launchDevice("b", run: run)
        syncNow(b)
        XCTAssertTrue(b.task("from a").waitForExistence(timeout: 15), "b sees a's task")
        quickAdd("from b", in: b)
        syncNow(b)
        b.terminate()

        let again = launchDevice("a", run: run)
        syncNow(again)
        XCTAssertTrue(again.task("from b").waitForExistence(timeout: 15), "a sees b's task")
        XCTAssertTrue(again.task("from a").exists)
    }

    /// Retitles a task in its detail screen: the text gets `suffix`.
    func retitle(_ title: String, adding suffix: String, in app: XCUIApplication) {
        XCTAssertTrue(app.task(title).waitForExistence(timeout: 15))
        app.task(title).tap()
        let field = app.element("detail-title")
        XCTAssertTrue(field.waitForExistence(timeout: 10))
        // Tap to the right of the text so the cursor lands at its end.
        field.coordinate(withNormalizedOffset: CGVector(dx: 0.98, dy: 0.5)).tap()
        field.typeText(suffix)
        // Moving to the notes ends the edit (return would add a line).
        let notes = app.textViews.firstMatch
        XCTAssertTrue(notes.waitForExistence(timeout: 5))
        notes.tap()
        app.goBack()
        XCTAssertTrue(app.task("\(title)\(suffix)").waitForExistence(timeout: 10))
    }

    /// Two devices retitle the same task before either has seen the other's
    /// edit: the phone shows both candidates, each with the device that made
    /// it. This also proves the editor writes the device name of Settings.
    func testEditsMadeOnTwoDevicesConflictAndNameTheirDevices() {
        let run = UUID().uuidString.prefix(8).lowercased()

        let a1 = launchDevice("a", run: run)
        quickAdd("base", in: a1)
        syncNow(a1)
        a1.terminate()

        let b1 = launchDevice("b", run: run)
        syncNow(b1)
        XCTAssertTrue(b1.task("base").waitForExistence(timeout: 15))
        b1.terminate()

        // a edits and is closed before it can sync; b edits and syncs.
        let a2 = launchDevice("a", run: run, autoSync: false)
        retitle("base", adding: " a", in: a2)
        a2.terminate()

        let b2 = launchDevice("b", run: run, autoSync: false)
        retitle("base", adding: " b", in: b2)
        syncNow(b2)
        b2.terminate()

        // a opens again: it sends its edit and receives b's.
        let a3 = launchDevice("a", run: run)
        XCTAssertTrue(a3.task("base b").waitForExistence(timeout: 60), "b's title is the later one")
        XCTAssertTrue(a3.hasRow("base b", showing: "競合"), "the row of a conflicting task is marked")
        a3.task("base b").tap()
        XCTAssertTrue(a3.element("detail-title").waitForExistence(timeout: 10))
        XCTAssertEqual(a3.candidateButtons, 2)
        for device in ["a", "b"] {
            // Each candidate's button carries the device that made it.
            XCTAssertEqual(a3.buttons["choose.base \(device)"].value as? String, device)
        }
    }

    /// An edit made just before leaving the app reaches the store although
    /// the wait after an edit (here 10 minutes) has not ended: the app syncs
    /// as it goes to the background.
    func testAnEditMadeJustBeforeLeavingReachesTheStore() {
        let run = UUID().uuidString.prefix(8).lowercased()

        let a = launchDevice("a", run: run, more: ["-autoSyncSeconds", "600"])
        // The sync at launch is over, so the edit cannot go with it.
        syncNow(a)
        quickAdd("on the way out", in: a)
        XCUIDevice.shared.press(.home)
        // The app is suspended once its background sync has ended.
        _ = a.wait(for: .runningBackgroundSuspended, timeout: 60)

        let b = launchDevice("b", run: run)
        syncNow(b)
        XCTAssertTrue(b.task("on the way out").waitForExistence(timeout: 15), "b sees the edit a made as it left")
    }

    /// The last successful sync is kept across launches: opened again on a
    /// store it cannot reach, the phone still shows when it last synced.
    func testTheLastSyncIsKeptWhenTheNextOneFails() {
        let run = UUID().uuidString.prefix(8).lowercased()

        let first = launchDevice("a", run: run)
        syncNow(first)
        first.terminate()

        let app = XCUIApplication()
        app.launchArguments = [
            "-appearance", "light", "-AppleLanguages", "(ja)", "-AppleLocale", "ja_JP",
            "-deviceName", "a", "-storeURL", "file:///nowhere-\(run)/tasks.git", "-stateName", "a-\(run)",
        ]
        app.launch()
        app.buttons["sync"].tap()
        let status = app.element("sync-status")
        XCTAssertTrue(status.waitForExistence(timeout: 10))
        expectation(for: NSPredicate(format: "value == %@", "failed"), evaluatedWith: status)
        waitForExpectations(timeout: 60)
        XCTAssertTrue(app.element("last-sync").exists, "the last success is still shown")
    }

    /// Another store in Settings, with an edit unsent: Settings asks before
    /// the edit goes to it, and the sync sheet stops showing the old store's
    /// last sync. The new store cannot be reached, so its sync fails and sets
    /// no new time.
    func testAnotherStoreAsksBeforeTakingUnsentEditsAndForgetsTheLastSync() {
        let run = UUID().uuidString.prefix(8).lowercased()
        let app = launchDevice("a", run: run, autoSync: false)
        syncNow(app)
        quickAdd("unsent", in: app)

        app.openMenuEntry("設定")
        let url = app.textFields["settings.url"]
        XCTAssertTrue(url.waitForExistence(timeout: 10))
        // Another store, one that does not exist: the URL with more in it,
        // typed near its end. A long URL puts the field on a line below its
        // label, and the element's frame covers both lines, so the tap goes
        // to the middle of the bottom line: the middle of the frame is
        // between the lines and focuses nothing.
        let before = url.value as? String ?? ""
        url.coordinate(withNormalizedOffset: CGVector(dx: 0.98, dy: 1)).withOffset(CGVector(dx: 0, dy: -11)).tap()
        url.typeText("-moved")
        XCTAssertNotEqual(url.value as? String, before, "the URL names another store")
        app.buttons["settings.save"].tap()

        // Each check below stands on its own: without the question, the
        // save goes on at once, and the last sync is still worth checking.
        continueAfterFailure = true
        // The dialog shows two elements with the identifier.
        let confirm = app.buttons.matching(identifier: "settings.confirm").firstMatch
        XCTAssertTrue(confirm.waitForExistence(timeout: 10), "Settings asks before the unsent edit goes elsewhere")
        if confirm.exists { confirm.tap() }
        let message = app.element("settings.message")
        XCTAssertFalse(message.waitForExistence(timeout: 5), "saved without an error: \(message.label)")

        app.goBack()
        app.buttons["sync"].tap()
        let status = app.element("sync-status")
        XCTAssertTrue(status.waitForExistence(timeout: 10))
        expectation(for: NSPredicate(format: "value == %@", "failed"), evaluatedWith: status)
        waitForExpectations(timeout: 60)
        XCTAssertTrue(app.element("unsent").exists, "the edit waits for a store that works")
        // The failure's text names the long path of the store and can push
        // the last sync below the half-height sheet, where the row is not
        // made until the sheet scrolls to it.
        let lastSync = app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier BEGINSWITH 'last-sync'")).firstMatch
        var swipes = 0
        while !lastSync.exists && swipes < 4 {
            let handle = status.exists ? status : app.buttons["今すぐ同期"]
            guard handle.exists else { break }
            handle.swipeUp()
            swipes += 1
        }
        XCTAssertTrue(lastSync.exists, "the sheet has a last sync row")
        XCTAssertEqual(lastSync.identifier, "last-sync.never", "the old store's last sync is not shown")
    }

    /// Saves Settings and waits until the save is over, without an error.
    func saveSettings(_ app: XCUIApplication) {
        let save = app.buttons["settings.save"]
        save.tap()
        // The button is off while a save waits for the sync under way.
        expectation(for: NSPredicate(format: "enabled == true"), evaluatedWith: save)
        waitForExpectations(timeout: 60)
        let message = app.element("settings.message")
        XCTAssertFalse(message.exists, "saved without an error: \(message.label)")
    }

    /// A token belongs to the host it was saved for: another host, here a
    /// typo, finds none, and saving it deletes nothing, so the host typed
    /// again finds the token again. The hosts cannot be reached, so every
    /// sync fails; only the Keychain is under test.
    func testASavedTokenStaysWithItsHost() {
        continueAfterFailure = false
        let run = UUID().uuidString.prefix(6).lowercased()
        let host = "https://t-\(run).invalid"
        let app = XCUIApplication()
        app.launchArguments = [
            "-appearance", "light", "-AppleLanguages", "(ja)", "-AppleLocale", "ja_JP",
            "-deviceName", "a", "-storeURL", host, "-stateName", "token-\(run)", "-noAutoSync", "YES",
        ]
        app.launch()
        app.openMenuEntry("設定")
        let url = app.textFields["settings.url"]
        XCTAssertTrue(url.waitForExistence(timeout: 10))
        let none = app.secureTextFields["settings.token"]
        let saved = app.secureTextFields["settings.token.saved"]
        XCTAssertTrue(none.waitForExistence(timeout: 10), "a new host has no token")
        none.tap()
        none.typeText("secret")
        saveSettings(app)
        XCTAssertTrue(saved.waitForExistence(timeout: 10), "the token is saved for its host")

        // The URL has no path, so a letter typed at its end changes the host.
        url.coordinate(withNormalizedOffset: CGVector(dx: 0.98, dy: 0.5)).tap()
        url.typeText("x")
        XCTAssertEqual(url.value as? String, "\(host)x")
        XCTAssertTrue(none.waitForExistence(timeout: 10), "another host does not get the token")
        saveSettings(app)
        XCTAssertTrue(none.exists, "saving another host saves no token for it")

        url.coordinate(withNormalizedOffset: CGVector(dx: 0.98, dy: 0.5)).tap()
        url.typeText(XCUIKeyboardKey.delete.rawValue)
        XCTAssertEqual(url.value as? String, host)
        XCTAssertTrue(saved.waitForExistence(timeout: 10), "the host typed again finds its token")
        saveSettings(app)
        XCTAssertTrue(saved.exists, "and keeps it once saved")
    }

    /// The URL of a public HTTPS repository, from the environment
    /// (`TEST_RUNNER_TASKSYNC_HTTPS_URL` in the xcodebuild call). Cloning and
    /// listing it proves HTTPS through SecureTransport; pushing with a token
    /// is not tested here.
    func testAPublicHTTPSRepositoryClones() throws {
        guard let url = ProcessInfo.processInfo.environment["TASKSYNC_HTTPS_URL"], !url.isEmpty
        else { throw XCTSkip("TASKSYNC_HTTPS_URL is not set") }
        continueAfterFailure = false
        let app = XCUIApplication()
        let run = UUID().uuidString.prefix(8).lowercased()
        app.launchArguments = [
            "-appearance", "light", "-AppleLanguages", "(ja)", "-AppleLocale", "ja_JP",
            "-deviceName", "https-\(run)", "-storeURL", url, "-stateName", "https-\(run)",
        ]
        app.launch()
        app.buttons["sync"].tap()
        let status = app.element("sync-status")
        XCTAssertTrue(status.waitForExistence(timeout: 10))
        let done = NSPredicate(format: "value == %@ OR value == %@", "synced", "failed")
        expectation(for: done, evaluatedWith: status)
        waitForExpectations(timeout: 240)
        XCTAssertEqual(status.value as? String, "synced")
    }
}
