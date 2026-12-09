/// One task with the values picked for it (DESIGN section 4).
public struct TaskItem: Equatable {
    public let id: TaskID
    public let title: String
    public let body: String
    public let todo: String?
    public let priority: Priority?
    public let tags: [String]
    /// Nil when the field is empty, or holds text that is not an org timestamp.
    public let scheduled: OrgTimestamp?
    public let deadline: OrgTimestamp?
    public let parent: Parent
    public let archived: Bool
    /// Some field of the task has candidates with different values.
    public let hasConflict: Bool
    /// An event of the task is still waiting to be sent to the store.
    public let isUnsent: Bool
}

/// An active task that has a date to show it under.
public struct AgendaItem: Equatable {
    public enum Kind: Equatable { case scheduled, deadline }
    public let task: TaskItem
    /// The earlier of SCHEDULED and DEADLINE, the scheduled one when they are
    /// the same moment.
    public let date: OrgTimestamp
    public let kind: Kind
}

public struct OutlineNode: Equatable {
    public let task: TaskItem
    public let children: [OutlineNode]
}

/// One candidate value of a conflicting field.
public struct ConflictCandidate: Equatable {
    public let eventID: String
    public let value: FieldValue
    public let device: String
    public let at: EventTime
    /// The value the field shows.
    public let isShown: Bool
}

public struct FieldConflict: Equatable {
    public let field: Field
    /// The shown candidate first, then the others with a different value,
    /// newest first.
    public let candidates: [ConflictCandidate]
    /// The IDs of all of the field's candidates, those with the shown value
    /// too: what choosing one replaces.
    public let candidateIDs: [String]
}

public struct TaskConflicts: Equatable {
    public let task: TaskItem
    public let fields: [FieldConflict]
}

/// The tasks of a set of events and the views of them the screens show. A
/// value: built once from events, it changes only when rebuilt.
public struct TaskModel {
    /// Every task that has a title and a parent, archived or not.
    public let tasks: [TaskID: TaskItem]
    private let events: [Event]
    private let picked: [FieldKey: [Event]]
    private let candidateTable: [FieldKey: [Event]]
    private let children: [TaskID: [TaskID]]

    public init(events: [Event], pendingIDs: Set<String> = []) {
        self.events = events
        picked = pick(events)
        candidateTable = candidates(events)
        let conflicting = Set(conflicts(events).keys)
        var unsent = Set<String>()
        for e in events where pendingIDs.contains(e.id) { unsent.insert(e.task) }

        var values: [String: [Field: FieldValue]] = [:]
        for (key, list) in picked { values[key.task, default: [:]][key.field] = list[0].value }

        var tasks: [TaskID: TaskItem] = [:]
        for (raw, v) in values {
            guard let id = TaskID(raw), case .title(let title)? = v[.title],
                case .parent(let parentText)? = v[.parent], let parent = Parent(value: parentText)
            else { continue }
            func stamp(_ f: Field) -> OrgTimestamp? {
                switch v[f] {
                case .scheduled(let s?), .deadline(let s?): return OrgTimestamp(s)
                default: return nil
                }
            }
            var body = "", todo: String?, priority: Priority?, tags: [String] = [], archived = false
            if case .body(let b)? = v[.body] { body = b }
            if case .todo(let t)? = v[.todo] { todo = t }
            if case .priority(let p)? = v[.priority] { priority = p }
            if case .tags(let t)? = v[.tags] { tags = t }
            if case .archived(let a)? = v[.archived] { archived = a }
            tasks[id] = TaskItem(
                id: id, title: title, body: body, todo: todo, priority: priority, tags: tags,
                scheduled: stamp(.scheduled), deadline: stamp(.deadline), parent: parent,
                archived: archived, hasConflict: conflicting.contains(raw),
                isUnsent: unsent.contains(raw))
        }
        self.tasks = tasks

        var children: [TaskID: [TaskID]] = [:]
        for t in tasks.values {
            if case .task(let p) = t.parent { children[p, default: []].append(t.id) }
        }
        self.children = children
    }

    /// The IDs of all candidates of a field: what an edit of it replaces.
    func candidateIDs(_ task: TaskID, _ field: Field) -> [String] {
        (candidateTable[FieldKey(task: task.rawValue, field: field)] ?? []).map(\.id)
    }

