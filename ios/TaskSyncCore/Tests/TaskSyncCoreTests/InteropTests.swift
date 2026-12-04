import XCTest
@testable import TaskSyncCore

/// Steps of the end-to-end test with the Emacs package (scripts/interop.sh). Each step
/// runs only when INTEROP_DIR and INTEROP_STEP are set; the Emacs steps run in between
/// on the same directory (emacs/test/org-tasksync-interop.el).
@MainActor
final class InteropTests: XCTestCase {
    var env: [String: String] { ProcessInfo.processInfo.environment }

    func store() throws -> (TaskStore, DirectoryTransport) {
        guard let dir = env["INTEROP_DIR"] else { throw XCTSkip("INTEROP_DIR is not set") }
        let root = URL(fileURLWithPath: dir)
        let store = TaskStore(directory: root.appendingPathComponent("iphone-store"), device: "iphone")
        #if canImport(CryptoKit)
        if let key = env["INTEROP_KEY"] { store.cipher = try ChaChaPolyCipher(base64Key: key) }
        #endif
        return (store, DirectoryTransport(directory: root.appendingPathComponent("log")))
    }

    func node(_ store: TaskStore, _ title: String) throws -> TaskNode {
        try XCTUnwrap(store.state.visibleNodes.first { $0.title == title }, "no heading \(title)")
    }

    /// After the Mac created the headings: complete, reschedule, capture, move, edit.
    func testStep1Phone() async throws {
        guard env["INTEROP_STEP"] == "1" else { throw XCTSkip("not this step") }
        let (store, transport) = try store()
        try await store.sync(using: transport)
        XCTAssertEqual(store.skipped.total, 0)
        let keywords = store.state.keywords
        XCTAssertEqual(keywords.active, ["TODO", "NEXT"])

        let now = LocalDateTime(string: "2026-11-29 10:00")!
        let milk = try node(store, "牛乳を買う")
        try store.record(TaskActions.complete(milk, keywords: keywords, now: now))
        try store.record(TaskActions.set(milk, "deadline", .string("2026-12-05")))
        try store.record(TaskActions.editBody(try node(store, "牛乳を買う"), "iPhone で書いたメモ",
                                              seen: milk.bodyKey))
        try store.record(TaskActions.complete(try node(store, "ゴミ出し"), keywords: keywords, now: now))
        let chores = try node(store, "家事")
        try store.record([TaskActions.create(title: "電球を替える", body: "* 見出しに見える行\n普通の行",
                                             todo: keywords.todoKeyword, tags: ["買い物"],
                                             parent: chores, in: store.state)])
        try store.record(TaskActions.move(chores, under: try node(store, "仕事"), in: store.state))
        try store.record(TaskActions.archive(try node(store, "古いタスク")))
        try await store.sync(using: transport)
        XCTAssertTrue(store.pendingOps.isEmpty)
    }

    /// After the Mac applied step 1 and edited a title: everything agrees.
    func testStep3Phone() async throws {
        guard env["INTEROP_STEP"] == "3" else { throw XCTSkip("not this step") }
        let (store, transport) = try store()
        try await store.sync(using: transport)
        XCTAssertEqual(store.skipped.total, 0)
        let bulb = try node(store, "電球を替える（LED）")
        let chores = try node(store, "家事")
        let work = try node(store, "仕事")
        XCTAssertEqual(store.state.effectiveParent(of: bulb.id), chores.id)
        XCTAssertEqual(store.state.effectiveParent(of: chores.id), work.id)
        XCTAssertEqual(store.state.effectiveFile(of: bulb.id), "work.org")
        let milk = try node(store, "牛乳を買う")
        XCTAssertEqual(milk.todo, "DONE")
        XCTAssertEqual(milk.body, "Mac で直したメモ")
        XCTAssertEqual(milk.conflicts.map(\.value), ["iPhone で書いたメモ"])
        XCTAssertTrue(milk.openConflicts.isEmpty)
        XCTAssertEqual(try node(store, "ゴミ出し").scheduled, "2026-12-04 +1w")
        XCTAssertEqual(try node(store, "Mac で足したタスク").parent, work.id)
        XCTAssertNil(store.state.visibleNodes.first { $0.title == "古いタスク" })
        // The Mac compacted its log: its first body edit is a stub now.
        XCTAssertEqual(try node(store, "Mac で足したタスク").body, "清書")
        XCTAssertTrue(store.allOps.contains { $0.isStub && $0.dev.hasPrefix("mac@") })

        // Toggle a state a few times, then compact and send the rewritten file.
        for kw in ["TODO", "DONE", "TODO"] {
            try store.record(TaskActions.set(try node(store, "牛乳を買う"), "todo", .string(kw)))
        }
        let before = store.state.nodes
        XCTAssertEqual(try store.compact(), 3)
        XCTAssertEqual(store.state.nodes, before)
        try await store.sync(using: transport)
        XCTAssertTrue(store.pendingOps.isEmpty)
    }
}
