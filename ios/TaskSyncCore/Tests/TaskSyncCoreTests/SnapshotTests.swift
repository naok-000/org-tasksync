import XCTest
@testable import TaskSyncCore

final class SnapshotTests: XCTestCase {
    /// Snapshots written by the Emacs package, merged with logs (testdata/snapshot.json).
    func testSnapshotVectors() throws {
        let data = try testdata("snapshot.json")
        for c in data["cases"]!.arrayValue! {
            let o = c.objectValue!
            let name = o["name"]!.stringValue!
            checkExpect(name + " / replay", Reducer.reduce(try ops(o["ops"]!)), o["expect"]!)
            let snapshots = try o["snapshots"]!.arrayValue!.map { s -> TaskState in
                let s = s.objectValue!
                return try Snapshot.parse(s["lines"]!.arrayValue!.map { $0.stringValue! },
                                          writer: s["writer"]!.stringValue!, file: name)
            }
            checkExpect(name + " / snapshots",
                        Reducer.reduce(try ops(o["logs"]!), onto: Snapshot.join(snapshots)), o["expect"]!)
        }
        for c in data["invalid"]!.arrayValue! {
            let o = c.objectValue!
            XCTAssertThrowsError(try Snapshot.parse(o["lines"]!.arrayValue!.map { $0.stringValue! },
                                                    writer: o["writer"]!.stringValue!, file: "x"),
                                 o["name"]!.stringValue!)
        }
    }

    func testIncompleteOrUndecryptableFileIsRefused() {
        XCTAssertThrowsError(try Snapshot.lines(of: "{\"v\":3", file: "f", cipher: nil))
        XCTAssertThrowsError(try Snapshot.lines(of: "E1:AAAA\n", file: "f", cipher: nil))
        XCTAssertThrowsError(try Snapshot.lines(of: "", file: "f", cipher: nil))
    }

    // MARK: Randomized: snapshots and logs against replaying every op

