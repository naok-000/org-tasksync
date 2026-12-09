import XCTest

@testable import TaskSyncCore

final class AgendaTests: XCTestCase {
    static let allTests = [
        ("testCivilDateArithmetic", testCivilDateArithmetic),
        ("testSectionsRunFromOverdueToUndated", testSectionsRunFromOverdueToUndated),
        ("testTodayIsAlwaysThereAndOtherEmptyDaysAreNot", testTodayIsAlwaysThereAndOtherEmptyDaysAreNot),
        ("testOrderWithinASection", testOrderWithinASection),
        ("testOverdueGoesByDayFirst", testOverdueGoesByDayFirst),
        ("testFinishedAndArchivedTasksAreLeftOut", testFinishedAndArchivedTasksAreLeftOut),
        ("testTasksMoreThanAWeekAheadAreLater", testTasksMoreThanAWeekAheadAreLater),
        ("testLaterIsOrderedByDateAndComesBeforeUndated", testLaterIsOrderedByDateAndComesBeforeUndated),
        ("testFilterAndItsCountsIncludeLaterTasks", testFilterAndItsCountsIncludeLaterTasks),
        ("testUndatedNeedsAnActiveTodoKeyword", testUndatedNeedsAnActiveTodoKeyword),
        ("testFilterByFileTagAndBoth", testFilterByFileTagAndBoth),
        ("testChildrenBelongToTheirAncestorsFile", testChildrenBelongToTheirAncestorsFile),
        ("testFilterChoicesCountFilesAndRankTags", testFilterChoicesCountFilesAndRankTags),
    ]

    let today = CivilDate(year: 2026, month: 12, day: 6)!  // a Sunday

    /// A task from `seed` with a priority and tags set by later events.
    func task(
        _ id: String, _ title: String, file: String = "a.org", parent: String? = nil,
        todo: String? = "TODO", scheduled: String? = nil, deadline: String? = nil,
        priority: Priority? = nil, tags: [String] = [], archived: Bool = false
    ) -> [Event] {
        seed(
            id, title, parent: parent ?? "file:\(file)", todo: todo, scheduled: scheduled,
            deadline: deadline, archived: archived)
            + [
                ev("\(id)-p", id, .priority(priority), "09:30:00", replaces: ["\(id)-priority"]),
                ev("\(id)-g", id, .tags(tags), "09:30:00", replaces: ["\(id)-tags"]),
            ]
    }

    func sections(_ events: [Event], _ filter: AgendaFilter = AgendaFilter()) -> [AgendaSection] {
        TaskModel(events: events).agendaSections(today: today, filter: filter)
    }

    func titles(_ section: AgendaSection) -> [String] { section.entries.map(\.task.title) }

    func testCivilDateArithmetic() {
        XCTAssertEqual(today.weekday, 0)
        XCTAssertEqual(CivilDate(epochDay: 0), CivilDate(year: 1970, month: 1, day: 1))
        XCTAssertEqual(today.adding(days: 30), CivilDate(year: 2027, month: 1, day: 5))
        XCTAssertEqual(today.adding(days: -6), CivilDate(year: 2026, month: 11, day: 30))
        XCTAssertEqual(today.days(to: today.adding(days: 9)), 9)
        XCTAssertEqual(CivilDate(epochDay: today.epochDay), today)
        XCTAssertEqual(today.adding(months: 1), CivilDate(year: 2027, month: 1, day: 6))
        XCTAssertEqual(today.adding(months: -12), CivilDate(year: 2025, month: 12, day: 6))
        XCTAssertEqual(
            CivilDate(year: 2026, month: 1, day: 31)!.adding(months: 1),
            CivilDate(year: 2026, month: 3, day: 3), "a day the month lacks runs over, as in Org")
        XCTAssertEqual(
            CivilDate(year: 2028, month: 2, day: 29)!.adding(years: 1),
            CivilDate(year: 2029, month: 3, day: 1))
        XCTAssertNil(CivilDate(year: 2026, month: 2, day: 29))
    }

