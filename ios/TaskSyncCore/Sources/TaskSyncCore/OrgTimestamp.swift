import Foundation

/// A calendar date without time zone (org timestamps are local "floating" dates).
public struct CivilDate: Hashable, Comparable, Sendable, Codable {
    public var year: Int
    public var month: Int
    public var day: Int

    public init(year: Int, month: Int, day: Int) {
        // Normalize like mktime: month and day may overflow.
        let total = year * 12 + (month - 1)
        let y = floorDiv(total, 12)
        let m = floorMod(total, 12) + 1
        let days = CivilDate.daysFromCivil(y, m, 1) + (day - 1)
        self.init(days: days)
    }

    /// Howard Hinnant's civil_from_days, proleptic Gregorian; day 0 is 1970-01-01.
    public init(days: Int) {
        let z = days + 719468
        let era = floorDiv(z, 146097)
        let doe = z - era * 146097
        let yoe = (doe - doe / 1460 + doe / 36524 - doe / 146096) / 365
        let y = yoe + era * 400
        let doy = doe - (365 * yoe + yoe / 4 - yoe / 100)
        let mp = (5 * doy + 2) / 153
        let d = doy - (153 * mp + 2) / 5 + 1
        let m = mp < 10 ? mp + 3 : mp - 9
        year = m <= 2 ? y + 1 : y
        month = m
        day = d
    }

    /// Only the time zone of `calendar` is used: org dates are Gregorian.
    public init(_ date: Date, calendar: Calendar = .current) {
        let c = Calendar.gregorian(in: calendar.timeZone).dateComponents([.year, .month, .day], from: date)
        self.init(year: c.year ?? 1970, month: c.month ?? 1, day: c.day ?? 1)
    }

    /// Howard Hinnant's days_from_civil, proleptic Gregorian; day 0 is 1970-01-01.
    public static func daysFromCivil(_ year: Int, _ month: Int, _ day: Int) -> Int {
        let y = month <= 2 ? year - 1 : year
        let era = floorDiv(y, 400)
        let yoe = y - era * 400
        let mp = (month + 9) % 12
        let doy = (153 * mp + 2) / 5 + day - 1
        let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy
        return era * 146097 + doe - 719468
    }

    public var days: Int { CivilDate.daysFromCivil(year, month, day) }

    /// 0 = Sunday ... 6 = Saturday.
    public var weekday: Int { floorMod(days + 4, 7) }

    public func adding(days n: Int) -> CivilDate { CivilDate(days: days + n) }
    public func adding(months n: Int) -> CivilDate { CivilDate(year: year, month: month + n, day: day) }

    public func days(until other: CivilDate) -> Int { other.days - days }

    public static func < (a: CivilDate, b: CivilDate) -> Bool { a.days < b.days }

    public var string: String { String(format: "%04d-%02d-%02d", year, month, day) }

    public init?(string: String) {
        let parts = string.split(separator: "-", omittingEmptySubsequences: false)
        guard parts.count == 3, parts[0].count == 4, parts[1].count == 2, parts[2].count == 2,
              parts.allSatisfy({ $0.allSatisfy(\.isASCIIDigit) }),
              let y = Int(parts[0]), let m = Int(parts[1]), let d = Int(parts[2]),
              (1...12).contains(m), d >= 1, d <= CivilDate(year: y, month: m + 1, day: 0).day
        else { return nil }
        self.init(year: y, month: m, day: d)
    }

    /// Midnight of this date in the given calendar's time zone.
    public func date(calendar: Calendar = .current) -> Date {
        Calendar.gregorian(in: calendar.timeZone).date(from: DateComponents(year: year, month: month, day: day)) ?? Date()
    }
}

extension Calendar {
    /// The user's calendar can count years by era, as the Japanese one does.
    static func gregorian(in timeZone: TimeZone) -> Calendar {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = timeZone
        return c
    }
}

public struct ClockTime: Hashable, Sendable, Codable {
    public var hour: Int
    public var minute: Int
    public init(hour: Int, minute: Int) { self.hour = hour; self.minute = minute }
    public var minutes: Int { hour * 60 + minute }
    public var string: String { String(format: "%02d:%02d", hour, minute) }

    init?(token: Substring) {
        let p = token.split(separator: ":", omittingEmptySubsequences: false)
        guard p.count == 2, (1...2).contains(p[0].count), p[1].count == 2,
              p.allSatisfy({ $0.allSatisfy(\.isASCIIDigit) }),
              let h = Int(p[0]), let m = Int(p[1]), (0...23).contains(h), (0...59).contains(m)
        else { return nil }
        hour = h; minute = m
    }
}

/// A local date and time used as "now" for repeat calculations.
public struct LocalDateTime: Hashable, Comparable, Sendable {
    public var date: CivilDate
    public var minutes: Int  // since midnight

