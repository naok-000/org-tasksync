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
        self.text = text
        year = date.0
        month = date.1
        day = date.2
        self.time = time
        isActive = open == "<"
    }

    /// An active timestamp for a date and optional time, with the day name
    /// Org writes (English).
    public init?(year: Int, month: Int, day: Int, time: (hour: Int, minute: Int)? = nil) {
        guard OrgTimestamp.valid(year, month, day) else { return nil }
        let names = ["Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat"]
        let offsets = [0, 3, 2, 5, 0, 3, 5, 1, 4, 6, 2, 4]
        let y = month < 3 ? year - 1 : year
        let weekday = (y + y / 4 - y / 100 + y / 400 + offsets[month - 1] + day) % 7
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
