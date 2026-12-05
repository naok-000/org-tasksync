import XCTest
@testable import TaskSyncCore

final class TimestampTests: XCTestCase {
    func testParseAndFormat() {
        XCTAssertEqual(OrgTimestamp.normalize("<2026-12-05 Sat>"), "2026-12-05")
        XCTAssertEqual(OrgTimestamp.normalize("<2026-12-05 土 9:00 +1w>"), "2026-12-05 09:00 +1w")
        XCTAssertEqual(OrgTimestamp.normalize("<2026-12-05 Sat 10:00-11:30 -2d .+1d>"),
                       "2026-12-05 10:00-11:30 .+1d -2d")
        XCTAssertEqual(OrgTimestamp.normalize("2026-12-05 .+2d/3d"), "2026-12-05 .+2d/3d")
        XCTAssertNil(OrgTimestamp.normalize("tomorrow"))
    }

    func testCivilDate() {
        XCTAssertEqual(CivilDate(year: 2026, month: 2, day: 31).string, "2026-03-03")
        XCTAssertEqual(CivilDate(year: 2026, month: 13, day: 1).string, "2027-01-01")
        XCTAssertEqual(CivilDate(year: 2026, month: 11, day: 29).weekday, 0)
        XCTAssertEqual(CivilDate(days: 0).string, "1970-01-01")
    }

    /// Dates are Gregorian even when the user's calendar counts years by era.
    func testDatesAreGregorianInAJapaneseCalendar() {
        var japanese = Calendar(identifier: .japanese)
        japanese.timeZone = TimeZone(identifier: "Asia/Tokyo")!
        let morning = ISO8601DateFormatter().date(from: "2026-12-05T09:30:00+09:00")!
        XCTAssertEqual(CivilDate(morning, calendar: japanese).string, "2026-12-05")
        XCTAssertEqual(LocalDateTime(morning, calendar: japanese), LocalDateTime(string: "2026-12-05 09:30"))
        XCTAssertEqual(CivilDate(year: 2026, month: 12, day: 5).date(calendar: japanese),
                       ISO8601DateFormatter().date(from: "2026-12-05T00:00:00+09:00"))
    }

    func testOpTime() {
        XCTAssertNil(OpTime.milliseconds("2026-11-28T10:00:00Z"))
        XCTAssertNil(OpTime.milliseconds("2026-11-28 10:00:00.000Z"))
        let ms = OpTime.milliseconds("2026-11-28T10:00:00.123Z")!
        XCTAssertEqual(OpTime.string(milliseconds: ms), "2026-11-28T10:00:00.123Z")
        XCTAssertEqual(OpTime.next(after: "2030-01-01T00:00:00.000Z", now: 0),
                       OpTime.milliseconds("2030-01-01T00:00:00.000Z")! + 1)
    }

    /// The same vectors are checked against org-mode itself in the Emacs tests.
    func testRepeatVectors() throws {
        let cases = try testdata("repeat.json")["cases"]!.arrayValue!
        XCTAssertFalse(cases.isEmpty)
        for c in cases {
            let o = c.objectValue!
            let ts = OrgTimestamp(o["ts"]!.stringValue!)!
            let now = LocalDateTime(string: o["now"]!.stringValue!)!
            XCTAssertEqual(ts.repeated(now: now).string, o["expect"]!.stringValue!, "\(ts.string)")
        }
    }
}