    public init(date: CivilDate, minutes: Int) {
        self.date = date.adding(days: floorDiv(minutes, 1440))
        self.minutes = floorMod(minutes, 1440)
    }

    /// Only the time zone of `calendar` is used: org dates are Gregorian.
    public init(_ d: Date, calendar: Calendar = .current) {
        let c = Calendar.gregorian(in: calendar.timeZone).dateComponents([.year, .month, .day, .hour, .minute], from: d)
        self.init(date: CivilDate(year: c.year ?? 1970, month: c.month ?? 1, day: c.day ?? 1),
                  minutes: (c.hour ?? 0) * 60 + (c.minute ?? 0))
    }

    /// "YYYY-MM-DD HH:MM"
    public init?(string: String) {
        let p = string.split(separator: " ")
        guard p.count == 2, let d = CivilDate(string: String(p[0])), let t = ClockTime(token: p[1]) else { return nil }
        self.init(date: d, minutes: t.minutes)
    }

    var totalMinutes: Int { date.days * 1440 + minutes }

    public static func < (a: LocalDateTime, b: LocalDateTime) -> Bool { a.totalMinutes < b.totalMinutes }
}

public struct Repeater: Hashable, Sendable {
    public enum Kind: String, Sendable, CaseIterable {
        case cumulate = "+"
        case catchUp = "++"
        case restart = ".+"
    }

    public enum Unit: Character, Sendable, CaseIterable {
        case hour = "h", day = "d", week = "w", month = "m", year = "y"
    }

    /// Larger REPEATER and habit numbers are dropped, so that no date arithmetic overflows.
    static let maxValue = 999_999

    public var kind: Kind
    public var value: Int
    public var unit: Unit
    /// Habit suffix such as "/3d" (kept as is).
    public var habit: String?

    public init(kind: Kind, value: Int, unit: Unit, habit: String? = nil) {
        self.kind = kind; self.value = value; self.unit = unit; self.habit = habit
    }

    init?(token: Substring) {
        let s = String(token)
        let kind: Kind
        var rest: Substring
        if s.hasPrefix(".+") { kind = .restart; rest = token.dropFirst(2) }
        else if s.hasPrefix("++") { kind = .catchUp; rest = token.dropFirst(2) }
        else if s.hasPrefix("+") { kind = .cumulate; rest = token.dropFirst(1) }
        else { return nil }
        var habit: String?
        if let slash = rest.firstIndex(of: "/") {
            habit = String(rest[slash...])
            rest = rest[..<slash]
            guard habit!.count >= 3, habit!.dropFirst().dropLast().allSatisfy(\.isASCIIDigit),
                  let h = Int(habit!.dropFirst().dropLast()), h <= Repeater.maxValue,
                  let last = habit!.last, Unit(rawValue: last) != nil else { return nil }
        }
        guard let u = rest.last, let unit = Unit(rawValue: u), rest.count > 1,
              rest.dropLast().allSatisfy(\.isASCIIDigit), let n = Int(rest.dropLast()),
              n <= Repeater.maxValue else { return nil }
        self.init(kind: kind, value: n, unit: unit, habit: habit)
    }

    public var string: String { "\(kind.rawValue)\(value)\(unit.rawValue)\(habit ?? "")" }
}

/// An org timestamp in protocol form: "DATE [HH:MM[-HH:MM]] [REPEATER] [WARNING]".
public struct OrgTimestamp: Hashable, Sendable {
    public var date: CivilDate
    public var time: ClockTime?
    public var endTime: ClockTime?
    public var repeater: Repeater?
    public var warning: String?

    public init(date: CivilDate, time: ClockTime? = nil, endTime: ClockTime? = nil,
                repeater: Repeater? = nil, warning: String? = nil) {
        self.date = date; self.time = time; self.endTime = endTime
        self.repeater = repeater; self.warning = warning
    }

    /// Parses both protocol form and org form ("<2026-12-05 Sat 10:00 +1w>").
    public init?(_ string: String) {
        let cleaned = string.map { "<>[]".contains($0) ? " " : $0 }
        let tokens = String(cleaned).split(whereSeparator: { $0 == " " || $0 == "\t" })
        guard let first = tokens.first, let d = CivilDate(string: String(first)) else { return nil }
        date = d
        for tok in tokens.dropFirst() {
            if time == nil, tok.first?.isNumber == true, tok.contains(":") {
                let parts = tok.split(separator: "-", omittingEmptySubsequences: false)
                if let t = ClockTime(token: parts[0]) {
                    time = t
                    if parts.count == 2 { endTime = ClockTime(token: parts[1]) }
                    continue
                }
            }
            if repeater == nil, let r = Repeater(token: tok) { repeater = r; continue }
            if warning == nil, OrgTimestamp.isWarning(tok) { warning = String(tok); continue }
            // Day names and anything unknown are dropped.
        }
    }

