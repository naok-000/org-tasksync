import Foundation
import XCTest

@testable import TaskSyncCore

/// A store in memory whose next `add` or `list` can be held until the test
/// lets it go, to act while a sync is under way.
final class HeldStore: Store, @unchecked Sendable {
    enum Call { case add, list }

    let inner = InMemoryStore()
    private let lock = NSLock()
    private var held: Call?
    private let entered = DispatchSemaphore(value: 0)
    private let released = DispatchSemaphore(value: 0)

    func holdNext(_ call: Call) {
        lock.lock()
        held = call
        lock.unlock()
    }

    /// Returns once a held call has started.
    func waitUntilHeld() async {
        await withCheckedContinuation { done in
            DispatchQueue.global().async {
                self.entered.wait()
                done.resume()
            }
        }
    }

    func release() { released.signal() }

    private func wait(at call: Call) {
        lock.lock()
        let hold = held == call
        if hold { held = nil }
        lock.unlock()
        if hold {
            entered.signal()
            released.wait()
        }
    }

    func list() throws -> (events: [Event], version: String) {
        wait(at: .list)
        return try inner.list()
    }

    func add(_ events: [Event]) throws -> String {
        wait(at: .add)
        return try inner.add(events)
    }

    func at(_ version: String) throws -> [Event] { try inner.at(version) }
}

final class StoreSyncTests: AppTestCase {
    static let allTests = [
        ("testRequestsDuringASyncAreServedByOneMoreSync", asyncTest(testRequestsDuringASyncAreServedByOneMoreSync)),
        ("testARequestDuringASyncGetsTheErrorOfTheSyncAfter", asyncTest(testARequestDuringASyncGetsTheErrorOfTheSyncAfter)),
        ("testAStoreThatFailedToBuildIsBuiltAgain", asyncTest(testAStoreThatFailedToBuildIsBuiltAgain)),
        ("testAChangeWaitsForTheSyncUnderWay", asyncTest(testAChangeWaitsForTheSyncUnderWay)),
        ("testAStoreSavedWithItsTokenSyncsOnce", asyncTest(testAStoreSavedWithItsTokenSyncsOnce)),
        ("testAnEditMadeBeforeSetupReachesTheStoreSetUpLater", asyncTest(testAnEditMadeBeforeSetupReachesTheStoreSetUpLater)),
        ("testOnlyAnotherUrlEmptiesTheCache", asyncTest(testOnlyAnotherUrlEmptiesTheCache)),
        ("testATokenCarriesOverOnlyToTheSameHost", testATokenCarriesOverOnlyToTheSameHost),
        ("testATypedTokenAlwaysWins", testATypedTokenAlwaysWins),
        ("testALaunchTakesTheTokenSavedForItsHost", testALaunchTakesTheTokenSavedForItsHost),
        ("testAnotherHostGetsTheTokenSavedForIt", testAnotherHostGetsTheTokenSavedForIt),
    ]

    let storeA = StoreSettings(url: "file:///a.git", device: "iphone")
    let storeB = StoreSettings(url: "file:///b.git", device: "iphone")

    /// The error the task ended with, or nil.
    func failure(of task: Task<Void, Error>) async -> Error? {
        do {
            try await task.value
            return nil
        } catch {
            return error
        }
    }

    @MainActor
    func testRequestsDuringASyncAreServedByOneMoreSync() async throws {
        let local = try makeLocal()
        let store = HeldStore()
        let sync = StoreSync(local: local, setup: .init(settings: storeA)) { _ in store }
        var syncs = 0
        sync.didSync = { _ in syncs += 1 }

        store.holdNext(.list)
        let first = sync.request()
        await store.waitUntilHeld()
        let id = try makeEditor(local).capture(title: "During", in: .file("a.org"))
        let second = sync.request()
        let third = sync.request()
        store.release()

        try await first.value
        try await second.value
        try await third.value
        XCTAssertEqual(syncs, 2)
        XCTAssertEqual(try local.pending(), [])
        XCTAssertEqual(try local.model().tasks[id]?.isUnsent, false)
    }

