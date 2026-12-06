import XCTest

@testable import TaskSyncCore

final class ViewTests: XCTestCase {
    static let allTests = [
        ("testTasksCarryTheirPickedValues", testTasksCarryTheirPickedValues),
        ("testAgendaUsesTheEarlierOfScheduledAndDeadline", testAgendaUsesTheEarlierOfScheduledAndDeadline),
        ("testAgendaOrdersByDateThenTimeThenTitle", testAgendaOrdersByDateThenTimeThenTitle),
        ("testAgendaIgnoresRepeatersAndWarnings", testAgendaIgnoresRepeatersAndWarnings),
        ("testAgendaLeavesOutArchivedAndUndatedTasks", testAgendaLeavesOutArchivedAndUndatedTasks),
        ("testOutlineNestsChildrenUnderTheirParents", testOutlineNestsChildrenUnderTheirParents),
        ("testOutlineLeavesOutArchivedTasks", testOutlineLeavesOutArchivedTasks),
        ("testOutlineBreaksALoopByTheRule", testOutlineBreaksALoopByTheRule),
        ("testOutlineShowsALoopOnlyAMalformedLogCanLeave", testOutlineShowsALoopOnlyAMalformedLogCanLeave),
        ("testArchivedListsArchivedTasks", testArchivedListsArchivedTasks),
        ("testConflictListGivesEveryCandidate", testConflictListGivesEveryCandidate),
        ("testNoConflictWhenCandidatesAgree", testNoConflictWhenCandidatesAgree),
        ("testUnsentTasksAreMarked", testUnsentTasksAreMarked),
        ("testTasksWithoutTitleOrParentAreNotTasks", testTasksWithoutTitleOrParentAreNotTasks),
    ]

    func model(_ events: [Event], pending: Set<String> = []) -> TaskModel {
        TaskModel(events: events, pendingIDs: pending)
    }

    func titles(_ nodes: [OutlineNode]) -> [String] {
        nodes.map { n in
            n.children.isEmpty ? n.task.title : "\(n.task.title)(\(titles(n.children).joined(separator: ",")))"
        }
    }

    func testTasksCarryTheirPickedValues() {
        let events = seed("t1", "Buy milk", todo: "TODO", scheduled: "<2026-12-07 Mon>")
            + [
                ev("p", "t1", .priority(.b), "11:00:00", replaces: ["t1-priority"]),
                ev("g", "t1", .tags(["home"]), "11:00:00", replaces: ["t1-tags"]),
                ev("d", "t1", .deadline("not a stamp"), "11:00:00", replaces: ["t1-deadline"]),
            ]
        let t = model(events).tasks[tid("t1")]
        XCTAssertEqual(t?.title, "Buy milk")
        XCTAssertEqual(t?.todo, "TODO")
        XCTAssertEqual(t?.priority, .b)
        XCTAssertEqual(t?.tags, ["home"])
        XCTAssertEqual(t?.scheduled, stamp("<2026-12-07 Mon>"))
        XCTAssertNil(t?.deadline, "text that is not a timestamp is not a date")
        XCTAssertEqual(t?.parent, .file("a.org"))
        XCTAssertEqual(t?.archived, false)
    }

    func testAgendaUsesTheEarlierOfScheduledAndDeadline() {
        let events = seed("a", "A", scheduled: "<2026-12-12 Sat>", deadline: "<2026-12-11 Fri>")
            + seed("b", "B", scheduled: "<2026-12-05 Sat>", deadline: "<2026-12-20 Sun>")
            + seed("c", "C", scheduled: "<2026-12-08 Tue>", deadline: "<2026-12-08 Tue>")
            + seed("d", "D", scheduled: nil, deadline: "<2026-12-09 Wed>")
        let items = model(events).agenda()
        XCTAssertEqual(items.map(\.task.title), ["B", "C", "D", "A"])
        XCTAssertEqual(items.map(\.kind), [.scheduled, .scheduled, .deadline, .deadline])
        XCTAssertEqual(items[3].date, stamp("<2026-12-11 Fri>"))
    }

    func testAgendaOrdersByDateThenTimeThenTitle() {
        let events = seed("a", "z late", scheduled: "<2026-12-09 Wed 10:00>")
            + seed("b", "y untimed", scheduled: "<2026-12-09 Wed>")
            + seed("c", "x early", scheduled: "<2026-12-09 Wed 08:30>")
            + seed("d", "b same", scheduled: "<2026-12-09 Wed 10:00>")
            + seed("e", "next day", scheduled: "<2026-12-10 Thu 00:01>")
            + seed("f", "earlier", scheduled: "<2026-12-08 Tue 23:59>")
        XCTAssertEqual(
            model(events).agenda().map(\.task.title),
            ["earlier", "y untimed", "x early", "b same", "z late", "next day"])
    }

    func testAgendaIgnoresRepeatersAndWarnings() {
        let events = seed("a", "weekly", scheduled: "<2026-12-09 Wed +1w>")
            + seed("b", "warned", deadline: "<2026-12-08 Tue -3d>")
            + seed("c", "plain", scheduled: "<2026-12-09 Wed>")
            + seed("d", "both", scheduled: "<2026-12-20 Sun .+1m>", deadline: "<2026-12-15 Tue --2d>")
        let items = model(events).agenda()
        XCTAssertEqual(items.map(\.task.title), ["warned", "plain", "weekly", "both"])
        XCTAssertEqual(items[3].date.text, "<2026-12-15 Tue --2d>")
    }

