import Foundation

/// A body that lost to an edit not based on it (§5.3).
public struct Conflict: Hashable, Sendable {
    public var value: String
    /// The op that had set the body that lost.
    public var stamp: Stamp

    public var device: String { stamp.deviceName }
    public var date: Date? { stamp.date }
}

/// The merged state of one heading.
public struct TaskNode: Hashable, Sendable, Identifiable {
    public static let inboxFile = "inbox.org"

    public let id: String
    public var created = false
    /// The parent as written in the log. Use `TaskState.effectiveParent(of:)` for placement.
    public var parent: String?
    /// The file as written in the log. Use `TaskState.effectiveFile(of:)` for placement.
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
    /// The op that set each field.
    public var stamps: [String: Stamp] = [:]
    /// The op that set `parent` and `file`.
    public var placeStamp: Stamp?
    /// Fields without a property of their own: `keywords`, `conflict:<key>` and fields
    /// this version does not know (kept for forward compatibility).
    public var extra: [String: JSONValue] = [:]
    /// The first create (orders siblings).
    public var createdStamp: Stamp?
    /// The first create with a body.
    public var bodyCreate: Stamp?
    /// Bodies that lost to an edit, and that no edit was based on.
    public var candidates: [Conflict] = []
    /// Keys used as `base` of body edits.
    public var acks: Set<String> = []

    public init(id: String) { self.id = id }

    /// Bodies that lost to an edit not based on them, oldest first (§5.3).
    public var conflicts: [Conflict] {
        candidates.filter { $0.value != body }.sorted { $0.stamp.precedes($1.stamp) }
    }

    public var scheduledTimestamp: OrgTimestamp? { scheduled.flatMap { OrgTimestamp($0) } }
    public var deadlineTimestamp: OrgTimestamp? { deadline.flatMap { OrgTimestamp($0) } }
    public var isRepeating: Bool {
        scheduledTimestamp?.repeater != nil || deadlineTimestamp?.repeater != nil
    }

    /// Conflicts no device has dealt with yet (§5.3).
    public var openConflicts: [Conflict] {
        conflicts.filter { extra[TaskNode.conflictField($0.stamp.key)] != .string("resolved") }
    }

    /// Field recording that the conflict with `key` was dealt with.
    public static func conflictField(_ key: String) -> String { "conflict:" + key }
    public static func isConflictField(_ field: String) -> Bool { field.hasPrefix("conflict:") }

    /// Key of the op that set the body: what an edit of the body uses as `base`.
    public var bodyKey: String? { stamps["body"]?.key }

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

    /// Set a field as done by the op with `stamp`, if that op wins over the one that
    /// set it so far (§5).
    mutating func set(_ field: String, _ value: JSONValue, stamp: Stamp, base: String?) {
        if field == "body" {
            setBody(value.stringValue ?? "", stamp: stamp, base: base)
        } else if stamp.wins(over: stamps[field]) {
            assign(field, value, stamp: stamp)
        }
    }

    /// Store a field value without comparing stamps.
    mutating func assign(_ field: String, _ value: JSONValue, stamp: Stamp) {
        switch field {
        case "title": title = value.stringValue ?? ""
        case "todo": todo = value.stringValue.flatMap { $0.isEmpty ? nil : $0 }
        case "priority": priority = value.stringValue.flatMap { $0.isEmpty ? nil : $0 }
        case "tags": tags = (value.arrayValue ?? []).compactMap { $0.stringValue }
        case "scheduled": scheduled = OrgTimestamp.normalize(value.stringValue)
        case "deadline": deadline = OrgTimestamp.normalize(value.stringValue)
        case "body": body = value.stringValue ?? ""
        case "properties": properties = (value.objectValue ?? [:]).compactMapValues(\.stringValue)
        case "archived": archived = value.boolValue ?? false
        default: extra[field] = value
        }
        stamps[field] = stamp
    }

    /// Edits count as body edits, and of the creates only the first with a body.
    func isBodyEdit(_ stamp: Stamp) -> Bool {
        stamp.op != .create || stamp.key == bodyCreate?.key
    }

    mutating func keepIfLost(_ value: String, _ stamp: Stamp) {
        if !value.isEmpty && isBodyEdit(stamp) && !acks.contains(stamp.key) {
            candidates.append(Conflict(value: value, stamp: stamp))
        }
    }

