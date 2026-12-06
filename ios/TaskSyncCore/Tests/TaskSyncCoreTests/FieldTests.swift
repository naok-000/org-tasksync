import TaskSyncCore
import XCTest

final class FieldTests: XCTestCase {
    static let allTests = [
        ("testEmptyForms", testEmptyForms),
        ("testEveryFieldAcceptsItsOwnKindAndNothingElse", testEveryFieldAcceptsItsOwnKindAndNothingElse),
        ("testEmptyFormIsAValueOfTheField", testEmptyFormIsAValueOfTheField),
    ]

    func testEmptyForms() {
        for f in Field.allCases {
            switch f {
            case .tags: XCTAssertEqual(f.emptyJSON, .array([]))
            case .archived: XCTAssertEqual(f.emptyJSON, .bool(false))
            default: XCTAssertEqual(f.emptyJSON, .null, f.rawValue)
            }
        }
    }

    func testEmptyFormIsAValueOfTheField() {
        // title, body and parent have no empty value in the registry's
        // sense: null is not a title, but the empty string is.
        for f in Field.allCases {
            let v = f.value(from: f.emptyJSON)
            switch f {
            case .title, .body, .parent: XCTAssertNil(v, f.rawValue)
            default: XCTAssertEqual(v?.field, f, f.rawValue)
            }
        }
    }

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