    @MainActor
    func testARequestDuringASyncGetsTheErrorOfTheSyncAfter() async throws {
        let local = try makeLocal()
        let store = HeldStore()
        let sync = StoreSync(local: local, setup: .init(settings: storeA)) { _ in store }

        store.holdNext(.list)
        let first = sync.request()
        await store.waitUntilHeld()
        _ = try makeEditor(local).capture(title: "During", in: .file("a.org"))
        store.inner.failAdd = TestError()
        let second = sync.request()
        store.release()

        let firstFailure = await failure(of: first)
        XCTAssertNil(firstFailure)
        let secondFailure = await failure(of: second)
        XCTAssertEqual(secondFailure as? TestError, TestError())
    }

    @MainActor
    func testAStoreThatFailedToBuildIsBuiltAgain() async throws {
        let store = InMemoryStore()
        let good = StoreSync.Setup(settings: storeA, token: "good")
        let bad = StoreSync.Setup(settings: storeA, token: "bad")
        let sync = StoreSync(local: try makeLocal(), setup: good) { setup in
            if setup.token == "bad" { throw TestError() }
            return store
        }

        try await sync.request().value
        let failed = await failure(of: try await sync.change(to: bad))
        XCTAssertEqual(failed as? TestError, TestError())
        try await sync.change(to: good).value
    }

    @MainActor
    func testAChangeWaitsForTheSyncUnderWay() async throws {
        let local = try makeLocal()
        let a = HeldStore()
        let mac = try makeLocal("mac")
        _ = try TaskEditor(local: mac, device: "mac").capture(title: "From A", in: .file("a.org"))
        _ = try a.inner.add(mac.pending())
        _ = try makeEditor(local).capture(title: "Mine", in: .file("a.org"))
        // Store B cannot be reached, so the cache stays as the change left it.
        let sync = StoreSync(local: local, setup: .init(settings: storeA)) { [storeA] setup in
            guard setup.settings == storeA else { throw TestError() }
            return a
        }

        // Held before the store has the edit, so it is still unsent.
        a.holdNext(.add)
        let first = sync.request()
        await a.waitUntilHeld()
        let change = Task { try await sync.change(to: .init(settings: storeB)) }
        // Let the change start before the sync under way goes on.
        await Task.yield()
        a.release()

        try await first.value
        let next = try await change.value
        _ = await failure(of: next)
        XCTAssertEqual(sync.setup.settings, storeB)
        XCTAssertEqual(Set(a.inner.events.map(\.task)).count, 2, "the edit went to the store it was made for")
        XCTAssertEqual(try local.pending(), [])
        XCTAssertEqual(try local.model().tasks.count, 0, "store A's tasks do not show as store B's")
    }

    @MainActor
    func testAStoreSavedWithItsTokenSyncsOnce() async throws {
        let store = InMemoryStore()
        let https = StoreSettings(url: "https://example.com/tasks.git", device: "iphone", user: "me")
        let sync = StoreSync(local: try makeLocal(), setup: .init(settings: StoreSettings())) { setup in
            guard setup.token == "token" else { throw TestError() }
            return store
        }
        var results: [Bool] = []
        sync.didSync = { results.append($0 == nil) }

        try await sync.change(to: .init(settings: https, token: "token")).value
        XCTAssertEqual(results, [true])
    }

    @MainActor
    func testAnEditMadeBeforeSetupReachesTheStoreSetUpLater() async throws {
        let local = try makeLocal()
        let a = InMemoryStore()
        // No URL yet, then an unreachable one, then store A as another device.
        let sync = StoreSync(local: local, setup: .init(settings: StoreSettings())) { [storeA] setup in
            guard setup.settings.url == storeA.url else { throw TestError() }
            return a
        }
        let id = try makeEditor(local, device: "iphone").capture(title: "Before setup", in: .file("a.org"))
        let none = await failure(of: sync.request())
        XCTAssertNotNil(none)
        let unreachable = await failure(of: try await sync.change(to: .init(settings: storeB)))
        XCTAssertNotNil(unreachable)

        var ipad = storeA
        ipad.device = "ipad"
        try await sync.change(to: .init(settings: ipad)).value
        XCTAssertEqual(Set(a.events.map(\.task)), ["\(id)"])
        XCTAssertEqual(Set(a.events.map(\.device)), ["iphone"], "an edit keeps the device it was made with")
        XCTAssertEqual(try local.pending(), [])
    }

