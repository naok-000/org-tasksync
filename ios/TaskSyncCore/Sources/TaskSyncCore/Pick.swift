/// Picking the value to show (DESIGN section 4). Pure functions over
/// events that parsing has already checked.

/// One field of one task.
public struct FieldKey: Hashable {
    public let task: String
    public let field: Field

    public init(task: String, field: Field) {
        self.task = task
        self.field = field
    }
}

/// UTF-8 byte order, which is what DESIGN says to compare `at` and `id` in.
private func bytesLess(_ a: String, _ b: String) -> Bool {
    a.utf8.lexicographicallyPrecedes(b.utf8)
}

extension Event {
    /// True when `self` is shown in preference to `other`: the later `at`,
    /// or on equal `at` the greater `id`.
    public func isShown(over other: Event) -> Bool {
        at.text == other.at.text ? bytesLess(other.id, id) : bytesLess(other.at.text, at.text)
    }
}

/// The candidates of each field in `events`: the events no event lists in
/// its `replaces`, shown one first. A repeated event counts once, and an ID
/// in `replaces` that matches no event is ignored.
public func candidates(_ events: [Event]) -> [FieldKey: [Event]] {
    var replaced = Set<String>()
    for e in events { replaced.formUnion(e.replaces) }
    var seen = Set<String>()
    var table: [FieldKey: [Event]] = [:]
    for e in events where !replaced.contains(e.id) && seen.insert(e.id).inserted {
        table[FieldKey(task: e.task, field: e.field), default: []].append(e)
    }
    return table.mapValues { $0.sorted { $0.isShown(over: $1) } }
}

private func parentOf(_ e: Event) -> String {
    if case .parent(let p) = e.value { return p }
    return ""
}

/// The tasks on a loop of `parents`, which maps a task to its picked `parent` event.
private func loopTasks(_ parents: [String: Event]) -> [String] {
    var walk: [String: String] = [:]
    var loop: [String] = []
    for start in parents.keys {
        var task = start
        while parents[task] != nil, walk[task] == nil {
            walk[task] = start
            task = parentOf(parents[task]!)
        }
        if parents[task] != nil, walk[task] == start {
            var member = task
            repeat {
                loop.append(member)
                member = parentOf(parents[member]!)
            } while member != task
        }
    }
    return loop
}

/// The shown one of the events `event` replaced that are in `byID`, if any.
private func replacedPick(_ event: Event, _ byID: [String: Event]) -> Event? {
    var found: Event?
    for id in event.replaces {
        if let old = byID[id], old.task == event.task, found == nil || old.isShown(over: found!) {
            found = old
        }
    }
    return found
}

/// The picked `parent` events once loops are broken (DESIGN section 4,
/// "Loops"). Each round sets aside the newest event on a loop that replaces a
/// present `parent` event, and gives its task the shown one of those. An event
/// that replaces nothing present is skipped, so a loop of only such events
/// stays. Rounds are bounded by the number of `parent` events.
private func brokenParents(_ events: [Event], _ cands: [FieldKey: [Event]]) -> [String: Event] {
    var byID: [String: Event] = [:]
    for e in events where e.field == .parent && byID[e.id] == nil { byID[e.id] = e }
    var parents: [String: Event] = [:]
    for (key, list) in cands where key.field == .parent { parents[key.task] = list[0] }
    for _ in 0..<byID.count {
        var best: (event: Event, task: String)?
        for task in loopTasks(parents) {
            let e = parents[task]!
            if (best == nil || e.isShown(over: best!.event)), replacedPick(e, byID) != nil {
                best = (e, task)
            }
        }
        guard let b = best else { break }
        parents[b.task] = replacedPick(b.event, byID)
    }
    return parents
}

/// The events picked from `events` for each field: the one whose value is
/// shown first, then the other candidates, newest first. They are the
/// candidates, except that the loop rule can put first the event a set-aside
/// `parent` event replaced, which is not a candidate.
public func pick(_ events: [Event]) -> [FieldKey: [Event]] {
    var table = candidates(events)
    for (task, top) in brokenParents(events, table) {
        let key = FieldKey(task: task, field: .parent)
        table[key] = [top] + table[key]!.filter { $0.id != top.id }
    }
    return table
}

/// The event to show among `cands`, which must not be empty.
public func shown(_ cands: [Event]) -> Event {
    cands.dropFirst().reduce(cands[0]) { $1.isShown(over: $0) ? $1 : $0 }
}

/// True when the events in `cands` do not all have the same value.
public func isConflict(_ cands: [Event]) -> Bool {
    cands.contains { $0.value != cands[0].value }
}

/// The conflicts in `events`: for each task with a conflicting field, the
/// fields in registry order, each with the candidates that are not shown and
/// whose value differs from the shown one, newest first.
public func conflicts(_ events: [Event]) -> [String: [(field: Field, others: [Event])]] {
    var out: [String: [(field: Field, others: [Event])]] = [:]
    for (key, cands) in pick(events) where isConflict(cands) {
        out[key.task, default: []].append(
            (key.field, cands.dropFirst().filter { $0.value != cands[0].value }))
    }
    return out.mapValues { items in
        items.sorted {
            Field.allCases.firstIndex(of: $0.field)! < Field.allCases.firstIndex(of: $1.field)!
        }
    }
}

/// What to show, and what an edit of it replaces.
public struct PickedView {
    /// The shown value of each field of each task.
    public let values: [String: [Field: FieldValue]]
    /// The IDs of all candidates of a field: what an edit of it replaces.
    public let candidateIDs: [FieldKey: [String]]
}

public func pickedView(_ events: [Event]) -> PickedView {
    var values: [String: [Field: FieldValue]] = [:]
    var ids: [FieldKey: [String]] = [:]
    let candidateList = candidates(events)
    for (key, cands) in pick(events) {
        values[key.task, default: [:]][key.field] = cands[0].value
        ids[key] = candidateList[key]!.map(\.id)
    }
    return PickedView(values: values, candidateIDs: ids)
}
