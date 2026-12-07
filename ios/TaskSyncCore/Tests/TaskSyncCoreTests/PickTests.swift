import TaskSyncCore
import XCTest

final class PickTests: XCTestCase {
    static let allTests = [
        ("testPickedViewGivesShownValuesAndCandidateIDs", testPickedViewGivesShownValuesAndCandidateIDs),
        ("testConflictsListOtherValuesOfConflictingFields", testConflictsListOtherValuesOfConflictingFields),
        ("testGreaterIDIsComparedInUTF8Bytes", testGreaterIDIsComparedInUTF8Bytes),
        ("testReplacedEventsAreNeverCandidates", testReplacedEventsAreNeverCandidates),
        ("testNewestMoveOfALoopIsSetAside", testNewestMoveOfALoopIsSetAside),
        ("testLoopRuleRepeatsOnTheSameTask", testLoopRuleRepeatsOnTheSameTask),
        ("testMoveReplacingNothingPresentIsNotSetAside", testMoveReplacingNothingPresentIsNotSetAside),
        ("testANewestMoveThatReplacesNothingPresentLeavesTheOlderMoveToBeSetAside", testANewestMoveThatReplacesNothingPresentLeavesTheOlderMoveToBeSetAside),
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
            // An older candidate equal to the shown value is not an "other".
            ev("10", .title("p"), "10:00:00", task: "t3"), ev("11", .title("q"), "10:01:00", task: "t3"),
            ev("12", .title("p"), "10:02:00", task: "t3"),
        ]
        let found = conflicts(events)
        XCTAssertEqual(Set(found.keys), ["t1", "t3"])
        XCTAssertEqual(found["t3"]!.map(\.field), [.title])
        XCTAssertEqual(found["t3"]![0].others.map(\.id), ["11"])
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

    func created(_ id: String, _ task: String) -> Event {
        ev(id, .parent("file:inbox.org"), "09:00:00", task: task)
    }

    func testNewestMoveOfALoopIsSetAside() {
        let events = [
            created("c1", "A"), created("c2", "B"),
            ev("m1", .parent("B"), "10:00:00", ["c1"], task: "A"),
            ev("m2", .parent("A"), "10:01:00", ["c2"], task: "B"),
        ]
        let picked = pick(events)
        XCTAssertEqual(picked[FieldKey(task: "A", field: .parent)]!.map(\.id), ["m1"])
        // B shows what m2 replaced; m2 stays as the conflict.
        XCTAssertEqual(picked[FieldKey(task: "B", field: .parent)]!.map(\.id), ["c2", "m2"])
        XCTAssertEqual(
            pickedView(events).candidateIDs[FieldKey(task: "B", field: .parent)], ["m2"])
        XCTAssertEqual(pickedView(events).values["B"], [.parent: .parent("file:inbox.org")])
        XCTAssertEqual(conflicts(events)["B"]!.map(\.field), [.parent])
        XCTAssertNil(conflicts(events)["A"])
    }

    func testLoopRuleRepeatsOnTheSameTask() {
        let events = [
            created("c1", "A"), created("c2", "B"), created("c3", "C"),
            ev("m1", .parent("B"), "10:03:00", ["c1"], task: "A"),
            ev("m2", .parent("C"), "10:04:00", ["c2"], task: "B"),
            ev("m3", .parent("A"), "10:05:00", ["c3"], task: "C"),
            ev("m4", .parent("B"), "10:06:00", ["m3"], task: "C"),
        ]
        let picked = pick(events)
        // m4 closes C-B-C and is set aside, then m3 closes C-A-B-C and is too.
        XCTAssertEqual(picked[FieldKey(task: "C", field: .parent)]!.map(\.id), ["c3", "m4"])
        XCTAssertEqual(picked[FieldKey(task: "A", field: .parent)]!.map(\.id), ["m1"])
        XCTAssertEqual(picked[FieldKey(task: "B", field: .parent)]!.map(\.id), ["m2"])
    }

    func testMoveReplacingNothingPresentIsNotSetAside() {
        let events = [
            ev("m1", .parent("B"), "10:00:00", ["gone"], task: "A"),
            ev("m2", .parent("A"), "10:01:00", [], task: "B"),
        ]
        XCTAssertEqual(pick(events)[FieldKey(task: "A", field: .parent)]!.map(\.id), ["m1"])
        XCTAssertEqual(pick(events)[FieldKey(task: "B", field: .parent)]!.map(\.id), ["m2"])
    }

    func testANewestMoveThatReplacesNothingPresentLeavesTheOlderMoveToBeSetAside() {
        let events = [
            created("c1", "A"), created("c2", "B"),
            ev("m1", .parent("B"), "10:00:00", ["c1"], task: "A"),
            ev("m2", .parent("A"), "10:01:00", ["gone"], task: "B"),
        ]
        let picked = pick(events)
        XCTAssertEqual(picked[FieldKey(task: "B", field: .parent)]!.map(\.id), ["m2", "c2"])
        XCTAssertEqual(picked[FieldKey(task: "A", field: .parent)]!.map(\.id), ["c1", "m1"])
        XCTAssertEqual(pickedView(events).values["A"], [.parent: .parent("file:inbox.org")])
    }
}