    static func isWarning(_ tok: Substring) -> Bool {
        var s = tok
        guard s.first == "-" else { return false }
        s = s.dropFirst()
        if s.first == "-" { s = s.dropFirst() }
        guard let u = s.last, Repeater.Unit(rawValue: u) != nil, s.count > 1,
              s.dropLast().allSatisfy(\.isASCIIDigit) else { return false }
        return true
    }

    public var string: String {
        var parts = [date.string]
        if let t = time {
            parts.append(t.string + (endTime.map { "-" + $0.string } ?? ""))
        }
        if let r = repeater { parts.append(r.string) }
        if let w = warning { parts.append(w) }
        return parts.joined(separator: " ")
    }

    /// Org form, such as "<2026-12-05 Sat 10:00 +1w>".
    public var orgString: String {
        let names = ["Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat"]
        let rest = string.dropFirst(date.string.count)
        return "<\(date.string) \(names[date.weekday])\(rest)>"
    }

    /// Active timestamps with a repeater in `text`, such as in a body.
    static func repeatingActive(in text: String) -> [(range: Range<String.Index>, ts: OrgTimestamp)] {
        guard let re = try? NSRegularExpression(pattern: "<[0-9]{4}-[0-9]{2}-[0-9]{2}[^>\\n]*>") else { return [] }
        return re.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap { m in
            guard let range = Range(m.range, in: text),
                  let ts = OrgTimestamp(String(text[range])), ts.repeater != nil else { return nil }
            return (range, ts)
        }
    }

    public static func normalize(_ s: String?) -> String? {
        s.flatMap { OrgTimestamp($0) }?.string
    }

    var start: LocalDateTime { LocalDateTime(date: date, minutes: time?.minutes ?? 0) }

    // MARK: Repeating (same results as org-auto-repeat-maybe)

    func shifted(by n: Int, unit: Repeater.Unit) -> OrgTimestamp {
        var t = self
        switch unit {
        case .hour:
            let moved = LocalDateTime(date: date, minutes: (time?.minutes ?? 0) + n * 60)
            t.date = moved.date
            // org gives a date-only timestamp a time when the shift is not whole days
            if time != nil || n % 24 != 0 {
                let duration = endTime.map { $0.minutes - (time?.minutes ?? 0) }
                t.time = ClockTime(hour: moved.minutes / 60, minute: moved.minutes % 60)
                if let duration {
                    let end = floorMod(moved.minutes + duration, 1440)
                    t.endTime = ClockTime(hour: end / 60, minute: end % 60)
                }
            }
        case .day: t.date = date.adding(days: n)
        case .week: t.date = date.adding(days: 7 * n)
        case .month: t.date = date.adding(months: n)
        case .year: t.date = date.adding(months: 12 * n)
        }
        return t
    }

    /// The timestamp after marking the entry done at `now`, or self when it does not repeat.
    public func repeated(now: LocalDateTime) -> OrgTimestamp {
        guard repeater != nil else { return self }
        var t = nextOccurrence(now: now)
        // org drops a delay ("--2d"), which applies to the first occurrence only;
        // a warning ("-2d") stays
        if t.warning?.hasPrefix("--") == true { t.warning = nil }
        return t
    }

    private func nextOccurrence(now: LocalDateTime) -> OrgTimestamp {
        guard let r = repeater else { return self }
        switch r.kind {
        case .cumulate:
            return shifted(by: r.value, unit: r.unit)
        case .catchUp:
            guard r.value > 0 else { return self }
            var t = self
            var count = 0  // a guard against a far past date with a small repeater
            // org compares the time for hourly repeaters, and only the date otherwise
            let ahead = { (t: OrgTimestamp) in r.unit == .hour ? now < t.start : now.date < t.date }
            repeat {
                t = t.shifted(by: r.value, unit: r.unit)
                count += 1
            } while !ahead(t) && count < 100_000
            return t
        case .restart:
            var t = self
            if r.unit == .hour {
                t.date = now.date
                let duration = endTime.map { $0.minutes - (time?.minutes ?? 0) }
                t.time = ClockTime(hour: now.minutes / 60, minute: now.minutes % 60)
                if let duration {
                    let end = floorMod(now.minutes + duration, 1440)
                    t.endTime = ClockTime(hour: end / 60, minute: end % 60)
                }
            } else {
                t.date = now.date
            }
            return t.shifted(by: r.value, unit: r.unit)
        }
    }
}

private extension Character {
    var isASCIIDigit: Bool { ("0"..."9").contains(self) }
}
