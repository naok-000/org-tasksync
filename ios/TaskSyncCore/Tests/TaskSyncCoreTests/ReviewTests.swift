import XCTest
@testable import TaskSyncCore

/// Reproductions of issues found in review. `XCTExpectFailure` marks a problem
/// that is not fixed yet, so the suite stays green while documenting it.
@MainActor
final class ReviewTests: XCTestCase {
    /// TaskDetailView commits the memo with `TaskActions.set(model.node(id), ...)`,
    /// so `base` is the body stamp at commit time, not when editing started.
    func testBodyEditedDuringSyncOverwritesRemoteEditWithoutConflict() throws {
        let phone = TaskStore(directory: nil, device: "iphone")
        try phone.record([TaskActions.create(title: "メモ", body: "元の本文", todo: "TODO", id: "t1")])
        let opened = phone.state.nodes["t1"]!  // the user starts editing the memo

        // While the editor is open, a sync brings the Mac's edit of the same body.
        phone.addRemote([Op(op: .set, id: "t1", field: "body", value: .string("Mac 版"),
                            base: opened.stamps["body"], ts: "2099-01-01T00:00:00.000Z",
                            dev: "mac", seq: 1)], name: "mac.jsonl")

        // The user finishes editing (what TaskDetailView.commit does).
        try phone.record(TaskActions.set(phone.state.nodes["t1"]!, "body", .string("iPhone 版")))
        let node = phone.state.nodes["t1"]!
        XCTAssertEqual(node.body, "iPhone 版")
        XCTExpectFailure("base is taken at commit time: the Mac's body is lost, not kept as a conflict")
        XCTAssertEqual(node.conflicts.map(\.value), ["Mac 版"])
    }

    /// For comparison: with the stamp seen when editing started, the conflict is kept.
    func testBodyEditWithBaseFromEditStartKeepsConflict() throws {
        let phone = TaskStore(directory: nil, device: "iphone")
        try phone.record([TaskActions.create(title: "メモ", body: "元の本文", todo: "TODO", id: "t1")])
        let opened = phone.state.nodes["t1"]!
        phone.addRemote([Op(op: .set, id: "t1", field: "body", value: .string("Mac 版"),
                            base: opened.stamps["body"], ts: "2099-01-01T00:00:00.000Z",
                            dev: "mac", seq: 1)], name: "mac.jsonl")
        try phone.record([.set("t1", "body", .string("iPhone 版"), base: opened.stamps["body"])])
        XCTAssertEqual(phone.state.nodes["t1"]!.conflicts.map(\.value), ["Mac 版"])
    }

    /// TaskActions.move changes the file of the moved node only.
    func testMoveToAnotherFileLeavesDescendantsInOldFile() throws {
        let phone = TaskStore(directory: nil, device: "iphone")
        try phone.record([
            OpDraft(op: .create, id: "P", parent: nil, file: "a.org", fields: ["title": .string("P")]),
            OpDraft(op: .create, id: "K", parent: "P", file: "a.org", fields: ["title": .string("K")]),
            OpDraft(op: .create, id: "Q", parent: nil, file: "b.org", fields: ["title": .string("Q")]),
        ])
        try phone.record(TaskActions.move(phone.state.nodes["P"]!, under: phone.state.nodes["Q"]!))
        XCTAssertEqual(phone.state.nodes["P"]?.file, "b.org")
        // A child created under K now gets file a.org, where K no longer is (see the
        // Emacs test org-tasksync-review-child-of-moved-subtree-loses-parent).
        XCTExpectFailure("descendants keep the old file")
        XCTAssertEqual(phone.state.nodes["K"]?.file, "b.org")
    }

    /// An operation recorded while a push is in flight waits for the next periodic sync:
    /// the sync scheduled for it returns at once because `isSyncing` is true.
    func testOpRecordedDuringPushIsNotPushedBySyncRequestedForIt() async throws {
        let remote = SlowPutTransport()
        let phone = TaskStore(directory: nil, device: "iphone")
        try phone.record([TaskActions.create(title: "一つ目", todo: "TODO", id: "t1")])
        let first = Task { try await phone.sync(using: remote) }
        try await Task.sleep(for: .milliseconds(100))  // first sync is inside put()
        try phone.record([TaskActions.create(title: "二つ目", todo: "TODO", id: "t2")])
        try await phone.sync(using: remote)  // what AppModel.scheduleSync ends up calling
        try await first.value
        XCTExpectFailure("the second op stays pending until the next 180 s loop or user action")
        XCTAssertEqual(phone.pendingOps.count, 0)
    }

    /// Not a correctness check: prints how long one user action takes with a large log.
    func testRecordCostWithLargeLog() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("review-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        for n in [2_000, 20_000] {
            let phone = TaskStore(directory: dir.appendingPathComponent("\(n)"), device: "iphone")
            var ops: [Op] = []
            for i in 0..<n {
                ops.append(Op(op: .set, id: "t\(i % 500)", field: "title", value: .string("title \(i)"),
                              ts: OpTime.string(milliseconds: 1_800_000_000_000 + Int64(i)),
                              dev: "mac", seq: i + 1))
            }
            phone.addRemote(ops, name: "mac.jsonl")
            let start = Date()
            try phone.record([.set("t1", "title", .string("changed"))])
            print("REVIEW-PERF: record() with \(n) ops in the log: \(Int(Date().timeIntervalSince(start) * 1000)) ms")
        }
    }
}

/// MemoryTransport whose put() takes a while, like a slow network.
actor SlowPutTransport: LogTransport {
    private let inner = MemoryTransport()

    func list() async throws -> [RemoteFile] { try await inner.list() }
    func fetch(_ file: RemoteFile) async throws -> Data { try await inner.fetch(file) }
    func put(name: String, content: Data, sha: String?) async throws -> String {
        try await Task.sleep(for: .milliseconds(300))
        return try await inner.put(name: name, content: content, sha: sha)
    }
}
