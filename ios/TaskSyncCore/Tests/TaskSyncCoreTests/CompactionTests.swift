import XCTest
@testable import TaskSyncCore

final class CompactionTests: XCTestCase {
    /// The same vectors are used by the Emacs tests.
    func testCompactVectors() throws {
        for c in try testdata("compact.json")["cases"]!.arrayValue! {
            let o = c.objectValue!
            let ops = try JSONDecoder().decode([Op].self, from: JSONEncoder().encode(o["ops"]!))
            let plan = Compaction.plan(ops, writer: o["writer"]!.stringValue!)
            let keys = { (a: Compaction.Action) in plan.filter { $0.value == a }.keys.sorted() }
            let name = o["name"]!.stringValue!
            XCTAssertEqual(keys(.drop), o["drop"]!.arrayValue!.compactMap(\.stringValue).sorted(), name)
            XCTAssertEqual(keys(.stub), o["stub"]!.arrayValue!.compactMap(\.stringValue).sorted(), name)
        }
    }

    func testStubLineRoundTrip() throws {
        let op = Op(op: .set, id: "t1", field: "body", value: .string("本文"), base: "mac@aaaaaa:1",
                    ts: "2026-12-01T00:00:00.000Z", dev: "iphone@bbbbbb", seq: 2)
        let line = try LineCodec.encode(op.stub, cipher: nil)
        XCTAssertFalse(line.contains("value"))
        XCTAssertEqual(LineCodec.decode(Substring(line), writer: "iphone@bbbbbb", cipher: nil), .op(op.stub))
        XCTAssertTrue(op.stub.isStub)
        XCTAssertFalse(op.isStub)
    }

    func testGitHubFetchesTheListedVersion() {
        let t = GitHubTransport(owner: "o", repo: "r", token: "t")
        XCTAssertEqual(t.url("3f2a", api: "git/blobs").absoluteString, "https://api.github.com/repos/o/r/git/blobs/3f2a")
        XCTAssertEqual(t.url("log").absoluteString, "https://api.github.com/repos/o/r/contents/log")
    }

    // MARK: Randomized: compaction must not change the merged state (§9.3)