    mutating func setBody(_ value: String, stamp: Stamp, base: String?) {
        if stamp.op == .create {
            if bodyCreate.map({ stamp.precedes($0) }) ?? true {
                if let old = bodyCreate { candidates.removeAll { $0.stamp.key == old.key } }
                bodyCreate = stamp
            }
        } else if let base {
            acks.insert(base)
            candidates.removeAll { $0.stamp.key == base }
        }
        guard isBodyEdit(stamp) else { return }
        if stamp.wins(over: stamps["body"]) {
            if let current = stamps["body"] { keepIfLost(body, current) }
            body = value
            stamps["body"] = stamp
        } else {
            keepIfLost(value, stamp)
        }
    }

    mutating func setPlace(parent: String?, file: String?, stamp: Stamp) {
        guard stamp.wins(over: placeStamp) else { return }
        self.parent = parent
        self.file = file
        placeStamp = stamp
    }
}

/// TODO keywords offered on this device (§3.3).
public struct Keywords: Hashable, Sendable {
    /// Not-done keywords every Emacs knows.
    public var active: [String]
    /// Done keywords every Emacs knows.
    public var done: [String]
    /// Keywords any Emacs treats as done.
    public var doneSet: Set<String>

    public init(active: [String], done: [String], doneSet: Set<String>? = nil) {
        self.active = active
        self.done = done
        self.doneSet = doneSet ?? Set(done)
    }

    /// org's own default, offered until an Emacs has written its keywords: any other
    /// keyword could be one that Emacs does not know.
    public static let `default` = Keywords(active: ["TODO"], done: ["DONE"])

    public var all: [String] { active + done }

    public func isDone(_ kw: String?) -> Bool { kw.map { doneSet.contains($0) } ?? false }
    public func isActive(_ kw: String?) -> Bool { kw.map { !doneSet.contains($0) } ?? false }

    public var doneKeyword: String { done.first ?? "DONE" }
    /// The done keyword that means cancelled, if Emacs has one: writing a plain done
    /// keyword instead would make cancelling look like completing.
    public var cancelKeyword: String? {
        done.first { $0 == "CANCELLED" || $0 == "CANCELED" }
    }
    public var todoKeyword: String { active.first ?? "TODO" }
}

/// The result of merging all logs.
public struct TaskState: Sendable {
    public static let configPrefix = "#config/"
    /// Settings older than this, relative to the newest op, are not used (§3.3).
    static let configLifetime: Int64 = 60 * 24 * 3600 * 1000

    public var nodes: [String: TaskNode] = [:]
    /// Largest operation timestamp seen.
    public var maxTs: String?
    /// Ops dropped because another op had the same (dev, seq) (§3).
    public var conflictingOps = 0
    /// writer -> highest seq included through snapshots (§9).
    public var coverage: [String: Int] = [:]
    /// id -> effective parent (§3.1). Filled by `Reducer.reduce`.
    public private(set) var effectiveParents: [String: String] = [:]

    public init() {}

    public var keywords: Keywords {
        let newest = maxTs.flatMap(OpTime.milliseconds) ?? 0
        let configs: [(active: [String], done: [String])] = nodes.values
            .filter { $0.id.hasPrefix(TaskState.configPrefix) }
            .sorted { $0.id < $1.id }
            .compactMap { node in
                guard let obj = node.extra["keywords"]?.objectValue,
                      let ts = node.stamps["keywords"].flatMap({ OpTime.milliseconds($0.ts) }),
                      newest - ts < TaskState.configLifetime else { return nil }
                return ((obj["active"]?.arrayValue ?? []).compactMap { $0.stringValue },
                        (obj["done"]?.arrayValue ?? []).compactMap { $0.stringValue })
            }
        guard let first = configs.first else { return .default }
        let doneSet = Set(configs.flatMap { $0.done })
        let known = { (kw: String) in configs.allSatisfy { $0.active.contains(kw) || $0.done.contains(kw) } }
        return Keywords(active: first.active.filter { known($0) && !doneSet.contains($0) },
                        done: first.done.filter(known),
                        doneSet: doneSet)
    }

    /// Whether the snapshots this state was built from include the op with `stamp`.
    public func covers(_ stamp: Stamp) -> Bool { stamp.seq <= coverage[stamp.dev, default: 0] }

    func isCreated(_ id: String?) -> Bool { id.flatMap { nodes[$0]?.created } ?? false }

    /// Ids of pseudo headings (settings), which are never shown.
    public static func isInternal(_ id: String) -> Bool { id.hasPrefix("#") }

