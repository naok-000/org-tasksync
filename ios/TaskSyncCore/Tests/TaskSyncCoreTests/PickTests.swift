import TaskSyncCore
import XCTest

final class PickTests: XCTestCase {
    static let allTests = [
        ("testPickedViewGivesShownValuesAndCandidateIDs", testPickedViewGivesShownValuesAndCandidateIDs),
        ("testConflictsListOtherValuesOfConflictingFields", testConflictsListOtherValuesOfConflictingFields),
        ("testGreaterIDIsComparedInUTF8Bytes", testGreaterIDIsComparedInUTF8Bytes),
        ("testReplacedEventsAreNeverCandidates", testReplacedEventsAreNeverCandidates),
    ]

    func ev(_ id: String, _ value: FieldValue, _ at: String, _ replaces: [String] = [],
        task: String = "t1") -> Event {
        Event(
            id: id, task: task, value: value, replaces: replaces,
            at: EventTime("2026-12-06T\(at).000Z")!, device: "dev-\(id)")
    }

    func testPickedViewGivesShownValuesAndCandidateIDs() throws {
        let v = try Vector.named("conflict-later-at-shown.json")
        let task = "6c1e0000-0000-4000-8000-000000000001"
        let picked = pickedView(v.events)
        XCTAssertEqual(picked.values[task], [.title: .title("Buy soy milk")])
        XCTAssertEqual(
            Set(picked.candidateIDs[FieldKey(task: task, field: .title)]!),
            ["00000000-0000-4000-8000-000000000002", "00000000-0000-4000-8000-000000000003"])
    }

    func testConflictsListOtherValuesOfConflictingFields() {
        let events = [
            ev("1", .title("a"), "10:00:00"), ev("2", .title("b"), "10:01:00"),
            ev("3", .title("a"), "10:02:00"), ev("4", .title("c"), "10:03:00"),
            ev("5", .tags(["x"]), "10:00:00"), ev("6", .tags([]), "10:01:00"),
            ev("7", .todo("DONE"), "10:00:00"), ev("8", .todo("DONE"), "10:01:00"),
            ev("9", .priority(.a), "10:00:00", task: "t2"),
        ]
        let found = conflicts(events)
        XCTAssertEqual(Set(found.keys), ["t1"])
        let items = found["t1"]!
        // Registry order, and values equal to the shown one are left out.
        XCTAssertEqual(items.map(\.field), [.title, .tags])
        XCTAssertEqual(items[0].others.map(\.id), ["3", "2", "1"])
        XCTAssertEqual(items[1].others.map(\.value), [.tags(["x"])])
    }

    func testGreaterIDIsComparedInUTF8Bytes() {
        // U+FF5E sorts after U+1F600 by code unit in UTF-16, but before it in UTF-8.
        let a = ev("\u{FF5E}", .title("a"), "10:00:00")
        let b = ev("\u{1F600}", .title("b"), "10:00:00")
        XCTAssertTrue(b.isShown(over: a))
        XCTAssertEqual(shown([a, b]).id, b.id)
        XCTAssertEqual(shown([b, a]).id, b.id)
    }

    func testReplacedEventsAreNeverCandidates() {
        let events = [
            ev("1", .title("a"), "10:00:00"), ev("2", .title("b"), "10:01:00", ["1", "ghost"]),
        ]
        XCTAssertEqual(candidates(events).values.flatMap { $0 }.map(\.id), ["2"])
        XCTAssertTrue(conflicts(events).isEmpty)
    }
}