    /// Deterministic random numbers, so that a failing seed can be replayed.
    struct SplitMix: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E3779B97F4A7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
            z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
            return z ^ (z >> 31)
        }
    }

    final class Writer {
        let name: String
        let skew: Int64
        var log: [Op] = []    // as compacted
        var full: [Op] = []   // as written
        var pulled: [String: (log: [Op], full: [Op])] = [:]
        init(name: String, skew: Int64) { self.name = name; self.skew = skew }

        func view(full useFull: Bool = false) -> [Op] {
            (useFull ? full : log) + pulled.values.flatMap { useFull ? $0.full : $0.log }
        }
    }

    /// Everything about a node except its conflicts.
    struct NodeForm: Equatable {
        var node: TaskNode
        var parent: String?
        var file: String
        var archived: Bool

        init(_ state: TaskState, _ id: String) {
            node = state.nodes[id]!
            node.conflicts = []
            parent = state.effectiveParent(of: id)
            file = state.effectiveFile(of: id)
            archived = state.isEffectivelyArchived(id)
        }
    }

    /// Differences between `want` and `got`. Unless `exact`, a conflict may be missing
    /// when its op is stubbed, and one may be added when its text is that of a stubbed op.
    func differences(_ want: TaskState, _ got: TaskState, exact: Bool, stubbed: [String: Op]) -> [String] {
        var problems: [String] = []
        if want.maxTs != got.maxTs { problems.append("max ts \(want.maxTs ?? "") / \(got.maxTs ?? "")") }
        for id in Set(want.nodes.keys).union(got.nodes.keys) {
            guard want.nodes[id] != nil, got.nodes[id] != nil else {
                problems.append("\(id) only on one side")
                continue
            }
            if NodeForm(want, id) != NodeForm(got, id) { problems.append("\(id) differs") }
            let a = Set(want.nodes[id]!.conflicts.map { "\($0.stamp.key)=\($0.value)" })
            let b = Set(got.nodes[id]!.conflicts.map { "\($0.stamp.key)=\($0.value)" })
            if exact {
                if a != b { problems.append("conflicts of \(id): \(a) / \(b)") }
                continue
            }
            for c in a.subtracting(b) {
                let key = String(c.prefix { $0 != "=" })
                if stubbed[key] == nil { problems.append("conflict \(c) of \(id) lost") }
            }
            let texts = Set(stubbed.values.filter { $0.id == id }.compactMap { $0.value?.stringValue })
            for c in b.subtracting(a) {
                let text = String(c.drop { $0 != "=" }.dropFirst())
                if !texts.contains(text) { problems.append("conflict \(c) of \(id) added") }
            }
        }
        return problems
    }

    var compacted = (dropped: 0, stubbed: 0, written: 0)

    func run(seed: UInt64, steps: Int) -> [String] {
        var rng = SplitMix(state: seed)
        func pick<T>(_ a: [T]) -> T { a[Int(rng.next() % UInt64(a.count))] }
        func chance(_ n: Int, in d: Int) -> Bool { Int(rng.next() % UInt64(d)) < n }
        let texts = ["", "a", "b", "a\nb"]
        let writers = ["a@w00001", "b@w00002", "c@w00003"].map {
            Writer(name: $0, skew: Int64(rng.next() % 20000) - 10000)
        }
        var clock: Int64 = 1_796_000_000_000
        var ids: [String] = []
        var stubbed: [String: Op] = [:]
        // Views match at every step only when delivery is causal (§9.3).
        let causal = seed % 2 == 0

        for step in 0..<steps {
            clock += Int64(rng.next() % 3000) + 1
            let w = pick(writers)
            let r = rng.next() % 20
            if r < 3 {
                if causal {
                    // A pull fetches every log, as git does.
                    for o in writers where o !== w { w.pulled[o.name] = (o.log, o.full) }
                } else {
                    // One file at a time, as Syncthing may deliver.
                    let o = pick(writers.filter { $0 !== w })
                    w.pulled[o.name] = (o.log, o.full)
                }
            } else if r < 5 {
                let before = Reducer.reduce(w.view())
                let plan = Compaction.plan(w.view(), writer: w.name)
                w.log = w.log.compactMap { op in
                    switch plan[op.key] {
                    case .drop?: compacted.dropped += 1; return nil
                    case .stub?: compacted.stubbed += 1; stubbed[op.key] = op; return op.stub
                    case nil: return op
                    }
                }
                let problems = differences(before, Reducer.reduce(w.view()), exact: true, stubbed: stubbed)
                if !problems.isEmpty { return ["\(w.name) changed its own state by compacting"] + problems }
            } else {
                let state = Reducer.reduce(w.view())
                let created = state.nodes.values.filter(\.created).map(\.id).sorted()
                let id = created.isEmpty || chance(1, in: 10) ? ids.randomElement(using: &rng) : pick(created)
                var draft: OpDraft
                if id == nil || chance(1, in: 12) {
                    let new = "n\(ids.count)"
                    ids.append(new)
                    var fields: [String: JSONValue] = ["title": .string("t\(rng.next() % 5)")]
                    if chance(1, in: 2) { fields["body"] = .string(pick(texts)) }
                    draft = OpDraft(op: .create, id: new, parent: created.isEmpty || chance(1, in: 2) ? nil : pick(created),
                                    file: pick(["inbox.org", "a.org"]), fields: fields)
                } else {
                    let id = id!
                    let node = state.nodes[id]
                    switch rng.next() % 8 {
                    case 0: draft = .set(id, "title", .string("t\(rng.next() % 5)"))
                    case 1: draft = .set(id, "todo", pick([.string("TODO"), .string("DONE"), .null]))
                    case 2: draft = .set(id, "archived", .bool(chance(1, in: 2)))
                    case 3: draft = OpDraft(op: .move, id: id, parent: created.isEmpty ? nil : pick(created),
                                            file: pick(["inbox.org", "b.org"]))
                    case 4:
                        if let c = node?.openConflicts.first {
                            draft = .set(id, TaskNode.conflictField(c.stamp.key), .string("resolved"))
                        } else {
                            draft = OpDraft(op: .create, id: id, file: "inbox.org", fields: ["todo": .string("TODO")])
                        }
                    default: draft = .set(id, "body", .string(pick(texts)), base: node?.bodyKey)
                    }
                }
                let ms = max(clock + w.skew, (state.maxTs.flatMap(OpTime.milliseconds) ?? 0) + 1)
                let op = draft.stamped(ts: OpTime.string(milliseconds: ms), dev: w.name, seq: w.full.count + 1)
                w.log.append(op)
                w.full.append(op)
                compacted.written += 1
            }
            for v in writers where causal && step % 3 == 0 {
                let problems = differences(Reducer.reduce(v.view(full: true)), Reducer.reduce(v.view()),
                                           exact: false, stubbed: stubbed)
                if !problems.isEmpty { return ["view of \(v.name)"] + problems }
            }
        }
        for v in writers { for o in writers where o !== v { v.pulled[o.name] = (o.log, o.full) } }
        let first = Reducer.reduce(writers[0].view())
        var problems = differences(Reducer.reduce(writers[0].view(full: true)), first, exact: false, stubbed: stubbed)
        for v in writers.dropFirst() {
            problems += differences(first, Reducer.reduce(v.view()), exact: true, stubbed: stubbed)
        }
        return problems
    }

    func testRandomizedCompactionKeepsTheState() {
        for seed in 0..<40 as Range<UInt64> {
            let problems = run(seed: seed, steps: 150)
            XCTAssertTrue(problems.isEmpty, "seed \(seed): \(problems.prefix(5))")
        }
        print("PERF randomized compaction: \(compacted.written) ops written, \(compacted.dropped) dropped, \(compacted.stubbed) stubbed")
    }
}

