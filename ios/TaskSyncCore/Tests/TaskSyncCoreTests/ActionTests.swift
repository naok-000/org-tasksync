import XCTest
@testable import TaskSyncCore

final class ActionTests: XCTestCase {
    let keywords = Keywords(active: ["TODO", "NEXT"], done: ["DONE", "CANCELLED"])
    let now = LocalDateTime(string: "2026-11-29 10:00")!

    func node(_ id: String = "t", scheduled: String? = nil, deadline: String? = nil) -> TaskNode {
        var n = TaskNode(id: id)
        n.created = true
        n.title = "x"
        n.todo = "TODO"
        n.scheduled = scheduled
        n.deadline = deadline
        return n
    }

    func testCompleteRepeatingMovesDatesButKeepsTodo() {
        let n = node(scheduled: "2026-11-27 +1w", deadline: "2026-11-28")
        let drafts = TaskActions.complete(n, keywords: keywords, now: now)
        XCTAssertEqual(drafts, [.set("t", .scheduled, .string("2026-12-04 +1w"))])
    }

    func testCompleteRepeatingDeadlineDropsOneOffSchedule() {
        let n = node(scheduled: "2026-11-28", deadline: "2026-11-30 +1w")
        XCTAssertEqual(TaskActions.complete(n, keywords: keywords, now: now),
                       [.set("t", .deadline, .string("2026-12-07 +1w")), .set("t", .scheduled, .null)])
    }

    func testCancelNeedsACancelKeyword() {
        XCTAssertEqual(TaskActions.cancel(node(), keywords: .default), [])
    }

    func testCompletePlain() {
        let drafts = TaskActions.complete(node(deadline: "2026-11-28"), keywords: keywords, now: now)
        XCTAssertEqual(drafts, [.set("t", .todo, .string("DONE"))])
    }

    func testPostponeAndCancel() {
        XCTAssertEqual(TaskActions.postpone(node(scheduled: "2026-11-30 10:00 +1d")),
                       [.set("t", .scheduled, .string("2026-12-01 10:00 +1d"))])
        XCTAssertEqual(TaskActions.postpone(node(deadline: "2026-11-30")),
                       [.set("t", .deadline, .string("2026-12-01"))])
        XCTAssertEqual(TaskActions.cancel(node(), keywords: keywords), [.set("t", .todo, .string("CANCELLED"))])
    }

    func testSanitize() {
        XCTAssertEqual(TaskActions.sanitizeBody("* 見出し\n**太字**\n:END:\n本文  \n\n"),
                       " * 見出し\n**太字**\n :END:\n本文")
        XCTAssertEqual(TaskActions.sanitizeTitle("一行目\n二行目 "), "一行目 二行目")
        XCTAssertEqual(TaskActions.parseTags("#健康 仕事, a:b 健康"), ["健康", "仕事", "a", "b"])
        // org's archive tag hides the heading from the agenda; archiving has its own action
        XCTAssertEqual(TaskActions.parseTags("仕事 ARCHIVE :ARCHIVE:"), ["仕事"])
    }

    func testSetOnlyWhenChanged() {
        var n = node()
        n.body = "abc"
        n.stamps["body"] = Stamp(ts: "2026-11-28T10:00:00.000Z", dev: "mac@aaaaaa", seq: 3)
        XCTAssertEqual(TaskActions.set(n, .title, .string("x")), [])
        XCTAssertEqual(TaskActions.editBody(n, "abc", seen: n.bodyKey), [])
        XCTAssertEqual(TaskActions.editBody(n, "abd", seen: "mac@aaaaaa:2"),
                       [.set("t", .body, .string("abd"), base: "mac@aaaaaa:2")])
    }

    /// Descendants follow a heading moved to another file, and a child created under
    /// one of them is created in that file.
    @MainActor func testMoveToAnotherFileTakesDescendantsAlong() throws {
        let phone = TaskStore(directory: nil, device: "iphone")
        try phone.record([
            OpDraft(op: .create, id: "P", parent: nil, file: "a.org", fields: ["title": .string("P")]),
            OpDraft(op: .create, id: "K", parent: "P", file: "a.org", fields: ["title": .string("K")]),
            OpDraft(op: .create, id: "Q", parent: nil, file: "b.org", fields: ["title": .string("Q")]),
        ])
        try phone.record(TaskActions.move(phone.state.nodes["P"]!, under: phone.state.nodes["Q"]!, in: phone.state))
        XCTAssertEqual(phone.state.effectiveFile(of: "K"), "b.org")
        let child = TaskActions.create(title: "C", todo: "TODO", parent: phone.state.nodes["K"]!,
                                       in: phone.state, id: "C")
        XCTAssertEqual(child.file, "b.org")
        XCTAssertEqual(phone.state.children(of: "Q").map(\.id), ["P"])
    }

    /// Completing with the largest repeater numbers kept neither traps on
    /// overflow nor shifts more than once.
    func testCompletingWithTheLargestRepeaters() {
        var n = node(scheduled: "2026-12-05 +999999y", deadline: "2026-12-05 ++999999d")
        n.body = "<2026-12-05 Sat .+999999m> <2026-12-05 Sat 10:00 +999999h>"
        let now = LocalDateTime(string: "2026-12-05 10:00")!
        let drafts = TaskActions.complete(n, keywords: keywords, now: now)
        let start = CivilDate(string: "2026-12-05")!
        XCTAssertEqual(drafts.count, 3)
        XCTAssertEqual(OrgTimestamp(date: start, repeater: Repeater(kind: .cumulate, value: 999999, unit: .year))
                        .repeated(now: now).date, start.adding(months: 12 * 999999))
        XCTAssertEqual(OrgTimestamp(date: start, repeater: Repeater(kind: .catchUp, value: 999999, unit: .day))
                        .repeated(now: now).date, start.adding(days: 999999))
        XCTAssertEqual(OrgTimestamp(date: start, repeater: Repeater(kind: .restart, value: 999999, unit: .month))
                        .repeated(now: now).date, start.adding(months: 999999))
    }

