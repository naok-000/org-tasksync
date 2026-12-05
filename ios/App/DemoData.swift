import Foundation
import TaskSyncCore

/// Sample data for screenshots: launch with `-demo` (and optionally `-demoScreen detail|capture|sync`).
enum Demo {
    static var isEnabled: Bool { ProcessInfo.processInfo.arguments.contains("-demo") }

    static var screen: String? {
        let args = ProcessInfo.processInfo.arguments
        guard let i = args.firstIndex(of: "-demoScreen"), i + 1 < args.count else { return nil }
        return args[i + 1]
    }

    @MainActor
    static func populate(_ store: TaskStore) {
        let today = CivilDate(Date())
        func day(_ n: Int, _ suffix: String = "") -> String {
            today.adding(days: n).string + suffix
        }
        let mac = "mac@demo01", linux = "linux@demo02"
        let work = "a0000000-0000-0000-0000-000000000001"
        let home = "a0000000-0000-0000-0000-000000000002"
        var drafts: [OpDraft] = []
        func add(_ id: String, _ title: String, todo: String? = "TODO", priority: String? = nil,
                 scheduled: String? = nil, deadline: String? = nil, tags: [String] = [],
                 body: String = "", parent: String? = nil, file: String) {
            var d = OpDraft(op: .create, id: id)
            d.parent = parent
            d.file = file
            d.fields = [
                "title": .string(title), "todo": .optionalString(todo), "priority": .optionalString(priority),
                "tags": .strings(tags), "scheduled": .optionalString(scheduled),
                "deadline": .optionalString(deadline), "body": .string(body),
                "properties": .object([:]), "archived": .bool(false),
            ]
            drafts.append(d)
        }
        add(work, "仕事", todo: nil, file: "work.org")
        add(home, "家のこと", todo: nil, file: "home.org")
        add("d1", "見積書を送る", priority: "A", deadline: day(-2), tags: ["仕事", "メール"],
            body: "先方の担当者に PDF で送る", parent: work, file: "work.org")
        add("d2", "歯医者の予約", scheduled: day(0, " 10:00"), tags: ["健康"], file: "inbox.org")
        add("d3", "週報を書く", priority: "B", deadline: day(0, " +1w"), tags: ["仕事"], parent: work, file: "work.org")
        add("d4", "ゴミ出し（資源）", scheduled: day(-1, " +1w"), tags: ["家事"], parent: home, file: "home.org")
        add("d5", "電球を買う", scheduled: day(1), tags: ["買い物", "家事", "急ぎではない"], parent: home, file: "home.org")
        add("d6", "年末調整の書類", priority: "A", deadline: day(4), tags: ["手続き"], file: "inbox.org")
        add("d7", "本を返す", priority: "C", scheduled: day(6), tags: ["図書館"], file: "inbox.org")
        add("d8", "旅行の計画", deadline: day(20), file: "inbox.org")
        add("d9", "読みたい本リストを整理", file: "inbox.org")
        drafts.insert(.set(TaskState.configPrefix + mac, other: "keywords",
                           .object(["active": .strings(["TODO", "NEXT", "WAIT"]),
                                    "done": .strings(["DONE", "CANCELLED"])])), at: 0)
        // Pretend these came from Emacs on the Mac an hour ago, plus one change from Linux.
        let base = OpTime.nowMilliseconds() - 3_600_000
        let macOps = drafts.enumerated().map { i, d in
            d.numbered(ts: OpTime.string(milliseconds: base + Int64(i)), dev: mac, seq: i + 1)
        }
        store.addRemote(macOps, name: Writer.fileName(writer: mac, ts: macOps[0].ts))
        let linuxOp = OpDraft.set("d4", .body, .string("朝 8 時まで"))
            .numbered(ts: OpTime.string(milliseconds: base + 600_000), dev: linux, seq: 1)
        store.addRemote([linuxOp], name: Writer.fileName(writer: linux, ts: linuxOp.ts))
        // One change that is waiting to be sent.
        if let n = store.state.nodes["d5"] {
            try? store.record(TaskActions.set(n, .priority, .string("B")))
        }
    }
}
