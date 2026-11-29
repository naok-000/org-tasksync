import XCTest
@testable import TaskSyncCore

/// Shared test vectors live in <repo>/testdata and are also used by the Emacs tests.
func testdata(_ name: String) throws -> [String: JSONValue] {
    let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()  // TaskSyncCoreTests
        .deletingLastPathComponent()  // Tests
        .deletingLastPathComponent()  // TaskSyncCore
        .deletingLastPathComponent()  // ios
        .deletingLastPathComponent()  // repository root
    let data = try Data(contentsOf: root.appendingPathComponent("testdata/\(name)"))
    return try JSONDecoder().decode([String: JSONValue].self, from: data)
}

final class TimestampTests: XCTestCase {
    func testParseAndFormat() {
        XCTAssertEqual(OrgTimestamp.normalize("<2026-12-05 Sat>"), "2026-12-05")
        XCTAssertEqual(OrgTimestamp.normalize("<2026-12-05 土 9:00 +1w>"), "2026-12-05 09:00 +1w")
        XCTAssertEqual(OrgTimestamp.normalize("<2026-12-05 Sat 10:00-11:30 -2d .+1d>"),
                       "2026-12-05 10:00-11:30 .+1d -2d")
        XCTAssertEqual(OrgTimestamp.normalize("2026-12-05 .+2d/3d"), "2026-12-05 .+2d/3d")
        XCTAssertNil(OrgTimestamp.normalize("tomorrow"))
    }

    func testCivilDate() {
        XCTAssertEqual(CivilDate(year: 2026, month: 2, day: 31).string, "2026-03-03")
        XCTAssertEqual(CivilDate(year: 2026, month: 13, day: 1).string, "2027-01-01")
        XCTAssertEqual(CivilDate(year: 2026, month: 11, day: 29).weekday, 0)
        XCTAssertEqual(CivilDate(days: 0).string, "1970-01-01")
    }

    func testOpTime() {
        XCTAssertEqual(OpTime.normalize("2026-11-28T10:00:00Z"), "2026-11-28T10:00:00.000Z")
        XCTAssertEqual(OpTime.normalize("2026-11-28T10:00:00.5Z"), "2026-11-28T10:00:00.500Z")
        let ms = OpTime.milliseconds("2026-11-28T10:00:00.123Z")!
        XCTAssertEqual(OpTime.string(milliseconds: ms), "2026-11-28T10:00:00.123Z")
        XCTAssertEqual(OpTime.next(after: "2030-01-01T00:00:00.000Z", now: 0),
                       OpTime.milliseconds("2030-01-01T00:00:00.000Z")! + 1)
    }

    /// The same vectors are checked against org-mode itself in the Emacs tests.
    func testRepeatVectors() throws {
        let cases = try testdata("repeat.json")["cases"]!.arrayValue!
        XCTAssertFalse(cases.isEmpty)
        for c in cases {
            let o = c.objectValue!
            let ts = OrgTimestamp(o["ts"]!.stringValue!)!
            let now = LocalDateTime(string: o["now"]!.stringValue!)!
            XCTAssertEqual(ts.repeated(now: now).string, o["expect"]!.stringValue!, "\(ts.string)")
        }
    }
}

