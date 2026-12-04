import Foundation

public enum AgendaRange: String, CaseIterable, Identifiable, Sendable {
    case today, week, all
    public var id: String { rawValue }
    public var title: String {
        switch self {
        case .today: return "今日"
        case .week: return "今週"
        case .all: return "すべて"
        }
    }
}

public enum DateKind: String, Sendable {
    case deadline, scheduled
    public var label: String { self == .deadline ? "期限" : "予定" }
}

public struct AgendaItem: Identifiable, Hashable, Sendable {
    public var id: String { node.id }
    public var node: TaskNode
    public var kind: DateKind?
    public var timestamp: OrgTimestamp?
    /// Days from today to the date (negative = past).
    public var offset: Int?

    public var isOverdue: Bool { kind == .deadline && (offset ?? 0) < 0 }

    /// e.g. "期限 11/26（2日超過）", "予定 12/1 10:00（明日）"
    public var dateLabel: String? {
        guard let kind, let ts = timestamp, let offset else { return nil }
        var s = "\(kind.label) \(ts.date.month)/\(ts.date.day)"
        if let t = ts.time { s += " \(t.string)" }
        return s + "（\(AgendaItem.relative(offset, kind: kind))）"
    }

    static func relative(_ offset: Int, kind: DateKind) -> String {
        switch offset {
        case 0: return "今日"
        case 1: return "明日"
        case -1 where kind == .scheduled: return "昨日"
        case ..<0: return kind == .deadline ? "\(-offset)日超過" : "\(-offset)日前"
        default: return "\(offset)日後"
        }
    }
}

public struct AgendaSection: Identifiable, Hashable, Sendable {
    public enum Kind: String, Sendable {
        case overdue, today, dueSoon, upcoming, later, undated
    }
    public var id: Kind { kind }
    public var kind: Kind
    public var items: [AgendaItem]

    public var title: String {
        switch kind {
        case .overdue: return "期限切れ"
        case .today: return "今日"
        case .dueSoon: return "期限が近い"
        case .upcoming: return "明日以降（7日以内）"
        case .later: return "それ以降"
        case .undated: return "日付なし"
        }
    }
}

public enum Agenda {
    /// org-deadline-warning-days: deadlines show up this many days ahead.
    public static let deadlineWarningDays = 14

    /// Days ahead a deadline shows up: its own warning ("-3d") or the default.
    static func warningDays(_ ts: OrgTimestamp) -> Int {
        guard var w = ts.warning?.dropFirst() else { return deadlineWarningDays }
        if w.first == "-" { w = w.dropFirst() }
        guard let unit = w.last, let n = Int(w.dropLast()) else { return deadlineWarningDays }
        switch unit {
        case "h": return 0
        case "w": return n * 7
        case "m": return n * 30
        case "y": return n * 365
        default: return n
        }
    }

    static func priorityRank(_ p: String?) -> Int {
        // org treats a missing priority as B.
        guard let p, let c = p.unicodeScalars.first else { return Int(("B" as Unicode.Scalar).value) }
        return Int(c.value)
    }

    /// The date a task is listed under.
    public static func item(for node: TaskNode, today: CivilDate) -> AgendaItem {
        let s = node.scheduledTimestamp
        let d = node.deadlineTimestamp
        var choice: (DateKind, OrgTimestamp)?
        if let d, d.date < today {
            choice = (.deadline, d)
        } else if let s, let d {
            choice = d.date <= s.date ? (.deadline, d) : (.scheduled, s)
        } else if let d {
            choice = (.deadline, d)
        } else if let s {
            choice = (.scheduled, s)
        }
        guard let c = choice else { return AgendaItem(node: node) }
        let (kind, ts) = c
        return AgendaItem(node: node, kind: kind, timestamp: ts, offset: today.days(until: ts.date))
    }

