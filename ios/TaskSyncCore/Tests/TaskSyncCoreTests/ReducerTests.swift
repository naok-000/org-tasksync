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

    /// With no done keyword every Emacs knows, completing writes nothing.
    func testNoCommonDoneKeyword() {
        let configs = [("mac@aaaaaa", "FINISHED"), ("linux@cccccc", "CLOSED")].map { writer, done in
            Op(op: .set, id: TaskState.configPrefix + writer, field: "keywords",
               value: .object(["active": .strings(["TODO"]), "done": .strings([done])]),
               ts: "2026-11-01T00:00:00.000Z", dev: writer, seq: 1)
        }
        let task = Op(op: .create, id: "t", parent: nil, file: "inbox.org",
                      fields: ["title": .string("x"), "todo": .string("TODO")],
                      ts: "2026-11-01T00:00:01.000Z", dev: "iphone@bbbbbb", seq: 1)
        let state = Reducer.reduce(configs + [task])
        XCTAssertNil(state.keywords.doneKeyword)
        XCTAssertEqual(TaskActions.complete(state.nodes["t"]!, keywords: state.keywords,
                                            now: LocalDateTime(string: "2026-11-02 09:00")!), [])
    }
}