final class ReducerTests: XCTestCase {
    func testReduceVectors() throws {
        let cases = try testdata("reduce.json")["cases"]!.arrayValue!
        for c in cases {
            let o = c.objectValue!
            let name = o["name"]!.stringValue!
            let opsData = try JSONEncoder().encode(o["ops"]!)
            let ops = try JSONDecoder().decode([Op].self, from: opsData)
            let state = Reducer.reduce(ops)
            for (id, expected) in o["expect"]!.objectValue! {
                guard let node = state.nodes[id] else { XCTFail("\(name): missing \(id)"); continue }
                for (key, value) in expected.objectValue! {
                    let msg = "\(name) / \(id) / \(key)"
                    switch key {
                    case "created": XCTAssertEqual(node.created, value.boolValue, msg)
                    case "parent": XCTAssertEqual(node.parent, value.stringValue, msg)
                    case "file": XCTAssertEqual(node.file, value.stringValue, msg)
                    case "effective_archived": XCTAssertEqual(state.isEffectivelyArchived(id), value.boolValue, msg)
                    case "conflicts":
                        XCTAssertEqual(node.conflicts.map(\.value),
                                       value.arrayValue!.compactMap { $0.stringValue }, msg)
                    default:
                        var probe = TaskNode(id: id)
                        probe.set(key, value, stamp: "", base: nil)
                        XCTAssertEqual(node.json(key), probe.json(key), msg)
                    }
                }
            }
        }
    }

    func testShuffledInputGivesSameState() throws {
        let cases = try testdata("reduce.json")["cases"]!.arrayValue!
        for c in cases {
            let ops = try JSONDecoder().decode([Op].self, from: JSONEncoder().encode(c.objectValue!["ops"]!))
            let a = Reducer.reduce(ops)
            let b = Reducer.reduce((ops + ops).shuffled())
            XCTAssertEqual(a.nodes, b.nodes)
        }
    }
}

final class CodecTests: XCTestCase {
    func testRoundTripAndPartialLine() throws {
        let op = Op(op: .set, id: "a", field: "body", value: .string("日本語\n二行目"),
                    base: nil, ts: "2026-11-28T10:00:00.000Z", dev: "iphone", seq: 1)
        let line = try LineCodec.encode(op, cipher: nil)
        XCTAssertTrue(line.contains("\"base\":null"))
        XCTAssertFalse(line.contains("\n"))
        let parsed = LineCodec.parse(line + "\n" + "{\"v\":1,\"op\":\"set\"", cipher: nil)
        XCTAssertEqual(parsed.ops, [op])
        XCTAssertEqual(parsed.unreadable, 0)
        let broken = LineCodec.parse("garbage\n" + line + "\n", cipher: nil)
        XCTAssertEqual(broken.ops.count, 1)
        XCTAssertEqual(broken.unreadable, 1)
    }

    func testCreateEncodesNullParent() throws {
        let d = TaskActions.create(title: "x", todo: "TODO", id: "id1")
        let line = try LineCodec.encode(d.stamped(ts: "2026-11-28T10:00:00.000Z", dev: "iphone", seq: 1), cipher: nil)
        XCTAssertTrue(line.contains("\"parent\":null"))
        XCTAssertTrue(line.contains("\"file\":\"inbox.org\""))
    }

    #if canImport(CryptoKit)
    func testCryptoVectorsFromOtherImplementations() throws {
        let data = try testdata("crypto.json")
        let cipher = try ChaChaPolyCipher(base64Key: data["key"]!.stringValue!)
        for c in data["cases"]!.arrayValue! {
            let o = c.objectValue!
            let line = o["line"]!.stringValue!
            let sealed = Data(base64Encoded: String(line.dropFirst(3)))!
            let plain = try cipher.open(sealed)
            XCTAssertEqual(String(decoding: plain, as: UTF8.self), o["plaintext"]!.stringValue!)
        }
        let op = Op(op: .set, id: "a", field: "title", value: .string("秘密"),
                    ts: "2026-11-28T10:00:00.000Z", dev: "iphone", seq: 1)
        let line = try LineCodec.encode(op, cipher: cipher)
        XCTAssertTrue(line.hasPrefix("E1:"))
        XCTAssertEqual(LineCodec.decode(Substring(line), cipher: cipher), op)
        let other = try ChaChaPolyCipher(base64Key: ChaChaPolyCipher.generateKey())
        XCTAssertNil(LineCodec.decode(Substring(line), cipher: other))
    }
    #endif
}

