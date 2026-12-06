import Foundation
import TaskSyncCore

extension OrgTimestamp {
    /// The start of the day, in the user's calendar.
    var dayStart: Date { Calendar.current.date(from: DateComponents(year: year, month: month, day: day))! }

    /// The stamp for `date`, keeping the time of `old` when there is one.
    init?(date: Date, keepingTimeOf old: OrgTimestamp?) {
        let c = Calendar.current.dateComponents([.year, .month, .day], from: date)
        self.init(
            year: c.year!, month: c.month!, day: c.day!,
            time: old?.time.map { (hour: $0.hour, minute: $0.minute) })
    }

    /// The time of day in the user's format, `9:30 AM` or `09:30`, or nil for
    /// a stamp without a time.
    var timeText: String? {
        time.map {
            Calendar.current.date(bySettingHour: $0.hour, minute: $0.minute, second: 0, of: dayStart)!
                .formatted(date: .omitted, time: .shortened)
        }
    }
}

extension EventTime {
    /// The time for people: `Dec 6, 10:15`, in the user's time zone.
    var display: String {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        guard let date = f.date(from: text) else { return text }
        return date.formatted(.dateTime.month(.abbreviated).day().hour().minute())
    }
}
