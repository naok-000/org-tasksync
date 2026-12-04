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
        XCTAssertEqual(drafts, [.set("t", "scheduled", .string("2026-12-04 +1w"))])
    }

    func testCompleteRepeatingDeadlineDropsOneOffSchedule() {
        let n = node(scheduled: "2026-11-28", deadline: "2026-11-30 +1w")
        XCTAssertEqual(TaskActions.complete(n, keywords: keywords, now: now),
                       [.set("t", "deadline", .string("2026-12-07 +1w")), .set("t", "scheduled", .null)])
    }

    func testCancelNeedsACancelKeyword() {
        XCTAssertEqual(TaskActions.cancel(node(), keywords: .default), [])
    }

    func testCompletePlain() {
        let drafts = TaskActions.complete(node(deadline: "2026-11-28"), keywords: keywords, now: now)
        XCTAssertEqual(drafts, [.set("t", "todo", .string("DONE"))])
    }

    func testPostponeAndCancel() {
        XCTAssertEqual(TaskActions.postpone(node(scheduled: "2026-11-30 10:00 +1d")),
                       [.set("t", "scheduled", .string("2026-12-01 10:00 +1d"))])
        XCTAssertEqual(TaskActions.postpone(node(deadline: "2026-11-30")),
                       [.set("t", "deadline", .string("2026-12-01"))])
        XCTAssertEqual(TaskActions.cancel(node(), keywords: keywords), [.set("t", "todo", .string("CANCELLED"))])
    }

    func testSanitize() {
        XCTAssertEqual(TaskActions.sanitizeBody("* 見出し\n**太字**\n:END:\n本文  \n\n"),
                       " * 見出し\n**太字**\n :END:\n本文")
        XCTAssertEqual(TaskActions.sanitizeTitle("一行目\n二行目 "), "一行目 二行目")
        XCTAssertEqual(TaskActions.parseTags("#健康 仕事, a:b 健康"), ["健康", "仕事", "a", "b"])
    }

    func testSetOnlyWhenChanged() {
        var n = node()
        n.body = "abc"
        n.stamps["body"] = Stamp(ts: "2026-11-28T10:00:00.000Z", dev: "mac@aaaaaa", seq: 3)
        XCTAssertEqual(TaskActions.set(n, "title", .string("x")), [])
        XCTAssertEqual(TaskActions.editBody(n, "abc", seen: n.bodyKey), [])
        XCTAssertEqual(TaskActions.editBody(n, "abd", seen: "mac@aaaaaa:2"),
                       [.set("t", "body", .string("abd"), base: "mac@aaaaaa:2")])
    }

    /// Descendants follow a heading moved to another file, and a child created under
    /// one of them is created in that file.
    @MainActor func testMoveToAnotherFileTakesDescendantsAlong() throws {
        let phone = TaskStore(directory: nil, device: "iphone")
        try phone.record([
            OpDraft(op: .create, id: "P", parent: nil, file: "a.org", fields: ["title": .string("P")]),
            OpDraft(op: .create, id: "K", parent: "P", file: "a.org",
                    fields: ["title": .string("K"), "todo": .string("TODO")]),
            OpDraft(op: .create, id: "Q", parent: nil, file: "b.org", fields: ["title": .string("Q")]),
        ])
        try phone.record(TaskActions.move(phone.state.nodes["P"]!, under: phone.state.nodes["Q"]!, in: phone.state))
        XCTAssertEqual(phone.state.effectiveFile(of: "K"), "b.org")
        let child = TaskActions.create(title: "C", todo: "TODO", parent: phone.state.nodes["K"]!,
                                       in: phone.state, id: "C")
        XCTAssertEqual(child.file, "b.org")
        XCTAssertEqual(phone.state.children(of: "Q").map(\.id), ["P"])
    }
}
