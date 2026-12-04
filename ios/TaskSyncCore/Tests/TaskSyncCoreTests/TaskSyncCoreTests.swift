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
        XCTAssertNil(OpTime.milliseconds("2026-11-28T10:00:00Z"))
        XCTAssertNil(OpTime.milliseconds("2026-11-28 10:00:00.000Z"))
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
    /// The same vectors are used by the Emacs tests.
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
                    case "effective_parent": XCTAssertEqual(state.effectiveParent(of: id), value.stringValue, msg)
                    case "effective_file": XCTAssertEqual(state.effectiveFile(of: id), value.stringValue, msg)
                    case "effective_archived": XCTAssertEqual(state.isEffectivelyArchived(id), value.boolValue, msg)
                    case "conflicts":
                        XCTAssertEqual(node.conflicts.map(\.value),
                                       value.arrayValue!.compactMap { $0.stringValue }, msg)
                    default:
                        var probe = TaskNode(id: id)
                        probe.set(key, value, stamp: Stamp(ts: "", dev: "", seq: 0), base: nil)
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
            XCTAssertEqual(a.effectiveParents, b.effectiveParents)
        }
    }

    func testKeywordsAreMergedAndExpire() {
        func config(_ writer: String, active: [String], done: [String], ts: String, seq: Int = 1) -> Op {
            Op(op: .set, id: TaskState.configPrefix + writer, field: "keywords",
               value: .object(["active": .strings(active), "done": .strings(done)]),
               ts: ts, dev: writer, seq: seq)
        }
        let mac = config("mac@aaaaaa", active: ["TODO", "NEXT", "WAIT"], done: ["DONE", "CANCELLED"],
                         ts: "2026-11-01T00:00:00.000Z")
        let linux = config("linux@cccccc", active: ["TODO", "NEXT"], done: ["DONE", "WAIT"],
                           ts: "2026-11-02T00:00:00.000Z")
        var kw = Reducer.reduce([mac, linux]).keywords
        // Order of the smallest writer (linux); only keywords both know; WAIT is done on one.
        XCTAssertEqual(kw.active, ["TODO", "NEXT"])
        XCTAssertEqual(kw.done, ["DONE", "WAIT"])
        XCTAssertTrue(kw.isDone("CANCELLED"))
        XCTAssertTrue(kw.isDone("WAIT"))
        // Sixty days later the Linux configuration is no longer used.
        let later = config("mac@aaaaaa", active: ["TODO", "NEXT", "WAIT"], done: ["DONE", "CANCELLED"],
                           ts: "2027-01-05T00:00:00.000Z", seq: 2)
        kw = Reducer.reduce([mac, linux, later]).keywords
        XCTAssertEqual(kw.all, ["TODO", "NEXT", "WAIT", "DONE", "CANCELLED"])
        XCTAssertEqual(Reducer.reduce([Op]()).keywords, .default)
    }
}

final class FormatTests: XCTestCase {
    /// testdata/format.json: text rules and line parsing, shared with the Emacs tests.
    func testFormatVectors() throws {
        let data = try testdata("format.json")
        func pairs(_ key: String) -> [(String, JSONValue)] {
            data[key]!.arrayValue!.map { p in (p.arrayValue![0].stringValue!, p.arrayValue![1]) }
        }
        for (input, out) in pairs("sanitize_title") { XCTAssertEqual(TaskActions.sanitizeTitle(input), out.stringValue) }
        for (input, out) in pairs("sanitize_body") { XCTAssertEqual(TaskActions.sanitizeBody(input), out.stringValue) }
        for (input, out) in pairs("timestamps") { XCTAssertEqual(OrgTimestamp.normalize(input), out.stringValue) }
        for (input, out) in pairs("file_names") { XCTAssertEqual(Writer.writer(ofFile: input), out.stringValue, input) }
        let crlf = data["crlf_log"]!.objectValue!
        XCTAssertEqual(LineCodec.parse(crlf["text"]!.stringValue!, writer: crlf["writer"]!.stringValue!,
                                       cipher: nil).ops.count, crlf["ops"]!.integral)
        for c in data["lines"]!.arrayValue! {
            let o = c.objectValue!
            let line = o["line"]!.stringValue!
            let result: String
            switch LineCodec.decode(Substring(line), writer: o["writer"]!.stringValue!, cipher: nil) {
            case .op: result = "op"
            case .unsupported: result = "unsupported"
            case .invalid: result = "invalid"
            case .undecryptable: result = "undecryptable"
            }
            XCTAssertEqual(result, o["result"]!.stringValue!, line)
        }
    }
}

