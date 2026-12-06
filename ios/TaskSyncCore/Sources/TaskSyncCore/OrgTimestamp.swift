/// The date and optional time of one org timestamp, `<...>` (active) or
/// `[...]` (inactive). Repeaters (`+1w`, `++1d`, `.+1m`) and warnings (`-3d`)
/// are checked for form and kept in `text`, but take no part in ordering.
public struct OrgTimestamp: Equatable, CustomStringConvertible {
    public struct Time: Equatable {
        public let hour: Int
        public let minute: Int

        public init(hour: Int, minute: Int) {
            self.hour = hour
            self.minute = minute
        }
    }

    /// The timestamp as written, which is what a `scheduled` or `deadline`
    /// event holds.
    public let text: String
    public let year: Int
    public let month: Int
    public let day: Int
    /// The start time, when there is one. The end of a range `10:00-11:30` is
    /// ignored.
    public let time: Time?
    public let isActive: Bool
    /// The first repeater cookie, `+1w`, `++1w` or `.+1w`, when there is one.
    public let repeater: Repeater?

    public struct Repeater: Equatable {
        /// `+` adds the interval once, `++` until the date is in the future,
        /// `.+` counts from today.
        public enum Kind: Equatable { case cumulate, catchUp, restart }
        public enum Unit: Equatable { case hour, day, week, month, year }
        public let kind: Kind
        public let value: Int
        public let unit: Unit

        public init(kind: Kind, value: Int, unit: Unit) {
            self.kind = kind
            self.value = value
            self.unit = unit
        }

        /// As Org writes it: `+1w`, `++2d`, `.+3m`.
        public var cookie: String {
            let sign = kind == .cumulate ? "+" : kind == .catchUp ? "++" : ".+"
            let letter: String
            switch unit {
            case .hour: letter = "h"
            case .day: letter = "d"
            case .week: letter = "w"
            case .month: letter = "m"
            case .year: letter = "y"
            }
            return "\(sign)\(value)\(letter)"
        }
    }

    public var description: String { text }

    /// Minutes since midnight, `-1` for no time, so a day's untimed stamps
    /// come before its timed ones.
    private var minutes: Int { time.map { $0.hour * 60 + $0.minute } ?? -1 }

    /// True when `self` is on an earlier date, or the same date and an earlier
    /// time. An untimed stamp is earlier than a timed one of its day.
    public func isBefore(_ other: OrgTimestamp) -> Bool {
        let a = (year, month, day, minutes), b = (other.year, other.month, other.day, other.minutes)
        return a < b
    }

    /// True when both fall on the same day and have the same time.
    public func sameMoment(as other: OrgTimestamp) -> Bool {
        (year, month, day, minutes) == (other.year, other.month, other.day, other.minutes)
    }

    /// Parses one timestamp, exactly: no text around it, no ranges
    /// `<a>--<b>`. Day names are not checked against the date, as in Org.
    public init?(_ text: String) {
        let chars = Array(text)
        guard chars.count >= 12, let open = chars.first, let close = chars.last,
            (open == "<" && close == ">") || (open == "[" && close == "]")
        else { return nil }
        let parts = chars[1..<(chars.count - 1)].split(
            separator: " ", omittingEmptySubsequences: false)
        guard let dateText = parts.first, dateText.count == 10,
            let date = OrgTimestamp.parseDate(Array(dateText))
        else { return nil }
        var rest = parts.dropFirst()
        if let first = rest.first, !first.isEmpty, first.allSatisfy({ $0.isLetter }) {
            rest = rest.dropFirst()
        }
        var time: Time?
        if let first = rest.first, first.first?.isNumber == true {
            guard let t = OrgTimestamp.parseTime(Array(first)) else { return nil }
            time = t
            rest = rest.dropFirst()
        }
        guard rest.allSatisfy({ OrgTimestamp.isCookie(Array($0)) }) else { return nil }
        repeater = rest.lazy.compactMap { OrgTimestamp.parseRepeater(Array($0)) }.first
        self.text = text
        year = date.0
        month = date.1
        day = date.2
        self.time = time
        isActive = open == "<"
    }

    /// The day of the stamp.
    public var date: CivilDate { CivilDate(year: year, month: month, day: day)! }

    /// The stamp with its date replaced, and its time, repeater and warning
    /// kept. The day name is written again, in English.
    public func moved(to new: CivilDate) -> OrgTimestamp {
        rebuilt(date: new, time: timeToken, cookies: cookies)
    }

    /// The stamp with a start time, or with none; the rest is kept.
    public func with(time new: Time?) -> OrgTimestamp {
        func two(_ n: Int) -> String { n < 10 ? "0\(n)" : "\(n)" }
        return rebuilt(date: date, time: new.map { "\(two($0.hour)):\(two($0.minute))" }, cookies: cookies)
    }

    /// The stamp with a repeater, or with none; a warning is kept.
    public func with(repeater new: Repeater?) -> OrgTimestamp {
        let warnings = cookies.filter { OrgTimestamp.parseRepeater(Array($0)) == nil }
        return rebuilt(date: date, time: timeToken, cookies: (new.map { [$0.cookie] } ?? []) + warnings)
    }

    /// The tokens after the day name: an optional time, then cookies.
    private var tokens: [String] {
        var rest = text.dropFirst().dropLast().split(separator: " ", omittingEmptySubsequences: false)
            .dropFirst()
        if let first = rest.first, !first.isEmpty, first.allSatisfy({ $0.isLetter }) {
            rest = rest.dropFirst()
        }
        return rest.map(String.init)
    }

    private var timeToken: String? { time == nil ? nil : tokens.first }
    private var cookies: [String] { time == nil ? tokens : Array(tokens.dropFirst()) }

