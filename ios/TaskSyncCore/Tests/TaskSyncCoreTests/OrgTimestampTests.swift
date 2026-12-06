import TaskSyncCore
import XCTest

final class OrgTimestampTests: XCTestCase {
    static let allTests = [
        ("testDateOnly", testDateOnly),
        ("testDateWithTimeAndInactiveBrackets", testDateWithTimeAndInactiveBrackets),
        ("testRepeatersAndWarningsAreKeptInTextAndIgnored", testRepeatersAndWarningsAreKeptInTextAndIgnored),
        ("testTimeRangeKeepsItsStart", testTimeRangeKeepsItsStart),
        ("testRejectedForms", testRejectedForms),
        ("testOrdering", testOrdering),
        ("testBuildingAStampWritesTheDayName", testBuildingAStampWritesTheDayName),
        ("testTaskIDAndParentValues", testTaskIDAndParentValues),
    ]

    func testDateOnly() throws {
        let t = try XCTUnwrap(OrgTimestamp("<2026-12-07 Mon>"))
        XCTAssertEqual([t.year, t.month, t.day], [2026, 12, 7])
        XCTAssertNil(t.time)
        XCTAssertTrue(t.isActive)
        // The day name is optional and not checked against the date.
        XCTAssertNotNil(OrgTimestamp("<2026-12-07>"))
        XCTAssertNotNil(OrgTimestamp("<2026-12-07 Fri>"))
        XCTAssertNotNil(OrgTimestamp("<2026-12-07 月>"))
        XCTAssertNotNil(OrgTimestamp("<2024-02-29 Thu>"))
    }

    func testDateWithTimeAndInactiveBrackets() throws {
        let t = try XCTUnwrap(OrgTimestamp("[2026-12-07 Mon 9:05]"))
        XCTAssertEqual(t.time, OrgTimestamp.Time(hour: 9, minute: 5))
        XCTAssertFalse(t.isActive)
        XCTAssertEqual(OrgTimestamp("<2026-12-07 23:59>")?.time, .init(hour: 23, minute: 59))
        XCTAssertEqual(OrgTimestamp("<2026-12-07 00:00>")?.time, .init(hour: 0, minute: 0))
    }

    func testRepeatersAndWarningsAreKeptInTextAndIgnored() throws {
        for text in [
            "<2026-12-07 Mon +1w>", "<2026-12-07 Mon 09:00 ++1d>", "<2026-12-07 Mon .+2m>",
            "<2026-12-07 Mon -3d>", "<2026-12-07 Mon 09:00 +1w -2d>", "<2026-12-07 Mon +1w/2w>",
            "<2026-12-07 Mon --2d>", "<2026-12-07 +1y>",
        ] {
            let t = try XCTUnwrap(OrgTimestamp(text), text)
            XCTAssertEqual(t.text, text)
            XCTAssertEqual([t.year, t.month, t.day], [2026, 12, 7], text)
        }
        let plain = OrgTimestamp("<2026-12-07 Mon 09:00>")!
        let repeating = OrgTimestamp("<2026-12-07 Mon 09:00 +1w -2d>")!
        XCTAssertTrue(plain.sameMoment(as: repeating))
        XCTAssertFalse(plain.isBefore(repeating) || repeating.isBefore(plain))
    }

    func testTimeRangeKeepsItsStart() {
        XCTAssertEqual(OrgTimestamp("<2026-12-07 Mon 10:00-11:30>")?.time, .init(hour: 10, minute: 0))
    }

    func testRejectedForms() {
        for text in [
            "", "<>", "2026-12-07", "<2026-12-07", "2026-12-07>", "<2026-12-07]", "[2026-12-07>",
            "<2026-13-01>", "<2026-00-10>", "<2026-12-32>", "<2026-12-00>", "<2025-02-29>",
            "<2100-02-29>", "<26-12-07>", "<2026-1-07>", "<2026/12/07>", "<2026-12-07 Mon 24:00>",
            "<2026-12-07 Mon 12:60>", "<2026-12-07 Mon 9:5>", "<2026-12-07 Mon 100:00>",
            "<2026-12-07 Mon 09:00 foo>", "<2026-12-07 Mon +w>", "<2026-12-07 Mon +1x>",
            "<2026-12-07 Mon 1w>", "<2026-12-07 Mon +++1w>", "<2026-12-07 Mon -1w/2w>",
            "<2026-12-07 Mon .-1w>", "<2026-12-07  Mon>", "<2026-12-07 Mon >", " <2026-12-07>",
            "<2026-12-07> ", "<2026-12-07>--<2026-12-08>", "<2026-12-07 Mon 10:00-25:00>",
            "<2026-12-07 Mon 10:00-11:00-12:00>", "<2026-12-07 Mon<>", "<2026-12-07 Mon 09:00 09:00>",
        ] {
            XCTAssertNil(OrgTimestamp(text), text)
        }
    }

    func testOrdering() {
        func t(_ s: String) -> OrgTimestamp { OrgTimestamp(s)! }
        XCTAssertTrue(t("<2026-12-07>").isBefore(t("<2026-12-08>")))
        XCTAssertTrue(t("<2026-11-30>").isBefore(t("<2026-12-01>")))
        XCTAssertTrue(t("<2025-12-31>").isBefore(t("<2026-01-01>")))
        XCTAssertTrue(t("<2026-12-07 08:00>").isBefore(t("<2026-12-07 09:00>")))
        XCTAssertTrue(t("<2026-12-07>").isBefore(t("<2026-12-07 00:00>")))
        XCTAssertFalse(t("<2026-12-08>").isBefore(t("<2026-12-07 23:00>")))
    }

    func testBuildingAStampWritesTheDayName() {
        XCTAssertEqual(OrgTimestamp(year: 2026, month: 12, day: 7)?.text, "<2026-12-07 Mon>")
        XCTAssertEqual(
            OrgTimestamp(year: 2024, month: 2, day: 29, time: (9, 5))?.text, "<2024-02-29 Thu 09:05>")
        XCTAssertEqual(OrgTimestamp(year: 2000, month: 1, day: 1)?.text, "<2000-01-01 Sat>")
        XCTAssertNil(OrgTimestamp(year: 2026, month: 2, day: 29))
        XCTAssertNil(OrgTimestamp(year: 2026, month: 12, day: 7, time: (24, 0)))
    }

    func testTaskIDAndParentValues() {
        XCTAssertNil(TaskID(""))
        XCTAssertNil(TaskID("file:inbox.org"))
        XCTAssertEqual(Parent(value: "file:inbox.org"), .file("inbox.org"))
        XCTAssertEqual(Parent(value: "abc"), .task(TaskID("abc")!))
        XCTAssertNil(Parent(value: "file:"))
        XCTAssertNil(Parent(value: ""))
        XCTAssertEqual(Parent.file("a/b.org").value, "file:a/b.org")
        XCTAssertEqual(Parent.task(TaskID("abc")!).value, "abc")
        XCTAssertNotEqual(TaskID.new(), TaskID.new())
    }
}
