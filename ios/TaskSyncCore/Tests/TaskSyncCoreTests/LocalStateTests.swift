import Foundation
import XCTest

@testable import TaskSyncCore

final class LocalStateTests: AppTestCase {
    static let allTests = [
        ("testPendingKeepsEventsInOrderAcrossReopening", testPendingKeepsEventsInOrderAcrossReopening),
        ("testAddingAPendingEventTwiceKeepsOne", testAddingAPendingEventTwiceKeepsOne),
        ("testRemovingPendingRemovesExactlyThoseEvents", testRemovingPendingRemovesExactlyThoseEvents),
        ("testAStrayTemporaryFileDoesNotHideOrCorruptPending", testAStrayTemporaryFileDoesNotHideOrCorruptPending),
        ("testBadPendingLineThrowsInsteadOfBeingDropped", testBadPendingLineThrowsInsteadOfBeingDropped),
        ("testCacheRoundTripsAndCanBeDeleted", testCacheRoundTripsAndCanBeDeleted),
        ("testDamagedCacheReadsAsMissing", testDamagedCacheReadsAsMissing),
        ("testEventsAreCachePlusPending", testEventsAreCachePlusPending),
        ("testEventTimeIsUTCWithMilliseconds", testEventTimeIsUTCWithMilliseconds),
    ]

    func e(_ n: Int) -> Event { ev("id\(n)", "t", .title("v\(n)"), "10:00:0\(n)") }

    func testPendingKeepsEventsInOrderAcrossReopening() throws {
        let a = try makeLocal()
        XCTAssertEqual(try a.pending(), [])
        try a.addPending([e(1), e(2)])
        try a.addPending([e(3)])
        XCTAssertEqual(try makeLocal().pending(), [e(1), e(2), e(3)])
    }

    func testAddingAPendingEventTwiceKeepsOne() throws {
        let a = try makeLocal()
        try a.addPending([e(1)])
        try a.addPending([e(1), e(2), e(2)])
        XCTAssertEqual(try a.pending(), [e(1), e(2)])
    }

    func testRemovingPendingRemovesExactlyThoseEvents() throws {
        let a = try makeLocal()
        try a.addPending([e(1), e(2), e(3)])
        try a.removePending(ids: ["id1", "id3", "unknown"])
        XCTAssertEqual(try a.pending(), [e(2)])
        try a.removePending(ids: ["id2"])
        XCTAssertEqual(try a.pending(), [])
    }

    func testAStrayTemporaryFileDoesNotHideOrCorruptPending() throws {
        // A crash after writing the temporary file and before the rename.
        let a = try makeLocal()
        try a.addPending([e(1)])
        let stray = a.directory.appendingPathComponent("pending.jsonl.tmp")
        try Data("{\"half\":".utf8).write(to: stray)
        XCTAssertEqual(try a.pending(), [e(1)])
        try a.addPending([e(2)])
        XCTAssertEqual(try a.pending(), [e(1), e(2)])
        let text = try String(contentsOf: a.directory.appendingPathComponent("pending.jsonl"))
        XCTAssertEqual(text, e(1).line + "\n" + e(2).line + "\n")
        // The write went through a temporary file that the rename used up:
        // the directory holds what a run without the crash leaves.
        let clean = try makeLocal("clean")
        try clean.addPending([e(1), e(2)])
        func names(_ d: URL) throws -> [String] {
            try FileManager.default.contentsOfDirectory(atPath: d.path).sorted()
        }
        XCTAssertEqual(try names(a.directory), try names(clean.directory))
    }

    func testBadPendingLineThrowsInsteadOfBeingDropped() throws {
        let a = try makeLocal()
        try a.addPending([e(1)])
        let file = a.directory.appendingPathComponent("pending.jsonl")
        try (e(1).line + "\nnot json\n").write(to: file, atomically: true, encoding: .utf8)
        XCTAssertThrowsError(try a.pending())
        XCTAssertThrowsError(try a.addPending([e(2)]))
    }

    func testCacheRoundTripsAndCanBeDeleted() throws {
        let a = try makeLocal()
        XCTAssertNil(a.cache())
        try a.replaceCache(events: [e(1), e(2)], version: "abc123")
        XCTAssertEqual(a.cache(), Cache(events: [e(1), e(2)], version: "abc123"))
        XCTAssertEqual(try makeLocal().cache()?.version, "abc123")
        try a.addToCache([e(2), e(3)])
        XCTAssertEqual(a.cache(), Cache(events: [e(1), e(2), e(3)], version: "abc123"))
        try a.deleteCache()
        XCTAssertNil(a.cache())
        try a.deleteCache()
    }

    func testDamagedCacheReadsAsMissing() throws {
        let a = try makeLocal()
        try a.replaceCache(events: [e(1)], version: "v")
        try "garbage\n".write(
            to: a.directory.appendingPathComponent("cache.jsonl"), atomically: true, encoding: .utf8)
        XCTAssertNil(a.cache())
        try a.replaceCache(events: [e(1)], version: "v")
        try FileManager.default.removeItem(at: a.directory.appendingPathComponent("cache-version"))
        XCTAssertNil(a.cache())
    }

    func testEventsAreCachePlusPending() throws {
        let a = try makeLocal()
        try a.replaceCache(events: [e(1)], version: "v")
        try a.addPending([e(2)])
        XCTAssertEqual(try a.events(), [e(1), e(2)])
        try a.deleteCache()
        XCTAssertEqual(try a.events(), [e(2)], "pending stays when the cache is gone")
    }

    func testEventTimeIsUTCWithMilliseconds() {
        XCTAssertEqual(
            EventTime.at(Date(timeIntervalSince1970: 1_796_515_200.123)).text, "2026-12-06T00:00:00.123Z")
        XCTAssertEqual(EventTime.at(Date(timeIntervalSince1970: 0)).text, "1970-01-01T00:00:00.000Z")
    }
}
