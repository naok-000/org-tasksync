import Foundation

public struct Conflict: Hashable, Sendable {
    public var value: String
    public var stamp: String

    /// Device that wrote the value that lost.
    public var device: String { stamp.split(separator: "|").dropFirst().first.map(String.init) ?? "" }
    public var date: Date? { stamp.split(separator: "|").first.flatMap { OpTime.date(String($0)) } }
}

/// The merged state of one heading.
public struct TaskNode: Hashable, Sendable, Identifiable {
    public static let defaultFile = "inbox.org"
    public static let fieldNames = ["title", "todo", "priority", "tags", "scheduled",
                                    "deadline", "body", "properties", "archived"]

    public let id: String
    public var created = false
    public var parent: String?
    public var file: String?
    public var title = ""
    public var todo: String?
    public var priority: String?
    public var tags: [String] = []
    public var scheduled: String?
    public var deadline: String?
    public var body = ""
    public var properties: [String: String] = [:]
    public var archived = false
    /// Stamp of the operation that set each field.
    public var stamps: [String: String] = [:]
    public var conflicts: [Conflict] = []
    /// Values of fields this version does not know (kept for forward compatibility).
    public var extra: [String: JSONValue] = [:]
    /// Stamp of the create operation (orders siblings).
    public var createdStamp: String?

    public init(id: String) { self.id = id }

    public var scheduledTimestamp: OrgTimestamp? { scheduled.flatMap { OrgTimestamp($0) } }
    public var deadlineTimestamp: OrgTimestamp? { deadline.flatMap { OrgTimestamp($0) } }
    public var isRepeating: Bool {
        scheduledTimestamp?.repeater != nil || deadlineTimestamp?.repeater != nil
    }

    /// The value of a field in JSON form (as written to the log).
    public func json(_ field: String) -> JSONValue {
        switch field {
        case "title": return .string(title)
        case "todo": return .optionalString(todo)
        case "priority": return .optionalString(priority)
        case "tags": return .strings(tags)
        case "scheduled": return .optionalString(scheduled)
        case "deadline": return .optionalString(deadline)
        case "body": return .string(body)
        case "properties": return .object(properties.mapValues { .string($0) })
        case "archived": return .bool(archived)
        default: return extra[field] ?? .null
        }
    }

    mutating func set(_ field: String, _ value: JSONValue, stamp: String, base: String?) {
        switch field {
        case "title": title = value.stringValue ?? ""
        case "todo": todo = value.stringValue.flatMap { $0.isEmpty ? nil : $0 }
        case "priority": priority = value.stringValue.flatMap { $0.isEmpty ? nil : $0 }
        case "tags": tags = (value.arrayValue ?? []).compactMap { $0.stringValue }
        case "scheduled": scheduled = OrgTimestamp.normalize(value.stringValue)
        case "deadline": deadline = OrgTimestamp.normalize(value.stringValue)
        case "body":
            let new = value.stringValue ?? ""
            if let current = stamps["body"], !body.isEmpty, body != new, base != current {
                conflicts.append(Conflict(value: body, stamp: current))
            }
            body = new
        case "properties":
            var p: [String: String] = [:]
            for (k, v) in value.objectValue ?? [:] {
                switch v {
                case .string(let s): p[k] = s
                case .int(let i): p[k] = String(i)
                case .double(let d): p[k] = String(d)
                case .bool(let b): p[k] = b ? "t" : "nil"
                default: break
                }
            }
            properties = p
        case "archived": archived = value.boolValue ?? false
        default: extra[field] = value
        }
        stamps[field] = stamp
    }
}

public struct Keywords: Hashable, Sendable {
    public var active: [String]
    public var done: [String]

    public static let `default` = Keywords(active: ["TODO", "NEXT", "WAIT"], done: ["DONE", "CANCELLED"])

    public var all: [String] { active + done }

    public func isDone(_ kw: String?) -> Bool { kw.map { done.contains($0) } ?? false }
    public func isActive(_ kw: String?) -> Bool { kw.map { !done.contains($0) } ?? false }

    public var doneKeyword: String { done.first ?? "DONE" }
    public var cancelKeyword: String {
        done.first { $0 == "CANCELLED" || $0 == "CANCELED" } ?? done.last ?? "CANCELLED"
    }
    public var todoKeyword: String { active.first ?? "TODO" }
}

/// The result of merging all logs.
public struct TaskState: Sendable {
    public static let configID = "#config"

    public var nodes: [String: TaskNode] = [:]
    /// Largest operation timestamp seen.
    public var maxTs: String?

    public init() {}

    public var keywords: Keywords {
        guard let obj = nodes[TaskState.configID]?.extra["keywords"]?.objectValue else { return .default }
        let active = (obj["active"]?.arrayValue ?? []).compactMap { $0.stringValue }
        let done = (obj["done"]?.arrayValue ?? []).compactMap { $0.stringValue }
        if active.isEmpty && done.isEmpty { return .default }
        return Keywords(active: active, done: done)
    }

    /// Ancestors of `id`, nearest first (stops at cycles and unknown ids).
    public func ancestors(of id: String) -> [String] {
        var seen: Set<String> = [id]
        var result: [String] = []
        var p = nodes[id]?.parent
        while let cur = p, !seen.contains(cur) {
            seen.insert(cur)
            result.append(cur)
            p = nodes[cur]?.parent
        }
        return result
    }

    public func isEffectivelyArchived(_ id: String) -> Bool {
        ([id] + ancestors(of: id)).contains { nodes[$0]?.archived == true }
    }

    /// Visible headings (created, not archived, not internal).
    public var visibleNodes: [TaskNode] {
        nodes.values.filter { $0.created && !$0.id.hasPrefix("#") && !isEffectivelyArchived($0.id) }
    }

    public func children(of id: String?) -> [TaskNode] {
        visibleNodes.filter { $0.parent == id }
            .sorted { ($0.createdStamp ?? "") < ($1.createdStamp ?? "") }
    }

    /// Ids of `id` and everything below it.
    public func subtree(of id: String) -> Set<String> {
        var result: Set<String> = [id]
        var changed = true
        while changed {
            changed = false
            for n in nodes.values where !result.contains(n.id) {
                if let p = n.parent, result.contains(p) {
                    result.insert(n.id)
                    changed = true
                }
            }
        }
        return result
    }
}

public enum Reducer {
    /// Merge operations from all devices (any order, duplicates allowed).
    public static func reduce<S: Sequence>(_ ops: S) -> TaskState where S.Element == Op {
        var seen = Set<String>()
        var unique: [Op] = []
        for op in ops where seen.insert(op.key).inserted {
            unique.append(op)
        }
        unique.sort(by: Op.ordered)
        var state = TaskState()
        for op in unique {
            apply(op, to: &state)
        }
        return state
    }

    static func apply(_ op: Op, to state: inout TaskState) {
        var node = state.nodes[op.id] ?? TaskNode(id: op.id)
        let stamp = op.stamp
        if state.maxTs.map({ $0 < op.ts }) ?? true { state.maxTs = op.ts }
        switch op.op {
        case .create:
            node.created = true
            node.parent = op.parent
            node.file = op.file
            if node.createdStamp == nil { node.createdStamp = stamp }
            for (k, v) in (op.fields ?? [:]).sorted(by: { $0.key < $1.key }) {
                node.set(k, v, stamp: stamp, base: nil)
            }
        case .set:
            if let f = op.field {
                node.set(f, op.value ?? .null, stamp: stamp, base: op.base)
            }
        case .move:
            node.parent = op.parent
            if let f = op.file { node.file = f }
        }
        state.nodes[op.id] = node
    }
}
