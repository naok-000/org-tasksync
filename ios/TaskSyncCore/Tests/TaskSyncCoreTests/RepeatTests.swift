import XCTest

@testable import TaskSyncCore

final class RepeatTests: AppTestCase {
    static let allTests = [
        ("testTheRepeaterIsReadFromTheStamp", testTheRepeaterIsReadFromTheStamp),
        ("testPlusAddsTheIntervalOnce", testPlusAddsTheIntervalOnce),
        ("testDoublePlusMovesPastToday", testDoublePlusMovesPastToday),
        ("testDotPlusCountsFromToday", testDotPlusCountsFromToday),
        ("testEveryUnit", testEveryUnit),
        ("testTimeAndWarningStayInTheMovedStamp", testTimeAndWarningStayInTheMovedStamp),
        ("testCompletingWithoutARepeaterMakesItDone", testCompletingWithoutARepeaterMakesItDone),
        ("testCompletingARepeatingTaskMovesItAndKeepsTodo", testCompletingARepeatingTaskMovesItAndKeepsTodo),
        ("testCompletingMovesEveryStampThatRepeats", testCompletingMovesEveryStampThatRepeats),
        ("testHourlyRepeatersAreRefused", testHourlyRepeatersAreRefused),
        ("testCompletingAnUnknownTaskIsRefused", testCompletingAnUnknownTaskIsRefused),
    ]

    let today = CivilDate(year: 2026, month: 12, day: 6)!  // a Sunday

    func next(_ s: String) -> String? { stamp(s).nextOccurrence(after: today)?.text }

    func testTheRepeaterIsReadFromTheStamp() {
        XCTAssertNil(stamp("<2026-12-01 Tue>").repeater)
        XCTAssertNil(stamp("<2026-12-01 Tue -3d>").repeater, "a warning is not a repeater")
        XCTAssertEqual(
            stamp("<2026-12-01 Tue +1w>").repeater,
            OrgTimestamp.Repeater(kind: .cumulate, value: 1, unit: .week))
        XCTAssertEqual(
            stamp("<2026-12-01 Tue 10:00 ++2d -1d>").repeater,
            OrgTimestamp.Repeater(kind: .catchUp, value: 2, unit: .day))
        XCTAssertEqual(
            stamp("<2026-12-01 Tue .+3m/5m>").repeater,
            OrgTimestamp.Repeater(kind: .restart, value: 3, unit: .month))
        XCTAssertNil(next("<2026-12-01 Tue>"))
    }

    func testPlusAddsTheIntervalOnce() {
        // Even when the result is still in the past.
        XCTAssertEqual(next("<2026-11-01 Sun +1w>"), "<2026-11-08 Sun +1w>")
        XCTAssertEqual(next("<2026-12-06 Sun +1d>"), "<2026-12-07 Mon +1d>")
    }

    func testDoublePlusMovesPastToday() {
        XCTAssertEqual(next("<2026-11-01 Sun ++1w>"), "<2026-12-13 Sun ++1w>")
        // Today itself is not enough: the next date is after today.
        XCTAssertEqual(next("<2026-12-05 Sat ++1d>"), "<2026-12-07 Mon ++1d>")
        XCTAssertEqual(next("<2026-12-20 Sun ++1w>"), "<2026-12-27 Sun ++1w>", "a future date moves once")
    }

    func testDotPlusCountsFromToday() {
        XCTAssertEqual(next("<2026-11-01 Sun .+1w>"), "<2026-12-13 Sun .+1w>")
        XCTAssertEqual(next("<2027-03-01 Mon .+2d>"), "<2026-12-08 Tue .+2d>", "even from a future date")
    }

    func testEveryUnit() {
        XCTAssertEqual(next("<2026-12-04 Fri +3d>"), "<2026-12-07 Mon +3d>")
        XCTAssertEqual(next("<2026-12-04 Fri +2w>"), "<2026-12-18 Fri +2w>")
        XCTAssertEqual(next("<2026-12-04 Fri +1m>"), "<2027-01-04 Mon +1m>")
        XCTAssertEqual(next("<2026-12-04 Fri +1y>"), "<2027-12-04 Sat +1y>")
        XCTAssertEqual(next("<2026-01-31 Sat +1m>"), "<2026-03-03 Tue +1m>")
        XCTAssertEqual(next("<2026-11-04 Wed ++1m>"), "<2027-01-04 Mon ++1m>")
        XCTAssertEqual(next("<2026-12-04 Fri .+1y>"), "<2027-12-06 Mon .+1y>")
        XCTAssertNil(next("<2026-12-04 Fri +1h>"), "hours are not moved")
    }

    func testTimeAndWarningStayInTheMovedStamp() {
        XCTAssertEqual(next("<2026-12-04 Fri 10:30 +1w -2d>"), "<2026-12-11 Fri 10:30 +1w -2d>")
        XCTAssertEqual(next("[2026-12-04 Fri +1d]"), "[2026-12-05 Sat +1d]")
        XCTAssertEqual(next("<2026-12-04 +1d>"), "<2026-12-05 Sat +1d>", "the day name is written again")
    }

    func setup(_ events: [Event]) throws -> (LocalState, TaskEditor) {
        let local = try makeLocal()
        try local.replaceCache(events: events, version: "v1")
        return (local, makeEditor(local))
    }

