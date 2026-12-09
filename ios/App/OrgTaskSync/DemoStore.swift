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
        var events: [Event] = []

    /// A stamp `days` from today, with an optional time.
    func stamp(_ days: Int, _ time: (Int, Int)? = nil, repeating cookie: String? = nil) -> String {
        let day = CivilDate(now).adding(days: days)
        let plain = OrgTimestamp(
            year: day.year, month: day.month, day: day.day,
            time: time.map { (hour: $0.0, minute: $0.1) })!
        guard let cookie else { return plain.text }
        return String(plain.text.dropLast()) + " \(cookie)>"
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
        let project = TaskID("project-a")!

        task("project-a", "案件Aの対応", in: work, todo: nil, body: "見積もりから納品までをこの下にまとめる。")
        task(
            "estimate", "見積書を送る", in: .task(project), priority: .a, tags: ["仕事", "メール"],
            deadline: stamp(-2), body: "先方の担当者に PDF で送る。")
        task(
            "weekly", "週報を書く", in: work, priority: .b, tags: ["仕事"],
            deadline: stamp(0, nil, repeating: "+1w"))
        task("meeting-room", "第2会議室を予約", in: work, tags: ["仕事"], scheduled: stamp(0, (15, 0)))
        task("trip", "出張の手配をする", in: work, tags: ["仕事"], deadline: stamp(9))
        task(
            "garbage", "ゴミ出し（資源）", in: home, tags: ["家事"], scheduled: stamp(-1, nil, repeating: "+1w"))
        task("dentist", "歯医者の予約", in: home, tags: ["健康"], scheduled: stamp(0, (10, 0)))
        task(
            "bulb", "電球を買う", in: home, priority: .b, tags: ["買い物", "家事", "急ぎ"],
            scheduled: stamp(1))
        task(
            "year-end", "年末調整の書類", in: home, priority: .a, tags: ["手続き", "仕事"],
            deadline: stamp(3),
            body: "源泉徴収票と控除証明書をそろえる。")
        task("checkup", "健康診断を受ける", in: home, tags: ["健康"], scheduled: stamp(20, (9, 30)))
        task("library", "本を返す", in: home, scheduled: stamp(5))
        task("photos", "写真を整理する", in: home)
        task("electricity", "電気代を払う", in: home, todo: "DONE", scheduled: stamp(-1))
        task("old-blog", "旧ブログを移行する", in: home, todo: "CANCELLED", archived: true)
        task("moving", "引っ越し先の候補を探す", in: inbox, tags: ["家"])
        task("rust", "Rust の本を読む", in: inbox, tags: ["勉強"])

        // The same title edited on two devices without seeing each other.
        let later = EventTime.at(now.addingTimeInterval(-3600))
        events.append(
            Event(
                id: "meeting-room.title.iphone", task: "meeting-room",
                value: .title("会議室を予約"), replaces: [], at: later, device: "iphone"))
    }
}
