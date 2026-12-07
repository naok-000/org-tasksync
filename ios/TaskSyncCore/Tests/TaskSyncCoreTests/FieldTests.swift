import TaskSyncCore
import XCTest

final class FieldTests: XCTestCase {
    static let allTests = [
        ("testEveryFieldAcceptsItsOwnKindAndNothingElse", testEveryFieldAcceptsItsOwnKindAndNothingElse),
    ]

    func testEveryFieldAcceptsItsOwnKindAndNothingElse() {
        let s = JSONValue.string("x")
        let samples: [JSONValue] = [.null, .bool(true), .number(1), s, .string("A"), .array([]),
            .array([s]), .array([.number(1)]), .object([:])]
        let accepted: [Field: [JSONValue]] = [
            .title: [s, .string("A")], .body: [s, .string("A")], .parent: [s, .string("A")],
            .todo: [.null, s, .string("A")], .scheduled: [.null, s, .string("A")],
            .deadline: [.null, s, .string("A")], .priority: [.null, .string("A")],
            .tags: [.array([]), .array([s])], .archived: [.bool(true)],
        ]
        for f in Field.allCases {
            for j in samples {
                XCTAssertEqual(f.value(from: j) != nil, accepted[f]!.contains(j), "\(f) \(j)")
            }
        }
        XCTAssertNil(Field.priority.value(from: .string("D")))
        XCTAssertNil(Field.priority.value(from: .string("a")))
        XCTAssertEqual(accepted.count, Field.allCases.count)
    }
}