    func testCompletingWithoutARepeaterMakesItDone() throws {
        let (local, editor) = try setup(seed("a", "A", scheduled: "<2026-12-06 Sun>", deadline: "<2026-12-09 Wed -2d>"))
        XCTAssertEqual(try editor.complete(tid("a"), today: today), .done)
        let t = try local.model().tasks[tid("a")]
        XCTAssertEqual(t?.todo, "DONE")
        XCTAssertEqual(t?.scheduled, stamp("<2026-12-06 Sun>"))
        XCTAssertEqual(try local.pending().count, 1)
    }

    func testCompletingARepeatingTaskMovesItAndKeepsTodo() throws {
        let (local, editor) = try setup(seed("a", "A", scheduled: "<2026-12-06 Sun 10:00 +1w>"))
        let result = try editor.complete(tid("a"), today: today)
        XCTAssertEqual(result, .repeated(scheduled: stamp("<2026-12-13 Sun 10:00 +1w>"), deadline: nil))
        let t = try local.model().tasks[tid("a")]
        XCTAssertEqual(t?.todo, "TODO")
        XCTAssertEqual(t?.scheduled, stamp("<2026-12-13 Sun 10:00 +1w>"))
        XCTAssertEqual(try local.pending().map(\.value), [.scheduled("<2026-12-13 Sun 10:00 +1w>")])
        XCTAssertEqual(try local.pending().map(\.replaces), [["a-scheduled"]])
        // It stays on the agenda, under its new day.
        let s = try local.model().agendaSections(today: today)
        XCTAssertEqual(s.flatMap(\.entries).map(\.task.title), ["A"])
        XCTAssertEqual(s.last?.kind, .day(offset: 7, date: today.adding(days: 7)))
    }

    func testCompletingMovesEveryStampThatRepeats() throws {
        let (local, editor) = try setup(
            seed("a", "A", scheduled: "<2026-12-06 Sun +1w>", deadline: "<2026-12-10 Thu .+1m>"))
        try editor.complete(tid("a"), today: today)
        let t = try local.model().tasks[tid("a")]
        XCTAssertEqual(t?.scheduled, stamp("<2026-12-13 Sun +1w>"))
        XCTAssertEqual(t?.deadline, stamp("<2027-01-06 Wed .+1m>"))
        // One stamp repeats, the other does not: only the first moves.
        let (l2, e2) = try setup(seed("b", "B", scheduled: "<2026-12-06 Sun +1d>", deadline: "<2026-12-20 Sun>"))
        try e2.complete(tid("b"), today: today)
        XCTAssertEqual(try l2.model().tasks[tid("b")]?.deadline, stamp("<2026-12-20 Sun>"))
        XCTAssertEqual(try l2.model().tasks[tid("b")]?.todo, "TODO")
    }

    func testHourlyRepeatersAreRefused() throws {
        let (local, editor) = try setup(seed("a", "A", scheduled: "<2026-12-06 Sun 10:00 +4h>"))
        XCTAssertThrowsError(try editor.complete(tid("a"), today: today)) {
            XCTAssertEqual($0 as? EditError, .unsupportedRepeater(tid("a")))
        }
        XCTAssertEqual(try local.pending(), [])
    }

    func testCompletingAnUnknownTaskIsRefused() throws {
        let (_, editor) = try setup([])
        XCTAssertThrowsError(try editor.complete(tid("zz"), today: today)) {
            XCTAssertEqual($0 as? EditError, .unknownTask(tid("zz")))
        }
    }
}

final class StampEditTests: XCTestCase {
    static let allTests = [
        ("testSetAndClearTheTime", testSetAndClearTheTime),
        ("testSetAndClearTheRepeater", testSetAndClearTheRepeater),
    ]

    func testSetAndClearTheTime() {
        let s = stamp("<2026-12-04 Fri +1w -2d>")
        let timed = s.with(time: OrgTimestamp.Time(hour: 9, minute: 5))
        XCTAssertEqual(timed.text, "<2026-12-04 Fri 09:05 +1w -2d>")
        XCTAssertEqual(timed.time, OrgTimestamp.Time(hour: 9, minute: 5))
        XCTAssertEqual(timed.with(time: nil).text, "<2026-12-04 Fri +1w -2d>")
        XCTAssertEqual(timed.moved(to: CivilDate(year: 2026, month: 12, day: 5)!).text, "<2026-12-05 Sat 09:05 +1w -2d>")
    }

    func testSetAndClearTheRepeater() {
        let weekly = OrgTimestamp.Repeater(kind: .cumulate, value: 1, unit: .week)
        let s = stamp("<2026-12-04 Fri 10:00 -2d>").with(repeater: weekly)
        XCTAssertEqual(s.text, "<2026-12-04 Fri 10:00 +1w -2d>")
        XCTAssertEqual(s.repeater, weekly)
        let monthly = OrgTimestamp.Repeater(kind: .restart, value: 2, unit: .month)
        XCTAssertEqual(s.with(repeater: monthly).text, "<2026-12-04 Fri 10:00 .+2m -2d>")
        XCTAssertEqual(s.with(repeater: nil).text, "<2026-12-04 Fri 10:00 -2d>")
        XCTAssertEqual(stamp("<2026-12-04 Fri>").with(repeater: weekly).text, "<2026-12-04 Fri +1w>")
    }
}
