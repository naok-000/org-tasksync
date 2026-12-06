import Foundation
import TaskSyncCore

/// A store in memory holding sample tasks, for `-demo`: the screenshots and
/// the UI tests. Dates are relative to the day it starts, so the agenda always
/// has overdue, today, tomorrow and later items.
final class DemoStore: Store {
    private var events: [Event]
    private var version = 1

    init(now: Date = Date()) {
        events = DemoData(now: now).events
    }

    func list() throws -> (events: [Event], version: String) { (events, "demo-\(version)") }

    func add(_ new: [Event]) throws -> String {
        var seen = Set(events.map(\.id))
        let fresh = new.filter { seen.insert($0.id).inserted }
        if !fresh.isEmpty {
            events += fresh
            version += 1
        }
        return "demo-\(version)"
    }

    func at(_ version: String) throws -> [Event] { events }
}

private struct DemoData {
    let now: Date
    let calendar = Calendar.current
    var events: [Event] = []

    /// A stamp `days` from today, with an optional time.
    func stamp(_ days: Int, _ time: (Int, Int)? = nil) -> String {
        let day = calendar.date(byAdding: .day, value: days, to: now)!
        let c = calendar.dateComponents([.year, .month, .day], from: day)
        return OrgTimestamp(
            year: c.year!, month: c.month!, day: c.day!,
            time: time.map { (hour: $0.0, minute: $0.1) })!.text
    }

    mutating func task(
        _ id: String, _ title: String, in parent: Parent, todo: String? = "TODO",
        priority: Priority? = nil, tags: [String] = [], scheduled: String? = nil,
        deadline: String? = nil, body: String = "", archived: Bool = false
    ) {
        let at = EventTime.at(now.addingTimeInterval(-86400 * 3))
        let values: [FieldValue] = [
            .title(title), .body(body), .todo(todo), .priority(priority), .tags(tags),
            .scheduled(scheduled), .deadline(deadline), .parent(parent.value),
            .archived(archived),
        ]
        for v in values {
            events.append(
                Event(
                    id: "\(id).\(v.field.rawValue)", task: id, value: v, replaces: [], at: at,
                    device: "emacs"))
        }
    }

    init(now: Date) {
        self.now = now
        let work = Parent.file("work.org"), home = Parent.file("home.org")
        let inbox = Parent.file("inbox.org")
        let ship = TaskID("ship-2")!

        task(
            "ship-2", "Ship version 2.0", in: work, priority: .a, tags: ["release"],
            body: "Everything for the 2.0 release goes under this task.")
        task(
            "release-notes", "Prepare release notes", in: .task(ship), priority: .a,
            tags: ["release", "writing"], scheduled: stamp(0, (9, 30)),
            body: "Summarize the changes since 1.9 and credit the contributors.")
        task(
            "review-prs", "Review pull requests", in: .task(ship), tags: ["dev"],
            scheduled: stamp(0, (14, 0)), deadline: stamp(1))
        task(
            "changelog", "Update the changelog", in: .task(ship), tags: ["writing"],
            deadline: stamp(5))
        task(
            "expenses", "Submit expense report", in: work, priority: .b, tags: ["admin"],
            deadline: stamp(-1))
        task(
            "flaky-test", "Fix the flaky sync test", in: work, tags: ["dev"],
            scheduled: stamp(-3, (10, 0)))
        task(
            "offsite", "Plan team offsite", in: work, scheduled: stamp(9),
            body: "Venue, dates, and a rough budget.")
        task(
            "groceries", "Buy groceries", in: home, tags: ["errands"], scheduled: stamp(1, (18, 0)),
            body: "Milk, coffee, rice.")
        task(
            "passport", "Renew passport", in: home, priority: .b, deadline: stamp(12),
            body: "Photos are done. Book the appointment first.")
        task(
            "electricity", "Pay the electricity bill", in: home, todo: "DONE",
            scheduled: stamp(-1))
        task(
            "redesign", "Redesign the old website", in: home, todo: "CANCELLED", archived: true)
        task("book", "Read Designing Data-Intensive Applications", in: inbox, todo: nil,
            tags: ["reading"])

        // The same title edited on two devices without seeing each other.
        let later = EventTime.at(now.addingTimeInterval(-3600))
        events.append(
            Event(
                id: "offsite.title.iphone", task: "offsite",
                value: .title("Plan the offsite"), replaces: [], at: later, device: "iphone"))
    }
}
