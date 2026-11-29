import Foundation

/// Operation timestamps: fixed width UTC strings "YYYY-MM-DDTHH:MM:SS.mmmZ".
public enum OpTime {
    /// Normalize a timestamp from the log (adds milliseconds when missing).
    public static func normalize(_ ts: String) -> String {
        guard ts.hasSuffix("Z"), ts.count >= 20 else { return ts }
        let body = ts.dropLast()
        let main = body.prefix(19)
        guard main.count == 19 else { return ts }
        var frac = ""
        if body.count > 19 {
            let rest = body.dropFirst(19)
            guard rest.first == "." else { return ts }
            frac = String(rest.dropFirst())
        }
        frac = String((frac + "000").prefix(3))
        return "\(main).\(frac)Z"
    }

    /// Milliseconds since 1970 for a normalized timestamp, or nil.
    public static func milliseconds(_ ts: String) -> Int64? {
        let s = Array(ts.utf8)
        guard s.count == 24 else { return nil }
        func num(_ from: Int, _ len: Int) -> Int? {
            var n = 0
            for i in from..<(from + len) {
                let c = s[i]
                guard c >= 48 && c <= 57 else { return nil }
                n = n * 10 + Int(c - 48)
            }
            return n
        }
        guard let y = num(0, 4), let mo = num(5, 2), let d = num(8, 2),
              let h = num(11, 2), let mi = num(14, 2), let se = num(17, 2),
              let ms = num(20, 3) else { return nil }
        let days = CivilDate.daysFromCivil(y, mo, d)
        let secs = Int64(days) * 86400 + Int64(h * 3600 + mi * 60 + se)
        return secs * 1000 + Int64(ms)
    }

    public static func string(milliseconds: Int64) -> String {
        let secs = Int(floorDiv(milliseconds, 1000))
        let ms = Int(milliseconds - Int64(secs) * 1000)
        let days = floorDiv(secs, 86400)
        let rem = secs - days * 86400
        let date = CivilDate(days: days)
        return String(format: "%04d-%02d-%02dT%02d:%02d:%02d.%03dZ",
                      date.year, date.month, date.day,
                      rem / 3600, (rem % 3600) / 60, rem % 60, ms)
    }

    public static func nowMilliseconds() -> Int64 {
        Int64((Date().timeIntervalSince1970 * 1000).rounded(.down))
    }

    /// Hybrid logical clock: never earlier than anything already seen.
    public static func next(after maxSeen: String?, now: Int64 = nowMilliseconds()) -> Int64 {
        let seen = maxSeen.flatMap(milliseconds) ?? 0
        return max(now, seen + 1)
    }

    public static func date(_ ts: String) -> Date? {
        milliseconds(ts).map { Date(timeIntervalSince1970: Double($0) / 1000) }
    }
}

func floorDiv(_ a: Int, _ b: Int) -> Int {
    let q = a / b
    return (a % b != 0 && ((a < 0) != (b < 0))) ? q - 1 : q
}

func floorDiv(_ a: Int64, _ b: Int64) -> Int64 {
    let q = a / b
    return (a % b != 0 && ((a < 0) != (b < 0))) ? q - 1 : q
}

func floorMod(_ a: Int, _ b: Int) -> Int {
    a - floorDiv(a, b) * b
}