final class ActionTests: XCTestCase {
    let now = LocalDateTime(string: "2026-11-29 10:00")!

    func node(_ id: String = "t", scheduled: String? = nil, deadline: String? = nil) -> TaskNode {
        var n = TaskNode(id: id)
        n.created = true
        n.title = "x"
        n.todo = "TODO"
        n.scheduled = scheduled
        n.deadline = deadline
        return n
    }

    func testCompleteRepeatingMovesDatesButKeepsTodo() {
        let n = node(scheduled: "2026-11-27 +1w", deadline: "2026-11-28")
        let drafts = TaskActions.complete(n, keywords: .default, now: now)
        XCTAssertEqual(drafts, [.set("t", "scheduled", .string("2026-12-04 +1w"))])
    }

    func testCompletePlain() {
        let drafts = TaskActions.complete(node(deadline: "2026-11-28"), keywords: .default, now: now)
        XCTAssertEqual(drafts, [.set("t", "todo", .string("DONE"))])
    }

    func testPostponeAndCancel() {
        XCTAssertEqual(TaskActions.postpone(node(scheduled: "2026-11-30 10:00 +1d")),
                       [.set("t", "scheduled", .string("2026-12-01 10:00 +1d"))])
        XCTAssertEqual(TaskActions.postpone(node(deadline: "2026-11-30")),
                       [.set("t", "deadline", .string("2026-12-01"))])
        XCTAssertEqual(TaskActions.cancel(node(), keywords: .default), [.set("t", "todo", .string("CANCELLED"))])
    }

    func testSanitize() {
        XCTAssertEqual(TaskActions.sanitizeBody("* 見出し\n**太字**\n:END:\n本文  \n\n"),
                       " * 見出し\n**太字**\n :END:\n本文")
        XCTAssertEqual(TaskActions.sanitizeTitle("一行目\n二行目 "), "一行目 二行目")
        XCTAssertEqual(TaskActions.parseTags("#健康 仕事, a:b 健康"), ["健康", "仕事", "a", "b"])
    }

    func testSetOnlyWhenChanged() {
        var n = node()
        n.body = "abc"
        n.stamps["body"] = "S"
        XCTAssertEqual(TaskActions.set(n, "body", .string("abc")), [])
        XCTAssertEqual(TaskActions.set(n, "body", .string("abd")), [.set("t", "body", .string("abd"), base: "S")])
    }
}

final class AgendaTests: XCTestCase {
    func testSectionsAndOrder() {
        var state = TaskState()
        func add(_ id: String, _ title: String, todo: String? = "TODO", priority: String? = nil,
                 scheduled: String? = nil, deadline: String? = nil, archived: Bool = false, parent: String? = nil) {
            var n = TaskNode(id: id)
            n.created = true; n.title = title; n.todo = todo; n.priority = priority
            n.scheduled = scheduled; n.deadline = deadline; n.archived = archived; n.parent = parent
            state.nodes[id] = n
        }
        add("a", "期限切れ", deadline: "2026-11-26")
        add("b", "予定が過去", scheduled: "2026-11-27")
        add("c", "今日の期限", deadline: "2026-11-29")
        add("d", "今日の予定 A", priority: "A", scheduled: "2026-11-29")
        add("e", "今日の予定 C", priority: "C", scheduled: "2026-11-29")
        add("f", "来週", scheduled: "2026-12-04")
        add("g", "ずっと先", deadline: "2027-01-10")
        add("h", "日付なし")
        add("i", "完了済み", todo: "DONE", deadline: "2026-11-29")
        add("j", "アーカイブの子", deadline: "2026-11-29", parent: "k")
        add("k", "アーカイブ", todo: nil, archived: true)
        add("l", "見出し", todo: nil, deadline: "2026-11-29")
        let today = CivilDate(year: 2026, month: 11, day: 29)

        let week = Agenda.sections(state, today: today, range: .week)
        XCTAssertEqual(week.map(\.kind), [.overdue, .today, .upcoming])
        XCTAssertEqual(week[0].items.map(\.id), ["a"])
        XCTAssertEqual(week[1].items.map(\.id), ["b", "c", "d", "e"])
        XCTAssertEqual(week[2].items.map(\.id), ["f"])
        XCTAssertEqual(week[0].items[0].dateLabel, "期限 11/26（3日超過）")
        XCTAssertEqual(week[1].items[0].dateLabel, "予定 11/27（2日前）")

        XCTAssertEqual(Agenda.sections(state, today: today, range: .today).map(\.kind), [.overdue, .today])
        let all = Agenda.sections(state, today: today, range: .all)
        XCTAssertEqual(all.map(\.kind), [.overdue, .today, .upcoming, .later, .undated])
        XCTAssertTrue(Agenda.sections(TaskState(), today: today, range: .all).isEmpty)
    }
}

