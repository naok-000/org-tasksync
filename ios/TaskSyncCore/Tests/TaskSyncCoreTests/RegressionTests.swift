import XCTest
@testable import TaskSyncCore

/// Problems found in the review of v1 (docs/review/2026-12-04.md), now fixed.
@MainActor
final class RegressionTests: XCTestCase {
    /// The body seen when editing started is the base, so an edit that arrived from
    /// another device while the editor was open is kept as a conflict.
    func testBodyEditedDuringSyncKeepsRemoteEditAsConflict() throws {
        let phone = TaskStore(directory: nil, device: "iphone")
        try phone.record([TaskActions.create(title: "メモ", body: "元の本文", todo: "TODO", id: "t1")])
        let seen = phone.state.nodes["t1"]!.bodyKey  // the user starts editing the memo

        phone.addRemote([Op(op: .set, id: "t1", field: "body", value: .string("Mac 版"),
                            base: seen, ts: "2099-01-01T00:00:00.000Z",
                            dev: "mac@aaaaaa", seq: 1)], name: "mac@aaaaaa.2099-01.jsonl")

        try phone.record(TaskActions.editBody(phone.state.nodes["t1"]!, "iPhone 版", seen: seen))
        let node = phone.state.nodes["t1"]!
        XCTAssertEqual(node.body, "iPhone 版")
        XCTAssertEqual(node.conflicts.map(\.value), ["Mac 版"])
        XCTAssertEqual(node.conflicts.first?.device, "mac")
    }

    /// A conflict dealt with on one device is no longer open anywhere.
    func testConflictCanBeResolved() throws {
        let phone = TaskStore(directory: nil, device: "iphone")
        try phone.record([TaskActions.create(title: "メモ", body: "元の本文", todo: "TODO", id: "t1")])
        let seen = phone.state.nodes["t1"]!.bodyKey
        phone.addRemote([Op(op: .set, id: "t1", field: "body", value: .string("Mac 版"),
                            base: seen, ts: "2099-01-01T00:00:00.000Z",
                            dev: "mac@aaaaaa", seq: 1)], name: "mac@aaaaaa.2099-01.jsonl")
        try phone.record(TaskActions.editBody(phone.state.nodes["t1"]!, "iPhone 版", seen: seen))
        let node = phone.state.nodes["t1"]!
        XCTAssertEqual(node.openConflicts.count, 1)
        try phone.record(TaskActions.resolve(node.openConflicts[0], of: node))
        XCTAssertTrue(phone.state.nodes["t1"]!.openConflicts.isEmpty)
        XCTAssertEqual(phone.state.nodes["t1"]!.conflicts.count, 1)
    }

    /// Descendants follow a heading moved to another file, and a child created under
    /// one of them is created in that file.
    func testMoveToAnotherFileTakesDescendantsAlong() throws {
        let phone = TaskStore(directory: nil, device: "iphone")
        try phone.record([
            OpDraft(op: .create, id: "P", parent: nil, file: "a.org", fields: ["title": .string("P")]),
            OpDraft(op: .create, id: "K", parent: "P", file: "a.org", fields: ["title": .string("K")]),
            OpDraft(op: .create, id: "Q", parent: nil, file: "b.org", fields: ["title": .string("Q")]),
        ])
        try phone.record(TaskActions.move(phone.state.nodes["P"]!, under: phone.state.nodes["Q"]!, in: phone.state))
        XCTAssertEqual(phone.state.effectiveFile(of: "K"), "b.org")
        let child = TaskActions.create(title: "C", todo: "TODO", parent: phone.state.nodes["K"]!,
                                       in: phone.state, id: "C")
        XCTAssertEqual(child.file, "b.org")
        XCTAssertEqual(phone.state.children(of: "Q").map(\.id), ["P"])
    }

    /// An operation recorded while a push is in flight is sent by the same sync.
    func testOpRecordedDuringPushIsSentBySameSync() async throws {
        let remote = SlowPutTransport()
        let phone = TaskStore(directory: nil, device: "iphone")
        try phone.record([TaskActions.create(title: "一つ目", todo: "TODO", id: "t1")])
        let first = Task { try await phone.sync(using: remote) }
        try await Task.sleep(nanoseconds: 100_000_000)  // the first sync is inside put()
        try phone.record([TaskActions.create(title: "二つ目", todo: "TODO", id: "t2")])
        try await phone.sync(using: remote)  // what AppModel.scheduleSync ends up calling
        try await first.value
        XCTAssertEqual(phone.pendingOps.count, 0)
    }

    /// Unknown kinds and versions are reported apart from undecryptable lines.
    func testSkippedLinesAreClassified() async throws {
        let remote = MemoryTransport()
        await remote.write("mac@aaaaaa.2026-12.jsonl", """
            {"v":3,"op":"set","id":"a","field":"title","value":"x","ts":"2026-12-01T00:00:00.000Z","dev":"mac@aaaaaa","seq":1}
            {"v":2,"op":"delete","id":"a","ts":"2026-12-01T00:00:00.000Z","dev":"mac@aaaaaa","seq":2}
            E1:AAAA
            {"v":2,"op":"set","id":"a","field":"title","value":"x","ts":"2026-12-01T00:00:00.000Z","dev":"linux@cccccc","seq":3}

            """)
        let phone = TaskStore(directory: nil, device: "iphone")
        try await phone.sync(using: remote)
        XCTAssertEqual(phone.skipped, TaskStore.Skipped(undecryptable: 1, unsupported: 2, invalid: 1))
    }

    /// Not a correctness check: prints how long one user action takes with a large log.
    func testRecordCostWithLargeLog() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("perf-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        for n in [2_000, 20_000] {
            let phone = TaskStore(directory: dir.appendingPathComponent("\(n)"), device: "iphone")
            var ops: [Op] = []
            for i in 0..<n {
                ops.append(Op(op: .set, id: "t\(i % 500)", field: "title", value: .string("title \(i)"),
                              ts: OpTime.string(milliseconds: 1_800_000_000_000 + Int64(i)),
                              dev: "mac@aaaaaa", seq: i + 1))
            }
            phone.addRemote(ops, name: "mac@aaaaaa.2027-01.jsonl")
            let start = Date()
            try phone.record([.set("t1", "title", .string("changed"))])
            print("PERF: record() with \(n) ops in the log: \(Int(Date().timeIntervalSince(start) * 1000)) ms")
        }
    }
}

/// MemoryTransport whose put() takes a while, like a slow network.
actor SlowPutTransport: LogTransport {
    private let inner = MemoryTransport()

    func list() async throws -> [RemoteFile] { try await inner.list() }
    func fetch(_ file: RemoteFile) async throws -> Data { try await inner.fetch(file) }
    func put(name: String, content: Data, sha: String?) async throws -> String {
        try await Task.sleep(nanoseconds: 300_000_000)
        return try await inner.put(name: name, content: content, sha: sha)
    }
}
