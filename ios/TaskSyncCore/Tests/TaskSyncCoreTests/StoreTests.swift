import XCTest
@testable import TaskSyncCore

@MainActor
final class StoreTests: XCTestCase {
    func testTwoDevicesThroughTransport() async throws {
        let remote = MemoryTransport()
        let phone = TaskStore(directory: nil, device: "iphone")
        XCTAssertTrue(phone.writer.hasPrefix("iphone@"))
        let draft = TaskActions.create(title: "歯医者の予約", todo: "TODO", deadline: "2026-12-05", id: "t1")
        try phone.record([draft], now: OpTime.milliseconds("2026-11-30T23:59:59.000Z")!)
        XCTAssertEqual(phone.pendingOps.count, 1)
        try await phone.sync(using: remote)
        XCTAssertEqual(phone.pendingOps.count, 0)
        let november = phone.writer + ".2026-11.jsonl"
        let novemberText = await remote.content(of: november)
        XCTAssertNotNil(novemberText)

        // Another device (e.g. Emacs on a Mac) appends to its own file.
        await remote.write("mac@aaaaaa.2099-01.jsonl",
            "{\"v\":2,\"op\":\"set\",\"id\":\"t1\",\"field\":\"todo\",\"value\":\"DONE\",\"ts\":\"2099-01-01T00:00:00.000Z\",\"dev\":\"mac@aaaaaa\",\"seq\":1}\n")
        try await phone.sync(using: remote)
        XCTAssertEqual(phone.state.nodes["t1"]?.todo, "DONE")
        XCTAssertEqual(phone.writers.map(\.name), ["iphone", "mac"])

        // New ops come after everything seen (hybrid logical clock), so in a new month file.
        try phone.record(TaskActions.set(phone.state.nodes["t1"]!, "todo", .string("TODO")))
        XCTAssertEqual(phone.state.nodes["t1"]?.todo, "TODO")
        try await phone.sync(using: remote)
        let text = await remote.content(of: phone.writer + ".2099-01.jsonl")!
        XCTAssertEqual(text.split(separator: "\n").count, 1)
        XCTAssertTrue(text.hasSuffix("\n"))
        let novemberAfter = await remote.content(of: november)!
        XCTAssertEqual(novemberAfter.split(separator: "\n").count, 1)
    }

    func testReinstallWritesAsANewWriter() async throws {
        let remote = MemoryTransport()
        let first = TaskStore(directory: nil, device: "iphone")
        try first.record([TaskActions.create(title: "一", todo: "TODO", id: "a")])
        try await first.sync(using: remote)

        // Fresh install with the same name, offline capture before the first sync.
        let second = TaskStore(directory: nil, device: "iphone")
        XCTAssertNotEqual(first.writer, second.writer)
        try second.record([TaskActions.create(title: "二", todo: "TODO", id: "b")])
        try await second.sync(using: remote)
        try await first.sync(using: remote)
        XCTAssertEqual(Set(second.state.nodes.keys), ["a", "b"])
        XCTAssertEqual(first.state.nodes.keys.sorted(), second.state.nodes.keys.sorted())
        XCTAssertEqual(first.skipped.total, 0)
    }

    func testLostPutReplyIsRecovered() async throws {
        let remote = MemoryTransport()
        let phone = TaskStore(directory: nil, device: "iphone")
        try phone.record([TaskActions.create(title: "一", todo: "TODO", id: "a")])
        try await phone.sync(using: remote)
        // The server stores a newer version of our file than we know about.
        let name = try await remote.list().first!.name
        await remote.write(name, await remote.content(of: name)!)
        try phone.record([TaskActions.create(title: "二", todo: "TODO", id: "b")])
        try await phone.sync(using: remote)
        XCTAssertEqual(phone.pendingOps.count, 0)
        let stored = await remote.content(of: name)!
        XCTAssertEqual(stored.split(separator: "\n").count, 2)
    }

    func testOwnFileWithForeignLinesIsNotOverwritten() async throws {
        let remote = MemoryTransport()
        let phone = TaskStore(directory: nil, device: "iphone")
        try phone.record([TaskActions.create(title: "一", todo: "TODO", id: "a")])
        try await phone.sync(using: remote)
        // Another install (a restored copy) wrote under the same writer id.
        let name = try await remote.list().first!.name
        let foreign = await remote.content(of: name)! + "{\"v\":2}\n"
        await remote.write(name, foreign)
        try phone.record([TaskActions.create(title: "二", todo: "TODO", id: "b")])
        do {
            try await phone.sync(using: remote)
            XCTFail("expected writerInUse")
        } catch TransportError.writerInUse {}
        let after = await remote.content(of: name)
        XCTAssertEqual(after, foreign)
    }