    /// The events a field shows or keeps as conflict, shown one first.
    func pickedEvents(_ task: TaskID, _ field: Field) -> [Event] {
        picked[FieldKey(task: task.rawValue, field: field)] ?? []
    }

    /// The tasks below `task` at any depth, archived ones included. Safe on a
    /// loop, which the loop rule removes from well-formed logs.
    public func descendants(of task: TaskID) -> [TaskID] {
        var seen: Set<TaskID> = [task]
        var order: [TaskID] = []
        var queue = [task]
        while !queue.isEmpty {
            for child in (children[queue.removeFirst()] ?? []).sorted() where seen.insert(child).inserted {
                order.append(child)
                queue.append(child)
            }
        }
        return order
    }

    private func titleOrder(_ a: TaskItem, _ b: TaskItem) -> Bool {
        a.title == b.title ? a.id < b.id : bytesLess(a.title, b.title)
    }

    // MARK: Views

    /// Active tasks with a SCHEDULED or DEADLINE date, each with the earlier
    /// of the two, in no particular order: `agendaSections` orders them.
    /// Repeaters and warnings play no part.
    public func agenda() -> [AgendaItem] {
        var items: [AgendaItem] = []
        for t in tasks.values where !t.archived {
            switch (t.scheduled, t.deadline) {
            case (let s?, let d?):
                items.append(
                    d.isBefore(s)
                        ? AgendaItem(task: t, date: d, kind: .deadline)
                        : AgendaItem(task: t, date: s, kind: .scheduled))
            case (let s?, nil): items.append(AgendaItem(task: t, date: s, kind: .scheduled))
            case (nil, let d?): items.append(AgendaItem(task: t, date: d, kind: .deadline))
            case (nil, nil): break
            }
        }
        return items
    }

    /// The forest of active tasks. A task is a root when its parent is a
    /// file, or is not an active task, so no task disappears with its parent.
    /// Roots are ordered by file, then title; children by title.
    public func outline() -> [OutlineNode] {
        let active = tasks.filter { !$0.value.archived }
        var activeChildren: [TaskID: [TaskItem]] = [:]
        var roots: [TaskItem] = []
        for t in active.values {
            if case .task(let p) = t.parent, active[p] != nil {
                activeChildren[p, default: []].append(t)
            } else {
                roots.append(t)
            }
        }
        func fileOf(_ t: TaskItem) -> String {
            if case .file(let f) = t.parent { return f }
            return ""
        }
        let rootOrder: (TaskItem, TaskItem) -> Bool = { a, b in
            fileOf(a) == fileOf(b) ? titleOrder(a, b) : bytesLess(fileOf(a), fileOf(b))
        }
        var visited = Set<TaskID>()
        func node(_ t: TaskItem) -> OutlineNode {
            visited.insert(t.id)
            let kids = (activeChildren[t.id] ?? []).sorted(by: titleOrder)
                .filter { !visited.contains($0.id) }
            return OutlineNode(task: t, children: kids.map(node))
        }
        var forest = roots.sorted(by: rootOrder).map(node)
        // Only a loop that no move can break (a malformed log) is unreachable
        // from the roots; show it from its least ID rather than hide it.
        for t in active.values.sorted(by: { $0.id < $1.id }) where !visited.contains(t.id) {
            forest.append(node(t))
        }
        return forest
    }

    /// Archived tasks by title, for un-archiving.
    public func archived() -> [TaskItem] {
        tasks.values.filter(\.archived).sorted(by: titleOrder)
    }

    /// Tasks with a conflicting field, by title, each with its conflicting
    /// fields in registry order.
    public func conflictList() -> [TaskConflicts] {
        var out: [TaskConflicts] = []
        for (raw, fields) in conflicts(events) {
            guard let id = TaskID(raw), let task = tasks[id] else { continue }
            let list = fields.map { f -> FieldConflict in
                let shown = pickedEvents(id, f.field)[0]
                return FieldConflict(
                    field: f.field,
                    candidates: ([shown] + f.others).map {
                        ConflictCandidate(
                            eventID: $0.id, value: $0.value, device: $0.device, at: $0.at,
                            isShown: $0.id == shown.id)
                    },
                    candidateIDs: candidateIDs(id, f.field))
            }
            out.append(TaskConflicts(task: task, fields: list))
        }
        return out.sorted { titleOrder($0.task, $1.task) }
    }
}