final class CodecTests: XCTestCase {
    func testRoundTripAndPartialLine() throws {
        let op = Op(op: .set, id: "a", field: "body", value: .string("日本語\n二行目"),
                    base: nil, ts: "2026-11-28T10:00:00.000Z", dev: "iphone@bbbbbb", seq: 1)
        let line = try LineCodec.encode(op, cipher: nil)
        XCTAssertTrue(line.contains("\"base\":null"))
        XCTAssertTrue(line.contains("\"v\":2"))
        XCTAssertFalse(line.contains("\n"))
        let parsed = LineCodec.parse(line + "\n" + "{\"v\":2,\"op\":\"set\"", writer: "iphone@bbbbbb", cipher: nil)
        XCTAssertEqual(parsed.ops, [op])
        XCTAssertEqual(parsed.skipped, 0)
        let broken = LineCodec.parse("garbage\n" + line + "\n", writer: "iphone@bbbbbb", cipher: nil)
        XCTAssertEqual(broken.ops.count, 1)
        XCTAssertEqual(broken.invalid, 1)
        // A line under another writer's file name is not used.
        XCTAssertEqual(LineCodec.parse(line + "\n", writer: "mac@aaaaaa", cipher: nil).invalid, 1)
    }

    func testCreateEncodesNullParent() throws {
        let d = TaskActions.create(title: "x", todo: "TODO", id: "id1")
        let line = try LineCodec.encode(d.stamped(ts: "2026-11-28T10:00:00.000Z", dev: "iphone@bbbbbb", seq: 1), cipher: nil)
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
                    ts: "2026-11-28T10:00:00.000Z", dev: "iphone@bbbbbb", seq: 1)
        let line = try LineCodec.encode(op, cipher: cipher)
        XCTAssertTrue(line.hasPrefix("E1:"))
        XCTAssertEqual(LineCodec.decode(Substring(line), writer: op.dev, cipher: cipher), .op(op))
        let other = try ChaChaPolyCipher(base64Key: ChaChaPolyCipher.generateKey())
        XCTAssertEqual(LineCodec.decode(Substring(line), writer: op.dev, cipher: other), .undecryptable)
        XCTAssertEqual(LineCodec.decode(Substring(line), writer: op.dev, cipher: nil), .undecryptable)
    }
    #endif
}

final class ActionTests: XCTestCase {
    let keywords = Keywords(active: ["TODO", "NEXT"], done: ["DONE", "CANCELLED"])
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
        let drafts = TaskActions.complete(n, keywords: keywords, now: now)
        XCTAssertEqual(drafts, [.set("t", "scheduled", .string("2026-12-04 +1w"))])
    }

    func testCompletePlain() {
        let drafts = TaskActions.complete(node(deadline: "2026-11-28"), keywords: keywords, now: now)
        XCTAssertEqual(drafts, [.set("t", "todo", .string("DONE"))])
    }

    func testPostponeAndCancel() {
        XCTAssertEqual(TaskActions.postpone(node(scheduled: "2026-11-30 10:00 +1d")),
                       [.set("t", "scheduled", .string("2026-12-01 10:00 +1d"))])
        XCTAssertEqual(TaskActions.postpone(node(deadline: "2026-11-30")),
                       [.set("t", "deadline", .string("2026-12-01"))])
        XCTAssertEqual(TaskActions.cancel(node(), keywords: keywords), [.set("t", "todo", .string("CANCELLED"))])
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
        n.stamps["body"] = Stamp(ts: "2026-11-28T10:00:00.000Z", dev: "mac@aaaaaa", seq: 3)
        XCTAssertEqual(TaskActions.set(n, "title", .string("x")), [])
        XCTAssertEqual(TaskActions.editBody(n, "abc", seen: n.bodyKey), [])
        XCTAssertEqual(TaskActions.editBody(n, "abd", seen: "mac@aaaaaa:2"),
                       [.set("t", "body", .string("abd"), base: "mac@aaaaaa:2")])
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
        state.resolveTree()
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

    func testDeadlinesShowUpWithinTheirWarningPeriod() {
        var state = TaskState()
        func add(_ id: String, deadline: String? = nil, scheduled: String? = nil) {
            var n = TaskNode(id: id)
            n.created = true; n.title = id; n.todo = "TODO"; n.deadline = deadline; n.scheduled = scheduled
            state.nodes[id] = n
        }
        add("in3", deadline: "2026-12-02")
        add("in10", deadline: "2026-12-09")
        add("in20", deadline: "2026-12-19")
        add("in5-warn2", deadline: "2026-12-04 -2d")
        add("in10-warn2w", deadline: "2026-12-09 -2w")
        add("sched3", scheduled: "2026-12-02")
        state.resolveTree()
        let today = CivilDate(year: 2026, month: 11, day: 29)
        let todayView = Agenda.sections(state, today: today, range: .today)
        XCTAssertEqual(todayView.map(\.kind), [.dueSoon])
        XCTAssertEqual(Set(todayView[0].items.map(\.id)), ["in3", "in10", "in10-warn2w"])
        XCTAssertEqual(todayView[0].items.first?.dateLabel, "期限 12/2（3日後）")
        let week = Agenda.sections(state, today: today, range: .week)
        XCTAssertEqual(week.map(\.kind), [.upcoming, .dueSoon])
        XCTAssertEqual(Set(week[0].items.map(\.id)), ["in3", "in5-warn2", "sched3"])
        XCTAssertEqual(Set(week[1].items.map(\.id)), ["in10", "in10-warn2w"])
    }
}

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
        XCTAssertEqual(phone.devices.map(\.name), ["iphone", "mac"])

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
}