    func testRecordFailsWhenItCannotBeSaved() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let phone = TaskStore(directory: dir, device: "iphone")
        // A directory where the store file should be makes writing fail.
        try FileManager.default.createDirectory(at: dir.appendingPathComponent("store.json"),
                                                withIntermediateDirectories: true)
        XCTAssertThrowsError(try phone.record([TaskActions.create(title: "x", todo: "TODO", id: "a")]))
        XCTAssertNil(phone.state.nodes["a"])
        XCTAssertTrue(phone.pendingOps.isEmpty)
    }

    func testDestinationChangedDuringSync() async throws {
        let old = SlowPutTransport()
        let phone = TaskStore(directory: nil, device: "iphone")
        try phone.record([TaskActions.create(title: "一", todo: "TODO", id: "a")])
        let running = Task { try await phone.sync(using: old) }
        try await Task.sleep(nanoseconds: 100_000_000)  // inside put() to the old destination
        phone.resetRemote()
        try await running.value
        // What went to the old destination is not counted as sent to the new one.
        XCTAssertEqual(phone.pendingOps.count, 1)
    }

    func testPersistence() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let a = TaskStore(directory: dir, device: "iphone")
        try a.record([TaskActions.create(title: "保存される", todo: "TODO", id: "p")])
        let b = TaskStore(directory: dir, device: "ignored")
        XCTAssertEqual(b.device, "iphone")
        XCTAssertEqual(b.writer, a.writer)
        XCTAssertEqual(b.state.nodes["p"]?.title, "保存される")
        XCTAssertEqual(b.pendingOps.count, 1)
    }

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
            {"v":4,"op":"set","id":"a","field":"title","value":"x","ts":"2026-12-01T00:00:00.000Z","dev":"mac@aaaaaa","seq":1}
            {"v":2,"op":"delete","id":"a","ts":"2026-12-01T00:00:00.000Z","dev":"mac@aaaaaa","seq":2}
            E1:AAAA
            {"v":2,"op":"set","id":"a","field":"title","value":"x","ts":"2026-12-01T00:00:00.000Z","dev":"linux@cccccc","seq":3}

            """)
        let phone = TaskStore(directory: nil, device: "iphone")
        try await phone.sync(using: remote)
        XCTAssertEqual(phone.skipped, TaskStore.Skipped(undecryptable: 1, unsupported: 2, invalid: 1))
    }

    // MARK: Snapshots

    /// A snapshot written by an Emacs that includes `ops`.
    func snapshot(of ops: [Op], writer: String = "mac@aaaaaa") -> (String, String) {
        var state = Reducer.reduce(ops)
        for op in ops { state.coverage[op.dev] = max(op.seq, state.coverage[op.dev, default: 0]) }
        return (writer + ".snapshot.jsonl", TestSnapshotWriter.text(state, writer: writer))
    }

    func testPhoneDeletesItsFilesASnapshotIncludes() async throws {
        let remote = MemoryTransport()
        let phone = TaskStore(directory: nil, device: "iphone")
        try phone.record([TaskActions.create(title: "一", todo: "TODO", id: "t1")])
        try await phone.sync(using: remote)
        let first = phone.writer + "." + String(phone.allOps[0].ts.prefix(7)) + ".jsonl"
        let pushed = await remote.content(of: first)
        XCTAssertNotNil(pushed)

        let (name, text) = snapshot(of: phone.allOps)
        await remote.write(name, text)
        try await phone.sync(using: remote)
        let deleted = await remote.content(of: first)
        XCTAssertNil(deleted)
        XCTAssertTrue(phone.allOps.isEmpty)
        XCTAssertEqual(phone.state.nodes["t1"]?.title, "一")
        XCTAssertEqual(phone.writers.first { $0.isThisDevice }?.lastSeq, 1)

        // Numbering goes on after the deleted ops, in a file of new lines only.
        try phone.record(TaskActions.set(phone.state.nodes["t1"]!, "todo", .string("DONE")))
        XCTAssertEqual(phone.allOps.map(\.seq), [2])
        try await phone.sync(using: remote)
        let files = try await remote.list().map(\.name).filter { $0.hasPrefix(phone.writer) }
        XCTAssertEqual(files.count, 1)
        let content = await remote.content(of: files[0])
        XCTAssertEqual(content?.split(separator: "\n").count, 1)

        let other = TaskStore(directory: nil, device: "ipad")
        try await other.sync(using: remote)
        XCTAssertEqual(other.state.nodes["t1"]?.title, "一")
        XCTAssertEqual(other.state.nodes["t1"]?.todo, "DONE")
    }

    func testUnusableSnapshotStopsTheSync() async throws {
        let remote = MemoryTransport()
        await remote.write("mac@aaaaaa.snapshot.jsonl",
                           "{\"v\":4,\"snapshot\":\"mac@aaaaaa\",\"covers\":{},\"max_ts\":\"\",\"nodes\":0}\n")
        let phone = TaskStore(directory: nil, device: "iphone")
        try phone.record([TaskActions.create(title: "一", todo: "TODO", id: "t1")])
        do {
            try await phone.sync(using: remote)
            XCTFail("the sync went on")
        } catch let e as Snapshot.Unusable {
            XCTAssertEqual(e.file, "mac@aaaaaa.snapshot.jsonl")
        }
        XCTAssertEqual(phone.pendingOps.count, 1)
    }

    /// A log file deleted before the snapshot that includes it arrives is kept meanwhile.
    func testVanishedLogIsKeptUntilASnapshotIncludesIt() async throws {
        let remote = MemoryTransport()
        let line = "{\"v\":3,\"op\":\"create\",\"id\":\"m1\",\"parent\":null,\"file\":\"inbox.org\",\"fields\":{\"title\":\"Mac\"},\"ts\":\"2026-12-01T00:00:00.000Z\",\"dev\":\"mac@aaaaaa\",\"seq\":1}\n"
        await remote.write("mac@aaaaaa.2026-12.jsonl", line)
        let phone = TaskStore(directory: nil, device: "iphone")
        try await phone.sync(using: remote)
        let ops = phone.allOps
        try await remote.delete(name: "mac@aaaaaa.2026-12.jsonl", sha: try await remote.list()[0].sha)
        try await phone.sync(using: remote)
        XCTAssertEqual(phone.state.nodes["m1"]?.title, "Mac")
        let (name, text) = snapshot(of: ops)
        await remote.write(name, text)
        try await phone.sync(using: remote)
        XCTAssertTrue(phone.allOps.isEmpty)
        XCTAssertEqual(phone.state.nodes["m1"]?.title, "Mac")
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