    public static func sections(_ state: TaskState, today: CivilDate, range: AgendaRange) -> [AgendaSection] {
        let keywords = state.keywords
        var buckets: [AgendaSection.Kind: [AgendaItem]] = [:]
        for node in state.visibleNodes where keywords.isActive(node.todo) {
            let item = item(for: node, today: today)
            let kind: AgendaSection.Kind
            if let offset = item.offset {
                if item.isOverdue { kind = .overdue }
                else if offset <= 0 { kind = .today }      // includes past scheduled dates, like org-agenda
                else if offset <= 7 { kind = .upcoming }
                else { kind = .later }
            } else {
                kind = .undated
            }
            buckets[kind, default: []].append(item)
        }
        let wanted: [AgendaSection.Kind]
        switch range {
        case .today: wanted = [.overdue, .today, .dueSoon]
        case .week: wanted = [.overdue, .today, .upcoming, .dueSoon]
        case .all: wanted = [.overdue, .today, .upcoming, .later, .undated]
        }
        // Like org-agenda, a deadline within its warning period is shown before it
        // falls in the range.
        let shown = Set(wanted)
        for kind in [AgendaSection.Kind.upcoming, .later] where !shown.contains(kind) {
            var rest: [AgendaItem] = []
            for item in buckets[kind] ?? [] {
                if let d = item.node.deadlineTimestamp, case let offset = today.days(until: d.date),
                   offset > 0, offset <= warningDays(d) {
                    buckets[.dueSoon, default: []].append(
                        AgendaItem(node: item.node, kind: .deadline, timestamp: d, offset: offset))
                } else {
                    rest.append(item)
                }
            }
            buckets[kind] = rest
        }
        return wanted.compactMap { kind in
            guard let items = buckets[kind], !items.isEmpty else { return nil }
            return AgendaSection(kind: kind, items: items.sorted(by: ordered))
        }
    }

    /// Date ascending; on the same date deadlines first, then priority, then title.
    static func ordered(_ a: AgendaItem, _ b: AgendaItem) -> Bool {
        let da = a.timestamp.map { $0.date.days * 1440 + ($0.time?.minutes ?? -1) } ?? Int.max
        let db = b.timestamp.map { $0.date.days * 1440 + ($0.time?.minutes ?? -1) } ?? Int.max
        let dayA = a.timestamp?.date.days ?? Int.max
        let dayB = b.timestamp?.date.days ?? Int.max
        if dayA != dayB { return dayA < dayB }
        if a.kind != b.kind { return a.kind == .deadline }
        let pa = priorityRank(a.node.priority), pb = priorityRank(b.node.priority)
        if pa != pb { return pa < pb }
        if da != db { return da < db }
        if a.node.title != b.node.title { return a.node.title < b.node.title }
        return a.node.id < b.node.id
    }
}

/// Human readable descriptions of pending operations.
public enum OpDescriber {
    public static func describe(_ op: Op, state: TaskState) -> String {
        let title = state.nodes[op.id]?.title ?? op.fields?["title"]?.stringValue ?? "（不明なタスク）"
        let q = "『\(title)』"
        switch op.op {
        case .create:
            return "\(q)を追加"
        case .move:
            if let p = op.parent, let pt = state.nodes[p]?.title { return "\(q)を『\(pt)』の下へ移動" }
            return "\(q)を移動"
        case .set:
            let v = op.value ?? .null
            switch op.field ?? "" {
            case "todo":
                if let kw = v.stringValue { return "\(q)を \(kw) に変更" }
                return "\(q)の状態を解除"
            case "title": return "タイトルを\(q)に変更"
            case "body": return "\(q)のメモを編集"
            case "priority":
                if let p = v.stringValue { return "\(q)の優先度を \(p) に変更" }
                return "\(q)の優先度を解除"
            case "tags":
                let tags = (v.arrayValue ?? []).compactMap { $0.stringValue }
                return tags.isEmpty ? "\(q)のタグを削除" : "\(q)のタグを \(tags.joined(separator: " ")) に変更"
            case "scheduled", "deadline":
                let label = op.field == "deadline" ? "期限" : "予定"
                if let s = v.stringValue, let ts = OrgTimestamp(s) {
                    return "\(q)の\(label)を \(ts.date.month)/\(ts.date.day) に設定"
                }
                return "\(q)の\(label)を解除"
            case "archived":
                return v.boolValue == true ? "\(q)をアーカイブ" : "\(q)のアーカイブを解除"
            case "properties": return "\(q)のプロパティを変更"
            case "keywords": return "TODO キーワードの設定を更新"
            case let f where f.hasPrefix("conflict:"): return "\(q)の競合で退避された本文を片付け"
            default: return "\(q)の \(op.field ?? "?") を変更"
            }
        }
    }
}