    func testAgendaLeavesOutArchivedAndUndatedTasks() {
        let events = seed("a", "shown", scheduled: "<2026-12-09 Wed>")
            + seed("b", "archived", scheduled: "<2026-12-09 Wed>", archived: true)
            + seed("c", "undated")
            + seed("d", "done still shown", todo: "DONE", scheduled: "<2026-12-09 Wed>")
        XCTAssertEqual(model(events).agenda().map(\.task.title), ["done still shown", "shown"])
    }

    func testOutlineNestsChildrenUnderTheirParents() {
        let events = seed("a", "Work", parent: "file:b.org")
            + seed("b", "Home", parent: "file:a.org")
            + seed("c", "Zeta", parent: "a") + seed("d", "Alpha", parent: "a")
            + seed("e", "Deep", parent: "d")
            + seed("f", "Same", parent: "file:a.org") + seed("g", "Same", parent: "file:a.org")
        let tree = model(events).outline()
        XCTAssertEqual(titles(tree), ["Home", "Same", "Same", "Work(Alpha(Deep),Zeta)"])
        XCTAssertEqual(tree[1].task.id, tid("f"), "equal titles are ordered by ID")
    }

    func testOutlineLeavesOutArchivedTasks() {
        let events = seed("a", "Parent") + seed("b", "Child", parent: "a", archived: true)
            + seed("c", "Old", archived: true)
            + seed("d", "Orphan", parent: "c") + seed("e", "Lost", parent: "nowhere")
        XCTAssertEqual(titles(model(events).outline()), ["Lost", "Orphan", "Parent"])
    }

    func testOutlineBreaksALoopByTheRule() {
        // Mac moved A under B, the phone moved B under A, neither seeing the other.
        let events = seed("a", "A") + seed("b", "B")
            + [
                ev("mv-a", "a", .parent("b"), "10:00:00", replaces: ["a-parent"]),
                ev("mv-b", "b", .parent("a"), "10:05:00", replaces: ["b-parent"]),
            ]
        let m = model(events)
        XCTAssertEqual(titles(m.outline()), ["B(A)"], "the newer move is set aside")
        XCTAssertEqual(m.tasks[tid("b")]?.parent, .file("a.org"))
        XCTAssertTrue(m.tasks[tid("b")]?.hasConflict == true, "the set-aside move shows as a conflict")
    }

    func testOutlineShowsALoopOnlyAMalformedLogCanLeave() {
        // Moves that replace nothing present cannot be set aside.
        let events = [
            ev("1", "a", .title("A")), ev("2", "b", .title("B")),
            ev("3", "a", .parent("b")), ev("4", "b", .parent("a")),
        ]
        XCTAssertEqual(titles(model(events).outline()), ["A(B)"])
    }

    func testArchivedListsArchivedTasks() {
        let events = seed("a", "Live") + seed("b", "Zed", archived: true)
            + seed("c", "Ant", parent: "b", archived: true)
        XCTAssertEqual(model(events).archived().map(\.title), ["Ant", "Zed"])
    }

    func testConflictListGivesEveryCandidate() throws {
        let events = seed("a", "Buy milk")
            + [
                ev("t-mac", "a", .title("Buy oat milk"), "10:00:00", replaces: ["a-title"], device: "mac"),
                ev("t-phone", "a", .title("Buy soy milk"), "10:05:00", replaces: ["a-title"], device: "iphone"),
                ev("tags-1", "a", .tags(["x"]), "10:00:00", replaces: ["a-tags"], device: "mac"),
                ev("tags-2", "a", .tags(["y"]), "10:01:00", replaces: ["a-tags"], device: "iphone"),
            ] + seed("b", "Quiet")
        let list = model(events).conflictList()
        XCTAssertEqual(list.count, 1)
        XCTAssertEqual(list[0].task.id, tid("a"))
        XCTAssertEqual(list[0].fields.map(\.field), [.title, .tags])
        let title = list[0].fields[0].candidates
        XCTAssertEqual(title.map(\.eventID), ["t-phone", "t-mac"])
        XCTAssertEqual(title.map(\.value), [.title("Buy soy milk"), .title("Buy oat milk")])
        XCTAssertEqual(title.map(\.device), ["iphone", "mac"])
        XCTAssertEqual(title.map(\.isShown), [true, false])
        XCTAssertEqual(title[1].at.text, "2026-12-06T10:00:00.000Z")
        XCTAssertEqual(model(events).tasks[tid("a")]?.title, "Buy soy milk")
    }

    func testNoConflictWhenCandidatesAgree() {
        let events = seed("a", "Same")
            + [
                ev("x", "a", .title("New"), "10:00:00", replaces: ["a-title"]),
                ev("y", "a", .title("New"), "10:01:00", replaces: ["a-title"]),
            ]
        XCTAssertEqual(model(events).conflictList(), [])
        XCTAssertEqual(model(events).tasks[tid("a")]?.hasConflict, false)
    }

    func testUnsentTasksAreMarked() {
        let events = seed("a", "Sent") + seed("b", "Waiting")
        let m = model(events, pending: ["b-title"])
        XCTAssertEqual(m.tasks[tid("a")]?.isUnsent, false)
        XCTAssertEqual(m.tasks[tid("b")]?.isUnsent, true)
    }

    func testTasksWithoutTitleOrParentAreNotTasks() {
        let events = [ev("1", "a", .title("no parent")), ev("2", "b", .parent("file:a.org"))]
        XCTAssertTrue(model(events).tasks.isEmpty)
    }
}