    private func rebuilt(date new: CivilDate, time: String?, cookies: [String]) -> OrgTimestamp {
        let names = ["Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat"]
        let body = ([new.description, names[new.weekday]] + (time.map { [$0] } ?? []) + cookies)
            .joined(separator: " ")
        return OrgTimestamp((isActive ? "<" : "[") + body + (isActive ? ">" : "]"))!
    }

    /// Where Org moves the stamp when its task is marked done, or nil when it
    /// has no repeater, or one in hours, which this does not do. `+` adds the
    /// interval once; `++` adds it until the date is after `today`; `.+` adds
    /// it to `today`.
    public func nextOccurrence(after today: CivilDate) -> OrgTimestamp? {
        guard let r = repeater, r.unit != .hour, r.value > 0 else { return nil }
        func step(_ d: CivilDate) -> CivilDate {
            switch r.unit {
            case .hour, .day: return d.adding(days: r.value)
            case .week: return d.adding(days: 7 * r.value)
            case .month: return d.adding(months: r.value)
            case .year: return d.adding(years: r.value)
            }
        }
        switch r.kind {
        case .cumulate: return moved(to: step(date))
        case .restart: return moved(to: step(today))
        case .catchUp:
            var d = step(date)
            while d <= today { d = step(d) }
            return moved(to: d)
        }
    }

    /// An active timestamp for a date and optional time, with the day name
    /// Org writes (English).
    public init?(year: Int, month: Int, day: Int, time: (hour: Int, minute: Int)? = nil) {
        guard OrgTimestamp.valid(year, month, day) else { return nil }
        let names = ["Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat"]
        let weekday = CivilDate(year: year, month: month, day: day)!.weekday
        func two(_ n: Int) -> String { n < 10 ? "0\(n)" : "\(n)" }
        var text = "<\(String(repeating: "0", count: max(0, 4 - String(year).count)))\(year)"
            + "-\(two(month))-\(two(day)) \(names[weekday])"
        if let t = time { text += " \(two(t.hour)):\(two(t.minute))" }
        self.init(text + ">")
    }

    private static func valid(_ year: Int, _ month: Int, _ day: Int) -> Bool {
        guard (1...9999).contains(year), (1...12).contains(month) else { return false }
        let leap = year % 4 == 0 && (year % 100 != 0 || year % 400 == 0)
        let days = [31, leap ? 29 : 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31][month - 1]
        return (1...days).contains(day)
    }

    private static func digits(_ s: ArraySlice<Character>) -> Int? {
        guard !s.isEmpty, s.allSatisfy({ $0.isASCII && $0.isNumber }) else { return nil }
        return Int(String(s))
    }

    private static func parseDate(_ c: [Character]) -> (Int, Int, Int)? {
        guard c[4] == "-", c[7] == "-", let y = digits(c[0..<4]), let m = digits(c[5..<7]),
            let d = digits(c[8..<10]), valid(y, m, d)
        else { return nil }
        return (y, m, d)
    }

    /// `H:MM`, `HH:MM`, or a range of two of them.
    private static func parseTime(_ c: [Character]) -> Time? {
        let ends = c.split(separator: "-", omittingEmptySubsequences: false)
        guard ends.count <= 2 else { return nil }
        var times: [Time] = []
        for e in ends {
            let hm = e.split(separator: ":", omittingEmptySubsequences: false)
            guard hm.count == 2, hm[0].count <= 2, hm[1].count == 2,
                let h = digits(hm[0]), let m = digits(hm[1]), h < 24, m < 60
            else { return nil }
            times.append(Time(hour: h, minute: m))
        }
        return times[0]
    }

    /// The repeater of one cookie, nil for a warning.
    private static func parseRepeater(_ c: [Character]) -> Repeater? {
        var i = 0
        var kind = Repeater.Kind.cumulate
        if c.first == "." {
            kind = .restart
            i = 1
        }
        guard i < c.count, c[i] == "+" else { return nil }
        while i < c.count, c[i] == "+" { i += 1 }
        if kind != .restart, i == 2 { kind = .catchUp }
        let start = i
        while i < c.count, c[i].isASCII, c[i].isNumber { i += 1 }
        guard i > start, i < c.count, let value = Int(String(c[start..<i])) else { return nil }
        let unit: Repeater.Unit
        switch c[i] {
        case "h": unit = .hour
        case "d": unit = .day
        case "w": unit = .week
        case "m": unit = .month
        default: unit = .year
        }
        return Repeater(kind: kind, value: value, unit: unit)
    }

    /// `+1w`, `++2d`, `.+3m`, `-4y`, `--5h`, with an optional `/2d` after a repeater.
    private static func isCookie(_ c: [Character]) -> Bool {
        var i = 0
        if c.first == "." { i += 1 }
        let signStart = i
        while i < c.count, c[i] == "+" || c[i] == "-" { i += 1 }
        let signs = c[signStart..<i]
        guard (1...2).contains(signs.count), Set(signs).count == 1 else { return false }
        // `.+` is the only form with a dot.
        guard c.first != "." || (signs.count == 1 && signs.first == "+") else { return false }
        func interval(_ from: Int) -> Int? {
            var j = from
            while j < c.count, c[j].isASCII, c[j].isNumber { j += 1 }
            guard j > from, j < c.count, "hdwmy".contains(c[j]) else { return nil }
            return j + 1
        }
        guard var end = interval(i) else { return false }
        if end < c.count {
            // A `/` range belongs to a repeater, not a warning.
            guard c[end] == "/", signs.first == "+" || c.first == "." else { return false }
            guard let e = interval(end + 1) else { return false }
            end = e
        }
        return end == c.count
    }
}
