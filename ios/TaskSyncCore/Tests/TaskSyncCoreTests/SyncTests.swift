import Foundation
import XCTest

@testable import TaskSyncCore

final class SyncTests: AppTestCase {
    static let allTests = [
        ("testOfflineEditsStayPendingAndVisible", testOfflineEditsStayPendingAndVisible),
        ("testALaterSyncSendsThemOnce", testALaterSyncSendsThemOnce),
        ("testNothingPendingSendsNothing", testNothingPendingSendsNothing),
        ("testACrashBetweenAddAndRemovalKeepsNothingTwice", testACrashBetweenAddAndRemovalKeepsNothingTwice),
        ("testAFailedAddKeepsPending", testAFailedAddKeepsPending),
        ("testAFailedListAfterAnAcceptedAddKeepsTheEditShown", testAFailedListAfterAnAcceptedAddKeepsTheEditShown),
        ("testEditsMadeDuringASyncStayPending", testEditsMadeDuringASyncStayPending),
        ("testTheCacheCanBeDeletedAndRebuilt", testTheCacheCanBeDeletedAndRebuilt),
        ("testSyncBringsOtherDevicesEditsAndTheVersion", testSyncBringsOtherDevicesEditsAndTheVersion),
        ("testAConflictFromAnotherDeviceAppearsAndResolves", testAConflictFromAnotherDeviceAppearsAndResolves),
    ]

    func engine(_ store: Store, _ local: LocalState) -> SyncEngine {
        SyncEngine(store: store, local: local)
    }

    func testOfflineEditsStayPendingAndVisible() throws {
        let local = try makeLocal()
        let store = InMemoryStore()
        store.failAdd = TestError()
        store.failList = TestError()
        let editor = makeEditor(local)
        let id = try editor.capture(title: "Offline", in: .file("a.org"), todo: "TODO")
        XCTAssertThrowsError(try engine(store, local).sync())
        XCTAssertEqual(try local.pending().count, 9)
        let task = try local.model().tasks[id]
        XCTAssertEqual(task?.title, "Offline")
        XCTAssertEqual(task?.isUnsent, true)
        XCTAssertEqual(store.events, [])
    }

    func testALaterSyncSendsThemOnce() throws {
        let local = try makeLocal()
        let store = InMemoryStore()
        let editor = makeEditor(local)
        let id = try editor.capture(title: "Later", in: .file("a.org"))
        store.failAdd = TestError()
        XCTAssertThrowsError(try engine(store, local).sync())
        store.failAdd = nil
        try engine(store, local).sync()
        try engine(store, local).sync()
        XCTAssertEqual(store.events.count, 9)
        XCTAssertEqual(store.addCalls.count, 2, "the failed call and the one that worked")
        XCTAssertEqual(try local.pending(), [])
        XCTAssertEqual(local.cache()?.version, store.version)
        let task = try local.model().tasks[id]
        XCTAssertEqual(task?.title, "Later")
        XCTAssertEqual(task?.isUnsent, false)
    }

    func testNothingPendingSendsNothing() throws {
        let store = InMemoryStore()
        try engine(store, try makeLocal()).sync()
        XCTAssertEqual(store.addCalls.count, 0)
    }

    func testACrashBetweenAddAndRemovalKeepsNothingTwice() throws {
        let local = try makeLocal()
        let store = InMemoryStore()
        try makeEditor(local).capture(title: "Once", in: .file("a.org"))
        // The store keeps the events, but the app never hears: the pending
        // file still holds them, as after a crash before the removal.
        store.failAfterAdd = TestError()
        XCTAssertThrowsError(try engine(store, local).sync())
        XCTAssertEqual(store.events.count, 9)
        XCTAssertEqual(try local.pending().count, 9)
        store.failAfterAdd = nil
        try engine(store, local).sync()
        XCTAssertEqual(store.events.count, 9, "the same IDs were added again, so nothing doubled")
        XCTAssertEqual(Set(store.events.map(\.id)).count, 9)
        XCTAssertEqual(try local.pending(), [])
        XCTAssertEqual(try local.events().count, 9 + 0, "cache holds the nine once")
        XCTAssertEqual(try local.model().tasks.count, 1)
    }

    func testAFailedAddKeepsPending() throws {
        let local = try makeLocal()
        let store = InMemoryStore()
        let editor = makeEditor(local)
        let id = try editor.capture(title: "Stays", in: .file("a.org"))
        let before = try local.pending()
        store.failAdd = TestError()
        XCTAssertThrowsError(try engine(store, local).sync()) { XCTAssertEqual($0 as? TestError, TestError()) }
        XCTAssertEqual(try local.pending(), before)
        XCTAssertNil(local.cache(), "list was not reached")
        XCTAssertEqual(try local.model().tasks[id]?.title, "Stays")
    }

