import Foundation

/// A body that lost a concurrent edit (§5.3).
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
    public var conflicts: [Conflict] = []
    /// Fields without a property of their own: `keywords`, `conflict:<key>` and fields
    /// this version does not know (kept for forward compatibility).
    public var extra: [String: JSONValue] = [:]
    /// The first create (orders siblings).
    public var createdStamp: Stamp?

    public init(id: String) { self.id = id }

    public var scheduledTimestamp: OrgTimestamp? { scheduled.flatMap { OrgTimestamp($0) } }
    public var deadlineTimestamp: OrgTimestamp? { deadline.flatMap { OrgTimestamp($0) } }
    /// org repeats an entry when its planning dates, or the active timestamps
    /// in its title or body, have a repeater.
    public var isRepeating: Bool {
        scheduledTimestamp?.repeater != nil || deadlineTimestamp?.repeater != nil
            || !OrgTimestamp.repeatingActive(in: title).isEmpty
            || !OrgTimestamp.repeatingActive(in: body).isEmpty
    }

    /// Conflicts no device has dealt with yet (§5.3).
    public var openConflicts: [Conflict] {
        conflicts.filter { extra[TaskNode.conflictField($0.stamp.key)] != .string(TaskNode.resolved) }
    }

    /// Field recording that the conflict with `key` was dealt with.
    static let conflictPrefix = "conflict:"
    /// Value of a conflict field once the conflict is dealt with (§5.3).
    public static let resolved = "resolved"
    public static func conflictField(_ key: String) -> String { conflictPrefix + key }
    public static func isConflictField(_ field: String) -> Bool { field.hasPrefix(conflictPrefix) }

    /// Key of the op that set the body: what an edit of the body uses as `base`.
    public var bodyKey: String? { stamps[Field.body.rawValue]?.key }

    /// The value of a field in JSON form (as written to the log).
    public func json(_ field: String) -> JSONValue {
        guard let f = Field(rawValue: field) else { return extra[field] ?? .null }
        return json(f)
    }

    public func json(_ field: Field) -> JSONValue {
        switch field {
        case .title: return .string(title)
        case .todo: return .optionalString(todo)
        case .priority: return .optionalString(priority)
        case .tags: return .strings(tags)
        case .scheduled: return .optionalString(scheduled)
        case .deadline: return .optionalString(deadline)
        case .body: return .string(body)
        case .properties: return .object(properties.mapValues { .string($0) })
        case .archived: return .bool(archived)
        }
    }

    /// Set a field as done by the op with `stamp`. With `fillOnly`, only a field that
    /// no op has set yet is set (a second create, §5).
    mutating func set(_ field: String, _ value: JSONValue, stamp: Stamp, base: String?,
                      fillOnly: Bool = false) {
        if fillOnly && stamps[field] != nil { return }
        switch Field(rawValue: field) {
        case .title?: title = value.stringValue ?? ""
        case .todo?: todo = value.stringValue.flatMap { $0.isEmpty ? nil : $0 }
        case .priority?: priority = value.stringValue.flatMap { $0.isEmpty ? nil : $0 }
        case .tags?: tags = (value.arrayValue ?? []).compactMap { $0.stringValue }
        case .scheduled?: scheduled = OrgTimestamp.normalize(value.stringValue)
        case .deadline?: deadline = OrgTimestamp.normalize(value.stringValue)
        case .body?:
            let new = value.stringValue ?? ""
            if let current = stamps[field], !body.isEmpty, body != new, base != current.key {
                conflicts.append(Conflict(value: body, stamp: current))
            }
            body = new
        case .properties?: properties = (value.objectValue ?? [:]).compactMapValues(\.stringValue)
        case .archived?: archived = value.boolValue ?? false
        case nil: extra[field] = value
        }
        stamps[field] = stamp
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

    /// nil when the Emacs configurations share no done keyword: any keyword
    /// written then would be read as part of the title by some Emacs.
    public var doneKeyword: String? { done.first }
    /// The done keyword that means cancelled, if Emacs has one: writing a plain done
    /// keyword instead would make cancelling look like completing.
    public var cancelKeyword: String? {
        done.first { $0 == "CANCELLED" || $0 == "CANCELED" }
    }
    /// nil when the Emacs configurations share no not-done keyword.
    public var todoKeyword: String? { active.first }
}

/// The result of merging all logs.
public struct TaskState: Sendable {
    public static let configPrefix = "#config/"
    /// Settings older than this, relative to the newest op, are not used (§3.3).
    /// Emacs writes its keywords again after 30 days, which must stay below this.
    static let configLifetime: Int64 = 60 * 24 * 3600 * 1000

    public var nodes: [String: TaskNode] = [:]
    /// Largest operation timestamp seen.
    public var maxTs: String?
    /// Ops dropped because another op had the same (dev, seq) (§3).
    public var duplicateKeyOps = 0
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
            // Creation order, as Emacs inserts new headings (protocol §5 order, then id)
            .sorted {
                let a = $0.createdStamp, b = $1.createdStamp
                return (a?.ts ?? "", a?.dev ?? "", a?.seq ?? 0, $0.id) < (b?.ts ?? "", b?.dev ?? "", b?.seq ?? 0, $1.id)
            }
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
    /// Merge operations from all devices (any order, duplicates allowed).
    public static func reduce<S: Sequence>(_ ops: S) -> TaskState where S.Element == Op {
        // Identical copies count once; different ops under one key are a writer's
        // bug, and both are dropped so that every device agrees (§3).
        var byKey: [String: Op?] = [:]
        for op in ops {
            switch byKey[op.key] {
            case .none: byKey[op.key] = op
            case .some(let prev?) where !prev.sameContent(as: op): byKey[op.key] = .some(nil)
            default: break
            }
        }
        var state = TaskState()
        state.duplicateKeyOps = byKey.values.filter { $0 == nil }.count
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
            // A later create only fills fields still unset (§5): a device that started
            // from an old copy of the org files must not override newer values with it.
            let again = node.created
            if !again {
                node.created = true
                node.parent = op.parent
                node.file = op.file
                node.createdStamp = stamp
            }
            for (k, v) in (op.fields ?? [:]).sorted(by: { $0.key < $1.key }) {
                node.set(k, v, stamp: stamp, base: nil, fillOnly: again)
            }
        case .set:
            if let f = op.field {
                node.set(f, op.value ?? .null, stamp: stamp, base: op.base)
            }
        case .move:
            node.parent = op.parent
            node.file = op.file
        }
        state.nodes[op.id] = node
    }
}
