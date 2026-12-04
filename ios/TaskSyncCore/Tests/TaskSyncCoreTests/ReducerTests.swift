import XCTest
@testable import TaskSyncCore

final class ReducerTests: XCTestCase {
    /// The same vectors are used by the Emacs tests.
    func testReduceVectors() throws {
        let cases = try testdata("reduce.json")["cases"]!.arrayValue!
        for c in cases {
            let o = c.objectValue!
            let name = o["name"]!.stringValue!
            checkExpect(name, Reducer.reduce(try ops(o["ops"]!)), o["expect"]!)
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