    /// Compute the effective parents: a parent that is not created is ignored, and so
    /// is the parent of the smallest id of a cycle left by concurrent moves (§3.1).
    mutating func resolveTree() {
        var result: [String: String] = [:]
        for node in nodes.values {
            guard let p = node.parent, isCreated(p) else { continue }
            var seen: [String] = [node.id]
            var cur: String? = p
            while let c = cur, !seen.contains(c) {
                seen.append(c)
                cur = isCreated(c) ? nodes[c]?.parent : nil
            }
            // Coming back to the start means every node walked through is on a cycle.
            if cur == node.id && seen.min() == node.id { continue }
            result[node.id] = p
        }
        effectiveParents = result
    }

    public func effectiveParent(of id: String) -> String? { effectiveParents[id] }

    /// Effective ancestors of `id`, nearest first.
    public func ancestors(of id: String) -> [String] {
        var result: [String] = []
        var p = effectiveParents[id]
        while let cur = p {
            result.append(cur)
            p = effectiveParents[cur]
        }
        return result
    }

    /// The org file of `id`: the file of its topmost ancestor (§3.1).
    public func effectiveFile(of id: String) -> String {
        let root = ancestors(of: id).last ?? id
        return nodes[root]?.file ?? TaskNode.inboxFile
    }

    public func isEffectivelyArchived(_ id: String) -> Bool {
        ([id] + ancestors(of: id)).contains { nodes[$0]?.archived == true }
    }

    /// Visible headings (created, not archived, not internal).
    public var visibleNodes: [TaskNode] {
        nodes.values.filter { $0.created && !TaskState.isInternal($0.id) && !isEffectivelyArchived($0.id) }
    }

    /// Headings archived themselves (not just through an ancestor), newest first.
    public var archivedNodes: [TaskNode] {
        nodes.values.filter { $0.created && !TaskState.isInternal($0.id) && $0.archived }
            .sorted { ($0.stamps["archived"]?.ts ?? "") > ($1.stamps["archived"]?.ts ?? "") }
    }

    public func children(of id: String?) -> [TaskNode] {
        visibleNodes.filter { effectiveParents[$0.id] == id }
            .sorted { ($0.createdStamp?.ts ?? "", $0.id) < ($1.createdStamp?.ts ?? "", $1.id) }
    }

    /// Ids of `id` and everything below it.
    public func subtree(of id: String) -> Set<String> {
        var result: Set<String> = [id]
        var changed = true
        while changed {
            changed = false
            for (child, parent) in effectiveParents where !result.contains(child) && result.contains(parent) {
                result.insert(child)
                changed = true
            }
        }
        return result
    }
}

public enum Reducer {
    /// Merge operations from all devices (any order, duplicates allowed), onto `state`
    /// when given: the ops its snapshots cover are skipped.
    public static func reduce<S: Sequence>(_ ops: S, onto state: TaskState = TaskState()) -> TaskState
    where S.Element == Op {
        // Identical copies count once; different ops under one key are a writer's
        // bug, and both are dropped so that every device agrees (§3).
        var byKey: [String: Op?] = [:]
        for op in ops where !state.covers(op.stamp) {
            switch byKey[op.key] {
            case .none: byKey[op.key] = op
            case .some(let prev?) where prev != op: byKey[op.key] = .some(nil)
            default: break
            }
        }
        var state = state
        state.conflictingOps += byKey.values.filter { $0 == nil }.count
        // The result does not depend on the order; sorting only makes runs repeatable.
        for op in byKey.values.compactMap({ $0 }).sorted(by: Op.ordered) {
            apply(op, to: &state)
        }
        state.resolveTree()
        return state
    }

    static func apply(_ op: Op, to state: inout TaskState) {
        var node = state.nodes[op.id] ?? TaskNode(id: op.id)
        let stamp = op.stamp
        if state.maxTs.map({ $0 < op.ts }) ?? true { state.maxTs = op.ts }
        switch op.op {
        case .create:
            node.created = true
            if node.createdStamp.map({ stamp.precedes($0) }) ?? true { node.createdStamp = stamp }
            node.setPlace(parent: op.parent, file: op.file, stamp: stamp)
            for (k, v) in (op.fields ?? [:]).sorted(by: { $0.key < $1.key }) {
                node.set(k, v, stamp: stamp, base: nil)
            }
        case .set:
            if let f = op.field {
                node.set(f, op.value ?? .null, stamp: stamp, base: op.base)
            }
        case .move:
            node.setPlace(parent: op.parent, file: op.file, stamp: stamp)
        }
        state.nodes[op.id] = node
    }
}