    /// A heading that a broken cycle shows at the top level still has a parent
    /// link, so moving it to the top level is recorded; a link to a parent that is
    /// not created counts as none.
    func testMoveOutOfABrokenCycleToTheTopLevel() {
        func op(_ kind: Op.Kind, _ id: String, _ parent: String?, _ seq: Int) -> Op {
            Op(op: kind, id: id, parent: parent, file: "inbox.org",
               fields: kind == .create ? ["title": .string(id)] : nil,
               ts: "2026-12-01T00:00:00.00\(seq)Z", dev: "mac@aaaaaa", seq: seq)
        }
        let state = Reducer.reduce([op(.create, "A", nil, 1), op(.create, "B", nil, 2),
                                    op(.move, "A", "B", 3), op(.move, "B", "A", 4),
                                    op(.create, "C", "X", 5)])
        XCTAssertNil(state.effectiveParent(of: "A"))
        XCTAssertEqual(TaskActions.move(state.nodes["A"]!, under: nil, in: state).count, 1)
        XCTAssertEqual(TaskActions.move(state.nodes["C"]!, under: nil, in: state), [])
    }

    /// org shifts the active timestamps with a repeater in the body too, and
    /// leaves inactive ones; checked with org-todo in Emacs.
    func testCompletingShiftsRepeatingTimestampsInBody() {
        let state = Reducer.reduce([Op(op: .create, id: "t", parent: nil, file: "inbox.org",
                                       fields: ["title": .string("x"), "todo": .string("TODO"),
                                                "body": .string("memo <2026-12-05 Sat +1w> and [2026-12-01 Tue +1d] text")],
                                       ts: "2026-12-01T00:00:00.000Z", dev: "iphone@bbbbbb", seq: 1)])
        let node = state.nodes["t"]!
        XCTAssertTrue(node.isRepeating)
        let drafts = TaskActions.complete(node, keywords: state.keywords,
                                          now: LocalDateTime(string: "2026-12-05 09:00")!)
        XCTAssertEqual(drafts, [.set("t", .body, .string("memo <2026-12-12 Sat +1w> and [2026-12-01 Tue +1d] text"),
                                     base: node.bodyKey)])
    }

    /// REPEAT_TO_STATE sets the state a repeating task goes back to, as in org.
    func testRepeatToStateProperty() {
        let state = Reducer.reduce([Op(op: .create, id: "t", parent: nil, file: "inbox.org",
                                       fields: ["title": .string("x"), "todo": .string("NEXT"),
                                                "scheduled": .string("2026-12-05 +1w"),
                                                "properties": .object(["REPEAT_TO_STATE": .string("TODO")])],
                                       ts: "2026-12-01T00:00:00.000Z", dev: "iphone@bbbbbb", seq: 1)])
        let kw = Keywords(active: ["TODO", "NEXT"], done: ["DONE"])
        let drafts = TaskActions.complete(state.nodes["t"]!, keywords: kw,
                                          now: LocalDateTime(string: "2026-12-05 09:00")!)
        XCTAssertTrue(drafts.contains(.set("t", .todo, .string("TODO"))))
    }

    /// Without REPEAT_TO_STATE, org puts a repeating task back to the first
    /// keyword (default org-todo-repeat-to-state); checked with org-todo.
    func testRepeatingTaskGoesBackToFirstKeyword() {
        let state = Reducer.reduce([Op(op: .create, id: "t", parent: nil, file: "inbox.org",
                                       fields: ["title": .string("x"), "todo": .string("NEXT"),
                                                "scheduled": .string("2026-12-05 +1w")],
                                       ts: "2026-12-01T00:00:00.000Z", dev: "iphone@bbbbbb", seq: 1)])
        let kw = Keywords(active: ["TODO", "NEXT"], done: ["DONE"])
        let drafts = TaskActions.complete(state.nodes["t"]!, keywords: kw,
                                          now: LocalDateTime(string: "2026-12-05 09:00")!)
        XCTAssertEqual(drafts, [.set("t", .scheduled, .string("2026-12-12 +1w")),
                                .set("t", .todo, .string("TODO"))])
    }

    /// org shifts a repeating timestamp in the heading too; checked with org-todo.
    func testCompletingShiftsRepeatingTimestampInTitle() {
        let state = Reducer.reduce([Op(op: .create, id: "t", parent: nil, file: "inbox.org",
                                       fields: ["title": .string("Pay rent <2026-12-05 Sat +1w>"), "todo": .string("TODO")],
                                       ts: "2026-12-01T00:00:00.000Z", dev: "iphone@bbbbbb", seq: 1)])
        let drafts = TaskActions.complete(state.nodes["t"]!, keywords: state.keywords,
                                          now: LocalDateTime(string: "2026-12-05 09:00")!)
        XCTAssertEqual(drafts, [.set("t", .title, .string("Pay rent <2026-12-12 Sat +1w>"))])
    }
}
