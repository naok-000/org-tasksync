import Foundation
import TaskSyncCore

extension CivilDate {
    /// The day of `date` in the user's calendar.
    init(_ date: Date) {
        let c = Calendar.current.dateComponents([.year, .month, .day], from: date)
        self.init(year: c.year!, month: c.month!, day: c.day!)!
    }

    /// The start of the day, in the user's calendar.
    var start: Date { Calendar.current.date(from: DateComponents(year: year, month: month, day: day))! }

    /// A stamp for the day, with no time.
    var stamp: OrgTimestamp { OrgTimestamp(year: year, month: month, day: day)! }

    /// `12月6日（日）`, with the year when it is not `today`'s.
    func text(today: CivilDate) -> String {
        let names = ["日", "月", "火", "水", "木", "金", "土"]
        let base = "\(month)月\(day)日（\(names[weekday])）"
        return year == today.year ? base : "\(year)年" + base
    }
}

extension OrgTimestamp.Time {
    /// `09:30`, the same on every device.
    var text: String { String(format: "%02d:%02d", hour, minute) }

    /// The time on the day `date`, for a time picker.
    func on(_ date: Date) -> Date {
        Calendar.current.date(bySettingHour: hour, minute: minute, second: 0, of: date)!
    }
}

extension EventTime {
    /// The time for people: `12/6 10:15`, in the user's time zone.
    var display: String {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        guard let date = f.date(from: text) else { return text }
        let c = Calendar.current.dateComponents([.month, .day, .hour, .minute], from: date)
        return String(format: "%d/%d %d:%02d", c.month!, c.day!, c.hour!, c.minute!)
    }
}