@MainActor
final class StoreCompactionTests: XCTestCase {
    func lines(_ remote: MemoryTransport, _ name: String) async -> Int {
        await remote.content(of: name)?.split(separator: "\n").count ?? 0
    }

    func testCompactionReplacesPushedFiles() async throws {
        let remote = MemoryTransport()
        let phone = TaskStore(directory: nil, device: "iphone")
        phone.compactMinLines = nil
        let now = OpTime.milliseconds("2026-12-01T00:00:00.000Z")!
        try phone.record([TaskActions.create(title: "一", todo: "TODO", id: "a")], now: now)
        for i in 0..<6 {
            try phone.record([.set("a", "todo", .string(i % 2 == 0 ? "DONE" : "TODO"))], now: now)
        }
        try phone.record([.set("a", "body", .string("一行"), base: nil)], now: now)
        try phone.record([.set("a", "body", .string("二行"), base: phone.state.nodes["a"]!.bodyKey)], now: now)
        try await phone.sync(using: remote)
        let name = phone.writer + ".2026-12.jsonl"
        let lines1 = await lines(remote, name)
        XCTAssertEqual(lines1, 9)

        // Unpushed edits are compacted too.
        try phone.record([.set("a", "title", .string("二"))], now: now)
        try phone.record([.set("a", "title", .string("三"))], now: now)
        let before = phone.state.nodes
        XCTAssertEqual(phone.pendingOps.count, 2)
        XCTAssertEqual(try phone.compact(), 7)  // 5 todo, 1 title, 1 body stub
        XCTAssertEqual(phone.state.nodes, before)
        XCTAssertEqual(phone.pendingOps.map(\.seq), [11])
        try await phone.sync(using: remote)
        let text = await remote.content(of: name)!
        XCTAssertEqual(text.split(separator: "\n").count, 5)  // create, last todo, body stub, body, title
        XCTAssertTrue(text.contains("\"base\":null,\"dev\""))  // the stub has no value

        // Another device reads the replaced file.
        let other = TaskStore(directory: nil, device: "ipad")
        try await other.sync(using: remote)
        XCTAssertEqual(other.state.nodes["a"]?.title, "三")
        XCTAssertEqual(other.state.nodes["a"]?.body, "二行")
        XCTAssertEqual(other.state.nodes["a"]?.todo, "TODO")
        XCTAssertEqual(other.state.nodes["a"]?.conflicts, [])

        // A reply lost after the replacement: the remote copy is a version of ours.
        await remote.write(name, await remote.content(of: name)!)
        try phone.record([.set("a", "title", .string("四"))], now: now)
        try await phone.sync(using: remote)
        let lines2 = await lines(remote, name)
        XCTAssertEqual(lines2, 6)
        XCTAssertEqual(phone.pendingOps.count, 0)
    }

    func testCompactionEmptiesOldMonth() async throws {
        let remote = MemoryTransport()
        let phone = TaskStore(directory: nil, device: "iphone")
        phone.compactMinLines = nil
        // A change that arrived before its heading's create, alone in November.
        try phone.record([.set("a", "todo", .string("DONE"))], now: OpTime.milliseconds("2026-11-30T00:00:00.000Z")!)
        try phone.record([TaskActions.create(title: "一", todo: "TODO", id: "a")],
                         now: OpTime.milliseconds("2026-12-01T00:00:00.000Z")!)
        try phone.record([.set("a", "todo", .string("NEXT"))], now: OpTime.milliseconds("2026-12-01T00:00:01.000Z")!)
        try await phone.sync(using: remote)
        XCTAssertEqual(try phone.compact(), 1)
        try await phone.sync(using: remote)
        let november = await remote.content(of: phone.writer + ".2026-11.jsonl")
        XCTAssertEqual(november, "")
        let december = await lines(remote, phone.writer + ".2026-12.jsonl")
        XCTAssertEqual(december, 2)
        XCTAssertEqual(phone.pendingOps.count, 0)
    }

    func testCompactionRunsDuringSync() async throws {
        let remote = MemoryTransport()
        let phone = TaskStore(directory: nil, device: "iphone")
        phone.compactMinLines = 8
        try phone.record([TaskActions.create(title: "一", todo: "TODO", id: "a")])
        for i in 0..<7 { try phone.record([.set("a", "todo", .string(i % 2 == 0 ? "DONE" : "TODO"))]) }
        try await phone.sync(using: remote)
        let text = try await remote.list().map { $0.name }
        XCTAssertEqual(text.count, 1)
        let lines5 = await lines(remote, text[0])
        XCTAssertEqual(lines5, 2)
        try phone.record([.set("a", "title", .string("二"))])
        try await phone.sync(using: remote)
        let lines6 = await lines(remote, text[0])
        XCTAssertEqual(lines6, 3)
    }
}