    @MainActor
    func testOnlyAnotherUrlEmptiesTheCache() async throws {
        let local = try makeLocal()
        let a = InMemoryStore()
        let mac = try makeLocal("mac")
        _ = try TaskEditor(local: mac, device: "mac").capture(title: "From A", in: .file("a.org"))
        _ = try a.add(mac.pending())
        // Only the first setup reaches a store, so after a change the cache
        // holds what the change left in it.
        let sync = StoreSync(local: local, setup: .init(settings: storeA)) { [storeA] setup in
            guard setup.settings == storeA else { throw TestError() }
            return a
        }
        try await sync.request().value
        XCTAssertEqual(try local.model().tasks.count, 1)

        var ipad = storeA
        ipad.device = "ipad"
        _ = await failure(of: try await sync.change(to: .init(settings: ipad)))
        XCTAssertEqual(try local.model().tasks.count, 1, "another device name keeps the store's tasks")
        _ = await failure(of: try await sync.change(to: .init(settings: storeB)))
        XCTAssertEqual(try local.model().tasks.count, 0, "another store's tasks are not shown as this one's")
    }

    /// The Keychain of a test: a token for github.com only.
    static func savedForGitHub(_ host: String) -> String? { host == "github.com" ? "saved" : nil }

    func testATokenCarriesOverOnlyToTheSameHost() {
        let github = StoreSync.Setup(
            settings: StoreSettings(url: "https://github.com/me/tasks.git", user: "me"), token: "secret")
        func token(after url: String) -> String? {
            var settings = github.settings
            settings.url = url
            return github.changed(to: settings, typedToken: nil, saved: { _ in nil }).token
        }
        XCTAssertEqual(token(after: "https://github.com/me/other.git"), "secret", "same host")
        XCTAssertEqual(token(after: "https://GitHub.com/me/tasks.git"), "secret", "a host is not case-sensitive")
        XCTAssertNil(token(after: "https://githib.com/me/tasks.git"), "another host")
        XCTAssertNil(token(after: "file:///var/tasks.git"), "a file URL")
        XCTAssertNil(token(after: ""), "not set up")
        var device = github.settings
        device.device = "ipad"
        device.user = "someone"
        XCTAssertEqual(
            github.changed(to: device, typedToken: nil, saved: { _ in nil }).token, "secret", "only the URL decides")
        let none = StoreSync.Setup(settings: StoreSettings(url: "file:///var/tasks.git"), token: "stale")
        XCTAssertNil(none.changed(to: github.settings, typedToken: nil, saved: { _ in nil }).token, "from a file URL")
    }

    func testATypedTokenAlwaysWins() {
        let github = StoreSync.Setup(
            settings: StoreSettings(url: "https://github.com/me/tasks.git", user: "me"), token: "old")
        for url in ["https://github.com/me/tasks.git", "https://gitlab.com/me/tasks.git", "file:///var/tasks.git"] {
            var settings = github.settings
            settings.url = url
            XCTAssertEqual(github.changed(to: settings, typedToken: "new", saved: Self.savedForGitHub).token, "new", url)
        }
    }

    /// A launch after the app was killed while saving another host's token
    /// takes the token of the URL it starts with, never the other host's.
    func testALaunchTakesTheTokenSavedForItsHost() {
        func token(at url: String) -> String? {
            StoreSync.Setup(settings: StoreSettings(url: url), saved: Self.savedForGitHub).token
        }
        XCTAssertEqual(token(at: "https://GitHub.com/me/tasks.git"), "saved")
        XCTAssertNil(token(at: "https://gitlab.com/me/tasks.git"), "another host")
        XCTAssertNil(token(at: "file:///var/tasks.git"), "a file URL")
        XCTAssertNil(token(at: ""), "not set up")
    }

    /// A typo in the host finds no token, and fixing it finds the saved one
    /// again.
    func testAnotherHostGetsTheTokenSavedForIt() {
        let github = StoreSync.Setup(settings: StoreSettings(url: "https://github.com/me/tasks.git"), token: "saved")
        let typo = github.changed(
            to: StoreSettings(url: "https://githib.com/me/tasks.git"), typedToken: nil, saved: Self.savedForGitHub)
        XCTAssertNil(typo.token, "a typo of the host")
        let fixed = typo.changed(
            to: StoreSettings(url: "https://GITHUB.com/me/tasks.git"), typedToken: nil, saved: Self.savedForGitHub)
        XCTAssertEqual(fixed.token, "saved", "the host again")
        let fromFile = StoreSync.Setup(settings: StoreSettings(url: "file:///var/tasks.git")).changed(
            to: github.settings, typedToken: nil, saved: Self.savedForGitHub)
        XCTAssertEqual(fromFile.token, "saved", "from a file URL")
    }
}
