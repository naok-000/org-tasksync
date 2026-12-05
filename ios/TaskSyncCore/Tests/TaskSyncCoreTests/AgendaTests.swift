import XCTest
@testable import TaskSyncCore

final class AgendaTests: XCTestCase {
    func testSectionsAndOrder() {
        var state = TaskState()
        func add(_ id: String, _ title: String, todo: String? = "TODO", priority: String? = nil,
                 scheduled: String? = nil, deadline: String? = nil, archived: Bool = false, parent: String? = nil) {
            var n = TaskNode(id: id)
            n.created = true; n.title = title; n.todo = todo; n.priority = priority
            n.scheduled = scheduled; n.deadline = deadline; n.archived = archived; n.parent = parent
            state.nodes[id] = n
        }
        add("a", "期限切れ", deadline: "2026-11-26")
        add("b", "予定が過去", scheduled: "2026-11-27")
        add("c", "今日の期限", deadline: "2026-11-29")
        add("d", "今日の予定 A", priority: "A", scheduled: "2026-11-29")
        add("e", "今日の予定 C", priority: "C", scheduled: "2026-11-29")
        add("f", "来週", scheduled: "2026-12-04")
        add("g", "ずっと先", deadline: "2027-01-10")
        add("h", "日付なし")
        add("i", "完了済み", todo: "DONE", deadline: "2026-11-29")
        add("j", "アーカイブの子", deadline: "2026-11-29", parent: "k")
        add("k", "アーカイブ", todo: nil, archived: true)
        add("l", "見出し", todo: nil, deadline: "2026-11-29")
        state.resolveTree()
        let today = CivilDate(year: 2026, month: 11, day: 29)

        let week = Agenda.sections(state, today: today, range: .week)
        XCTAssertEqual(week.map(\.kind), [.overdue, .today, .upcoming])
        XCTAssertEqual(week[0].items.map(\.id), ["a"])
        XCTAssertEqual(week[1].items.map(\.id), ["b", "c", "d", "e"])
        XCTAssertEqual(week[2].items.map(\.id), ["f"])
        XCTAssertEqual(week[0].items[0].dateLabel, "期限 11/26（3日超過）")
        XCTAssertEqual(week[1].items[0].dateLabel, "予定 11/27（2日前）")

        XCTAssertEqual(Agenda.sections(state, today: today, range: .today).map(\.kind), [.overdue, .today])
        let all = Agenda.sections(state, today: today, range: .all)
        XCTAssertEqual(all.map(\.kind), [.overdue, .today, .upcoming, .later, .undated])
        XCTAssertTrue(Agenda.sections(TaskState(), today: today, range: .all).isEmpty)
    }

    func testDeadlinesShowUpWithinTheirWarningPeriod() {
        var state = TaskState()
        func add(_ id: String, deadline: String? = nil, scheduled: String? = nil) {
            var n = TaskNode(id: id)
            n.created = true; n.title = id; n.todo = "TODO"; n.deadline = deadline; n.scheduled = scheduled
            state.nodes[id] = n
        }
        add("in3", deadline: "2026-12-02")
        add("in10", deadline: "2026-12-09")
        add("in20", deadline: "2026-12-19")
        add("in5-warn2", deadline: "2026-12-04 -2d")
        add("in10-warn2w", deadline: "2026-12-09 -2w")
        add("sched3", scheduled: "2026-12-02")
        state.resolveTree()
        let today = CivilDate(year: 2026, month: 11, day: 29)
        let todayView = Agenda.sections(state, today: today, range: .today)
        XCTAssertEqual(todayView.map(\.kind), [.dueSoon])
        XCTAssertEqual(Set(todayView[0].items.map(\.id)), ["in3", "in10", "in10-warn2w"])
        XCTAssertEqual(todayView[0].items.first?.dateLabel, "期限 12/2（3日後）")
        let week = Agenda.sections(state, today: today, range: .week)
        XCTAssertEqual(week.map(\.kind), [.upcoming, .dueSoon])
        XCTAssertEqual(Set(week[0].items.map(\.id)), ["in3", "in5-warn2", "sched3"])
        XCTAssertEqual(Set(week[1].items.map(\.id)), ["in10", "in10-warn2w"])
    }

    /// Same as `org-get-wdays`: floor(n * 30.4) for months, floor(n * 365.25) for years.
    func testWarningDaysLikeOrg() {
        func days(_ w: String) -> Int { Agenda.warningDays(OrgTimestamp("2026-12-05 \(w)")!) }
        XCTAssertEqual(days("-3d"), 3)
        XCTAssertEqual(days("-2w"), 14)
        XCTAssertEqual(days("-5m"), 152)
        XCTAssertEqual(days("-1y"), 365)
        XCTAssertEqual(days("-4y"), 1461)
        XCTAssertEqual(days("-48h"), 2)
    }
}