@MainActor
final class StoreTests: XCTestCase {
    func testTwoDevicesThroughTransport() async throws {
        let remote = MemoryTransport()
        let phone = TaskStore(directory: nil, device: "iphone")
        let draft = TaskActions.create(title: "歯医者の予約", todo: "TODO", deadline: "2026-12-05", id: "t1")
        try phone.record([draft])
        XCTAssertEqual(phone.pendingOps.count, 1)
        try await phone.sync(using: remote)
        XCTAssertEqual(phone.pendingOps.count, 0)

        // Another device (e.g. Emacs on a Mac) appends to its own file.
        await remote.write("mac.jsonl",
            "{\"v\":1,\"op\":\"set\",\"id\":\"t1\",\"field\":\"todo\",\"value\":\"DONE\",\"ts\":\"2099-01-01T00:00:00.000Z\",\"dev\":\"mac\",\"seq\":1}\n")
        try await phone.sync(using: remote)
        XCTAssertEqual(phone.state.nodes["t1"]?.todo, "DONE")
        XCTAssertEqual(phone.devices.map(\.name), ["iphone", "mac"])

        // New ops come after everything seen (hybrid logical clock).
        try phone.record(TaskActions.set(phone.state.nodes["t1"]!, "todo", .string("TODO")))
        XCTAssertEqual(phone.state.nodes["t1"]?.todo, "TODO")
        try await phone.sync(using: remote)
        let text = await remote.content(of: "iphone.jsonl")!
        XCTAssertEqual(text.split(separator: "\n").count, 2)
        XCTAssertTrue(text.hasSuffix("\n"))
    }

    func testReinstallAdoptsOwnRemoteLogAndRenumbers() async throws {
        let remote = MemoryTransport()
        let first = TaskStore(directory: nil, device: "iphone")
        try first.record([TaskActions.create(title: "一", todo: "TODO", id: "a")])
        try await first.sync(using: remote)

        // Fresh install, offline capture before the first sync: seq 1 is reused locally.
        let second = TaskStore(directory: nil, device: "iphone")
        try second.record([TaskActions.create(title: "二", todo: "TODO", id: "b")])
        try await second.sync(using: remote)
        XCTAssertEqual(Set(second.state.nodes.keys), ["a", "b"])
        let text = await remote.content(of: "iphone.jsonl")!
        let ops = LineCodec.parse(text, cipher: nil).ops
        XCTAssertEqual(ops.map(\.seq), [1, 2])
        XCTAssertEqual(ops.map(\.id), ["a", "b"])
    }

    func testPersistence() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let a = TaskStore(directory: dir, device: "iphone")
        try a.record([TaskActions.create(title: "保存される", todo: "TODO", id: "p")])
        let b = TaskStore(directory: dir, device: "ignored")
        XCTAssertEqual(b.device, "iphone")
        XCTAssertEqual(b.state.nodes["p"]?.title, "保存される")
        XCTAssertEqual(b.pendingOps.count, 1)
    }
}