    func testSectionsRunFromOverdueToUndated() {
        let events =
            task("late", "Late", deadline: "<2026-12-04 Fri>")
            + task("now", "Now", scheduled: "<2026-12-06 Sun>")
            + task("tom", "Tomorrow", scheduled: "<2026-12-07 Mon>")
            + task("wed", "Wednesday", deadline: "<2026-12-09 Wed>")
            + task("week", "A week out", deadline: "<2026-12-13 Sun>")
            + task("none", "No date")
        let s = sections(events)
        XCTAssertEqual(
            s.map(\.kind),
            [
                .overdue, .day(offset: 0, date: today),
                .day(offset: 1, date: today.adding(days: 1)),
                .day(offset: 3, date: today.adding(days: 3)),
                .day(offset: 7, date: today.adding(days: 7)), .undated,
            ])
        XCTAssertEqual(s.map(titles), [["Late"], ["Now"], ["Tomorrow"], ["Wednesday"], ["A week out"], ["No date"]])
        XCTAssertNil(s.last?.entries[0].date)
    }

    func testTodayIsAlwaysThereAndOtherEmptyDaysAreNot() {
        let s = sections(task("x", "X", deadline: "<2026-12-10 Thu>"))
        XCTAssertEqual(s.map(\.kind), [.day(offset: 0, date: today), .day(offset: 4, date: today.adding(days: 4))])
        XCTAssertEqual(s[0].entries, [])
        XCTAssertEqual(sections([]).map(\.kind), [.day(offset: 0, date: today)])
    }

    func testOrderWithinASection() {
        let day = "<2026-12-06 Sun>"
        let events =
            task("a", "Zebra", scheduled: day, priority: .a)
            + task("b", "Apple", scheduled: day)
            + task("c", "Mango", scheduled: day, priority: .c)
            + task("d", "Beta", scheduled: day, priority: .b)
            + task("e", "Late meeting", scheduled: "<2026-12-06 Sun 15:00>")
            + task("f", "Early meeting", scheduled: "<2026-12-06 Sun 09:30>", priority: .c)
            + task("g", "Also at 15", scheduled: "<2026-12-06 Sun 15:00>", priority: .a)
        XCTAssertEqual(
            titles(sections(events)[0]),
            [
                "Early meeting", "Also at 15", "Late meeting",  // timed: time, then priority
                "Zebra", "Beta", "Mango", "Apple",  // untimed: A, B, C, none
            ])
    }

    func testOverdueGoesByDayFirst() {
        let events =
            task("a", "Newer", deadline: "<2026-12-05 Sat>", priority: .a)
            + task("b", "Older", deadline: "<2026-12-01 Tue>")
            + task("c", "Older timed", scheduled: "<2026-12-01 Tue 08:00>")
        XCTAssertEqual(titles(sections(events)[0]), ["Older timed", "Older", "Newer"])
    }

    func testFinishedAndArchivedTasksAreLeftOut() {
        let events =
            task("a", "Done", todo: "DONE", scheduled: "<2026-12-06 Sun>")
            + task("b", "Cancelled", todo: "CANCELLED", scheduled: "<2026-12-06 Sun>")
            + task("c", "Archived", scheduled: "<2026-12-06 Sun>", archived: true)
            + task("d", "Done far", todo: "DONE", deadline: "<2026-12-14 Mon>")
            + task("e", "Done undated", todo: "DONE")
            + task("g", "Archived far", deadline: "<2026-12-20 Sun>", archived: true)
            + task("f", "Kept", scheduled: "<2026-12-06 Sun>")
        let s = sections(events)
        XCTAssertEqual(s.map(titles), [["Kept"]])
    }

    func testTasksMoreThanAWeekAheadAreLater() {
        let events =
            task("a", "Seven", deadline: "<2026-12-13 Sun>")
            + task("b", "Eight", deadline: "<2026-12-14 Mon>")
            + task("c", "Scheduled far", scheduled: "<2027-03-01 Mon>")
            + task("d", "Far but near scheduled", scheduled: "<2026-12-14 Mon>", deadline: "<2026-12-08 Tue>")
        let s = sections(events)
        XCTAssertEqual(
            s.map(\.kind),
            [
                .day(offset: 0, date: today), .day(offset: 2, date: today.adding(days: 2)),
                .day(offset: 7, date: today.adding(days: 7)), .later,
            ])
        XCTAssertEqual(titles(s[2]), ["Seven"])
        XCTAssertEqual(titles(s[3]), ["Eight", "Scheduled far"])
        XCTAssertEqual(s[3].entries[0].date?.date, today.adding(days: 8), "a later row keeps its date")
    }