    struct Rng: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9e3779b97f4a7c15
            var z = state
            z = (z ^ (z >> 30)) &* 0xbf58476d1ce4e5b9
            z = (z ^ (z >> 27)) &* 0x94d049bb133111eb
            return z ^ (z >> 31)
        }
    }

    /// Random ops of four writers that see each other's ops now and then. One is mostly
    /// offline with its clock behind, so its ops arrive late and sort before ops that a
    /// snapshot already includes.
    static func randomOps(_ count: Int, _ rng: inout Rng) -> [Op] {
        let writers: [(dev: String, skew: Int64, sync: Int)] = [
            ("mac@aaaaaa", 0, 6), ("linux@bbbbbb", 3000, 5), ("iphone@cccccc", -2000, 5), ("ipad@dddddd", -600_000, 1),
        ]
        var seen: [String: [Op]] = [:]
        var all: [Op] = []
        var clock: Int64 = 1_796_000_000_000
        let texts = ["", "a", "b", "c", "本文"]
        for _ in 0..<count {
            clock += Int64.random(in: 0..<2000, using: &rng)
            let w = writers.randomElement(using: &rng)!
            if Int.random(in: 0..<10, using: &rng) < w.sync { seen[w.dev] = all }
            let view = seen[w.dev] ?? []
            let state = Reducer.reduce(view)
            let ids = state.nodes.keys.sorted()
            let id = ids.randomElement(using: &rng)
            let node = id.flatMap { state.nodes[$0] }
            let seq = (all.filter { $0.dev == w.dev }.map(\.seq).max() ?? 0) + 1
            let ms = max(clock + w.skew, (state.maxTs.flatMap(OpTime.milliseconds) ?? 0) + 1)
            let parents: [String?] = [nil] + ids.map { Optional($0) }
            let parent = parents.randomElement(using: &rng)!
            let file = ["a.org", "b.org"].randomElement(using: &rng)!
            var draft: OpDraft
            switch id == nil ? 0 : Int.random(in: 0..<9, using: &rng) {
            case 0, 1:
                var fields: [String: JSONValue] = [:]
                for f in ["title", "body", "todo"] where Bool.random(using: &rng) {
                    fields[f] = .string(f == "todo" ? "TODO" : texts.randomElement(using: &rng)!)
                }
                let newId = (id != nil && Int.random(in: 0..<4, using: &rng) == 1) ? id!
                    : "n\(Int.random(in: 0..<1000, using: &rng))"
                draft = OpDraft(op: .create, id: newId, parent: parent, file: file, fields: fields)
            case 2:
                draft = OpDraft(op: .move, id: id!, parent: parent, file: file)
            case 3, 4, 5:
                let base: String?
                switch Int.random(in: 0..<4, using: &rng) {
                case 0: base = nil
                case 1: base = node!.candidates.randomElement(using: &rng)?.stamp.key
                default: base = node!.bodyKey
                }
                draft = .set(id!, "body", .string(texts.randomElement(using: &rng)!), base: base)
            case 6: draft = .set(id!, "title", .string(texts.randomElement(using: &rng)!))
            case 7: draft = .set(id!, "archived", .bool(Bool.random(using: &rng)))
            default:
                if let c = node!.conflicts.randomElement(using: &rng) {
                    draft = .set(id!, TaskNode.conflictField(c.stamp.key), .string("resolved"))
                } else {
                    draft = .set(id!, "todo", .string("DONE"))
                }
            }
            let op = draft.stamped(ts: OpTime.string(milliseconds: ms), dev: w.dev, seq: seq)
            all.append(op)
            seen[w.dev, default: []].append(op)
        }
        return all
    }

    /// Everything a state says, for comparing two ways of merging the same ops.
    static func summary(_ s: TaskState) -> [String] {
        var rows: [String] = []
        for n in s.nodes.values.sorted(by: { $0.id < $1.id }) {
            var row: [String] = [n.id, "\(n.created)", n.createdStamp?.key ?? "-", n.parent ?? "-", n.file ?? "-"]
            row.append(n.placeStamp.map { "\($0.key)/\($0.op)" } ?? "-")
            for f in n.stamps.keys.sorted() {
                let st = n.stamps[f]!
                row.append("\(f)=\(n.json(f)) by \(st.key)/\(st.op)")
            }
            row.append(n.bodyCreate?.key ?? "-")
            row.append(n.candidates.map(\.stamp.key).sorted().joined(separator: ","))
            row.append(n.conflicts.map { "\($0.value)@\($0.stamp.key)" }.joined(separator: ","))
            row.append(s.effectiveParent(of: n.id) ?? "-")
            row.append(s.effectiveFile(of: n.id))
            row.append("\(s.isEffectivelyArchived(n.id))")
            rows.append(row.joined(separator: " | "))
        }
        rows.append(s.maxTs ?? "-")
        return rows
    }

    func testRandomSnapshotMergeEqualsReplay() throws {
        var failed: [Int] = []
        for seed in 0..<150 {
            var rng = Rng(state: UInt64(seed))
            let all = Self.randomOps(50, &rng)
            var last: [String: Int] = [:]
            for op in all { last[op.dev] = max(op.seq, last[op.dev, default: 0]) }
            var snapshots: [TaskState] = []
            for k in 0..<Int.random(in: 1...3, using: &rng) {
                // Like a device that compacts after merging some of the snapshots.
                var state = Snapshot.join(snapshots.filter { _ in Bool.random(using: &rng) })
                var coverage = state.coverage
                for (w, max) in last.sorted(by: { $0.key < $1.key }) {
                    let c = coverage[w, default: 0]
                    coverage[w] = c + Int.random(in: 0...(max - c), using: &rng)
                }
                state = Reducer.reduce(all.filter { $0.seq <= coverage[$0.dev, default: 0] }, onto: state)
                state.coverage = coverage
                let writer = "dev\(k)@snap0\(k)"
                let text = TestSnapshotWriter.text(state, writer: writer)
                snapshots.append(try Snapshot.parse(try Snapshot.lines(of: text, file: writer, cipher: nil),
                                                    writer: writer, file: writer))
            }
            let want = Self.summary(Reducer.reduce(all))
            let got = Self.summary(Reducer.reduce(all, onto: Snapshot.join(snapshots)))
            if want != got {
                failed.append(seed)
                if failed.count == 1 {
                    for (a, b) in zip(want, got) where a != b { print("want \(a)\ngot  \(b)") }
                }
            }
        }
        XCTAssertEqual(failed, [])
    }
}