    func testAFailedListAfterAnAcceptedAddKeepsTheEditShown() throws {
        let local = try makeLocal()
        let store = InMemoryStore()
        let id = try makeEditor(local).capture(title: "Accepted", in: .file("a.org"))
        store.failList = TestError()
        XCTAssertThrowsError(try engine(store, local).sync())
        XCTAssertEqual(store.events.count, 9)
        XCTAssertEqual(try local.pending(), [], "the store has them, so they are no longer pending")
        XCTAssertEqual(try local.model().tasks[id]?.title, "Accepted")
        XCTAssertEqual(try local.model().tasks[id]?.isUnsent, false)
    }

    /// A store that makes an edit in the middle of `add`, as the user could
    /// while a sync is on the network.
    final class EditingStore: Store {
        let inner = InMemoryStore()
        var during: (() throws -> Void)?
        func list() throws -> (events: [Event], version: String) { try inner.list() }
        func add(_ events: [Event]) throws -> String {
            try during?()
            return try inner.add(events)
        }
        func at(_ version: String) throws -> [Event] { try inner.at(version) }
    }

    func testEditsMadeDuringASyncStayPending() throws {
        let local = try makeLocal()
        let editor = makeEditor(local)
        let a = try editor.capture(title: "First", in: .file("a.org"))
        let store = EditingStore()
        store.during = {
            store.during = nil
            try editor.setTitle(a, "Second")
        }
        try engine(store, local).sync()
        XCTAssertEqual(store.inner.events.count, 9)
        XCTAssertEqual(try local.pending().map(\.value), [.title("Second")])
        XCTAssertEqual(try local.model().tasks[a]?.title, "Second")
        try engine(store, local).sync()
        XCTAssertEqual(store.inner.events.count, 10)
        XCTAssertEqual(try local.pending(), [])
    }

    func testTheCacheCanBeDeletedAndRebuilt() throws {
        let local = try makeLocal()
        let store = InMemoryStore()
        let editor = makeEditor(local)
        let a = try editor.capture(title: "Kept", in: .file("a.org"))
        try engine(store, local).sync()
        try editor.setTitle(a, "Edited offline")
        try local.deleteCache()
        XCTAssertNil(local.cache())
        XCTAssertEqual(try local.pending().count, 1, "deleting the cache never touches pending")
        try engine(store, local).sync()
        XCTAssertEqual(local.cache()?.events.count, 10)
        XCTAssertEqual(try local.model().tasks[a]?.title, "Edited offline")
        XCTAssertEqual(try local.pending(), [])
    }

    func testSyncBringsOtherDevicesEditsAndTheVersion() throws {
        let store = InMemoryStore()
        _ = try store.add(seed("x", "From the Mac"))
        let local = try makeLocal()
        try engine(store, local).sync()
        XCTAssertEqual(try local.model().tasks[tid("x")]?.title, "From the Mac")
        XCTAssertEqual(local.cache()?.version, "v1")
        _ = try store.add([ev("n", "x", .title("Renamed"), "11:00:00", replaces: ["x-title"])])
        try engine(store, local).sync()
        XCTAssertEqual(try local.model().tasks[tid("x")]?.title, "Renamed")
        XCTAssertEqual(local.cache()?.version, "v2")
    }

    func testAConflictFromAnotherDeviceAppearsAndResolves() throws {
        let store = InMemoryStore()
        _ = try store.add(seed("x", "Buy milk"))
        let local = try makeLocal()
        try engine(store, local).sync()
        let editor = makeEditor(local)
        // The phone edits offline while the Mac edits the same field.
        try editor.setTitle(tid("x"), "Buy soy milk")
        _ = try store.add([
            ev("mac", "x", .title("Buy oat milk"), "00:00:00", replaces: ["x-title"], device: "mac")
        ])
        try engine(store, local).sync()
        let conflict = try local.model().conflictList()
        XCTAssertEqual(conflict.count, 1)
        XCTAssertEqual(Set(conflict[0].fields[0].candidates.map(\.device)), ["mac", "iphone"])
        let theirs = try XCTUnwrap(conflict[0].fields[0].candidates.first { $0.device == "mac" })
        try editor.resolve(tid("x"), .title, choosing: theirs.eventID)
        try engine(store, local).sync()
        XCTAssertEqual(try local.model().conflictList(), [])
        XCTAssertEqual(try local.model().tasks[tid("x")]?.title, "Buy oat milk")
        XCTAssertEqual(TaskModel(events: store.events).conflictList(), [])
    }
}