    func testLaterIsOrderedByDateAndComesBeforeUndated() {
        let events =
            task("a", "No date")
            + task("b", "Last", deadline: "<2027-01-10 Sun>")
            + task("c", "First", deadline: "<2026-12-20 Sun>", priority: .c)
            + task("d", "Same day timed", scheduled: "<2026-12-20 Sun 09:00>", priority: .c)
            + task("e", "Same day A", deadline: "<2026-12-20 Sun>", priority: .a)
        let s = sections(events)
        XCTAssertEqual(s.map(\.kind), [.day(offset: 0, date: today), .later, .undated])
        XCTAssertEqual(titles(s[1]), ["Same day timed", "Same day A", "First", "Last"])
    }

    func testFilterAndItsCountsIncludeLaterTasks() {
        let events =
            task("a", "Near", file: "work.org", scheduled: "<2026-12-06 Sun>", tags: ["x"])
            + task("b", "Far work", file: "work.org", deadline: "<2026-12-30 Wed>", tags: ["x", "y"])
            + task("c", "Far home", file: "home.org", deadline: "<2026-12-30 Wed>", tags: ["y"])
        XCTAssertEqual(
            sections(events, AgendaFilter(file: "work.org")).map(titles), [["Near"], ["Far work"]])
        XCTAssertEqual(sections(events, AgendaFilter(tag: "y")).map(titles), [[], ["Far home", "Far work"]])
        let c = TaskModel(events: events).filterChoices(today: today)
        XCTAssertEqual(c.files, [FileCount(name: "home.org", count: 1), FileCount(name: "work.org", count: 2)])
        XCTAssertEqual(c.tags, [TagCount(name: "x", count: 2), TagCount(name: "y", count: 2)])
    }

    func testUndatedNeedsAnActiveTodoKeyword() {
        let events =
            task("a", "Todo", todo: "TODO") + task("b", "A note", todo: nil)
            + task("c", "Bad date", scheduled: "soon") + task("d", "Gone", archived: true)
        let s = sections(events)
        XCTAssertEqual(s.last?.kind, .undated)
        XCTAssertEqual(titles(s.last!), ["Bad date", "Todo"], "text that is no stamp is no date")
    }

    func testFilterByFileTagAndBoth() {
        let events =
            task("a", "A", file: "work.org", scheduled: "<2026-12-06 Sun>", tags: ["x", "y"])
            + task("b", "B", file: "home.org", scheduled: "<2026-12-06 Sun>", tags: ["x"])
            + task("c", "C", file: "work.org", tags: ["z"])
            + task("d", "D", file: "work.org", tags: ["x"])
        XCTAssertEqual(sections(events, AgendaFilter(file: "work.org")).map(titles), [["A"], ["C", "D"]])
        XCTAssertEqual(sections(events, AgendaFilter(tag: "x")).map(titles), [["A", "B"], ["D"]])
        XCTAssertEqual(sections(events, AgendaFilter(file: "work.org", tag: "x")).map(titles), [["A"], ["D"]])
        XCTAssertEqual(sections(events, AgendaFilter(file: "nope.org")).map(titles), [[]])
        XCTAssertTrue(AgendaFilter().isEmpty)
        XCTAssertFalse(AgendaFilter(tag: "x").isEmpty)
    }

    func testChildrenBelongToTheirAncestorsFile() {
        let events =
            task("p", "Parent", file: "work.org", todo: nil)
            + task("c", "Child", parent: "p", scheduled: "<2026-12-06 Sun>")
        let model = TaskModel(events: events)
        XCTAssertEqual(model.file(of: tid("c")), "work.org")
        XCTAssertEqual(model.agendaSections(today: today, filter: AgendaFilter(file: "work.org")).map(titles), [["Child"]])
    }

    func testFilterChoicesCountFilesAndRankTags() {
        let events =
            task("a", "A", file: "work.org", scheduled: "<2026-12-06 Sun>", tags: ["x", "y"])
            + task("b", "B", file: "home.org", scheduled: "<2026-12-06 Sun>", tags: ["x", "b"])
            + task("c", "C", file: "work.org", tags: ["y", "x"])
            + task("d", "D", file: "work.org", todo: "DONE", tags: ["only-done"])
        let c = TaskModel(events: events).filterChoices(today: today)
        XCTAssertEqual(c.files, [FileCount(name: "home.org", count: 1), FileCount(name: "work.org", count: 2)])
        XCTAssertEqual(
            c.tags, [TagCount(name: "x", count: 3), TagCount(name: "y", count: 2), TagCount(name: "b", count: 1)])
    }
}
