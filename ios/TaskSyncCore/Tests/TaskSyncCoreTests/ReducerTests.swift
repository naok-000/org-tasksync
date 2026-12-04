import XCTest
@testable import TaskSyncCore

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

    /// Preambles are for Emacs: the app keeps them in the state but shows nothing of them.
    func testPreamblesAreNotShown() {
        let ops = [
            Op(op: .create, id: "t1", parent: nil, file: "work.org", fields: ["title": .string("x")],
               ts: "2026-11-28T10:00:00.000Z", dev: "mac@aaaaaa", seq: 1),
            Op(op: .create, id: "#file/work.org", parent: nil, file: "work.org",
               fields: ["body": .string("#+TITLE: 仕事\n#+TODO: TODO WAIT | DONE")],
               ts: "2026-11-28T10:00:01.000Z", dev: "mac@aaaaaa", seq: 2),
            Op(op: .set, id: "#file/old.org", field: "archived", value: .bool(true),
               ts: "2026-11-28T10:00:02.000Z", dev: "mac@aaaaaa", seq: 3),
        ]
        let state = Reducer.reduce(ops)
        XCTAssertEqual(state.visibleNodes.map(\.id), ["t1"])
        XCTAssertEqual(state.archivedNodes.map(\.id), [])
        XCTAssertEqual(state.children(of: nil).map(\.id), ["t1"])
        XCTAssertEqual(state.keywords, .default)
        XCTAssertEqual(TaskState.preambleFile(of: "#file/work.org"), "work.org")
        XCTAssertNil(TaskState.preambleFile(of: "t1"))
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
