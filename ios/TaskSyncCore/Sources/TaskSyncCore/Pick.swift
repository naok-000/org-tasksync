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
    for (key, cands) in candidates(events) where isConflict(cands) {
        let top = shown(cands)
        out[key.task, default: []].append(
            (key.field, cands.filter { $0.value != top.value }))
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
    for (key, cands) in candidates(events) {
        values[key.task, default: [:]][key.field] = shown(cands).value
        ids[key] = cands.map(\.id)
    }
    return PickedView(values: values, candidateIDs: ids)
}
