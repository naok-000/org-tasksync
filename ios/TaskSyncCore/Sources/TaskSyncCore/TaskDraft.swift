/// The changes the user has made to one task on the detail screen, kept until
/// they save (`TaskEditor.save`) or throw them away. Only the fields the user
/// changed are in it.
///
/// For each changed field it keeps the value the user wants and what the user
/// saw when they first changed it: the value shown and the IDs of the field's
/// candidates. Saving replaces those IDs, not the candidates of the moment of
/// saving, so a value that arrived meanwhile and was never shown to the user
/// is not overwritten but becomes a conflict.
public struct TaskDraft: Equatable {
    public let task: TaskID

    struct Change: Equatable {
        var wanted: FieldValue
        /// The shown value when the field was first changed; nil when the
        /// task had no event for the field.
        let seen: FieldValue?
        let seenIDs: [String]
    }

    private(set) var changes: [Field: Change] = [:]

    public init(task: TaskID) { self.task = task }

    // MARK: Changing

    public mutating func setTitle(_ title: String, in model: TaskModel) { record(.title(title), model) }
    public mutating func setBody(_ body: String, in model: TaskModel) { record(.body(body), model) }
    public mutating func setTodo(_ keyword: String?, in model: TaskModel) { record(.todo(keyword), model) }
    public mutating func setPriority(_ priority: Priority?, in model: TaskModel) {
        record(.priority(priority), model)
    }
    public mutating func setTags(_ tags: [String], in model: TaskModel) { record(.tags(tags), model) }
    public mutating func setScheduled(_ stamp: OrgTimestamp?, in model: TaskModel) {
        record(.scheduled(stamp?.text), model)
    }
    public mutating func setDeadline(_ stamp: OrgTimestamp?, in model: TaskModel) {
        record(.deadline(stamp?.text), model)
    }
    public mutating func setParent(_ parent: Parent, in model: TaskModel) {
        record(.parent(parent.value), model)
    }

    /// Forgets the change of a field, for a field the user settled in some
    /// other way (choosing a side of its conflict).
    public mutating func drop(_ field: Field) { changes[field] = nil }

    private mutating func record(_ value: FieldValue, _ model: TaskModel) {
        if var change = changes[value.field] {
            change.wanted = value
            changes[value.field] = change
        } else {
            changes[value.field] = Change(
                wanted: value, seen: model.pickedEvents(task, value.field).first?.value,
                seenIDs: model.candidateIDs(task, value.field))
        }
    }

    // MARK: Showing

    /// True when saving would write something: some field wants a value other
    /// than the one the user saw. A field changed and changed back does not
    /// count.
    public var hasChanges: Bool { changes.values.contains { $0.seen != $0.wanted } }

    /// True when the title is changed to one with nothing but spaces in it.
    public var hasBlankTitle: Bool {
        if case .title(let t)? = changes[.title]?.wanted { return t.isBlank }
        return false
    }

    /// `item` with the draft's value for each changed field, so the fields the
    /// user did not touch keep following the model.
    public func applied(to item: TaskItem) -> TaskItem {
        func stamp(_ s: String?) -> OrgTimestamp? { s.flatMap(OrgTimestamp.init) }
        var title = item.title, body = item.body, todo = item.todo, priority = item.priority
        var tags = item.tags, scheduled = item.scheduled, deadline = item.deadline
        var parent = item.parent
        for change in changes.values {
            switch change.wanted {
            case .title(let v): title = v
            case .body(let v): body = v
            case .todo(let v): todo = v
            case .priority(let v): priority = v
            case .tags(let v): tags = v
            case .scheduled(let v): scheduled = stamp(v)
            case .deadline(let v): deadline = stamp(v)
            case .parent(let v): parent = Parent(value: v) ?? parent
            case .archived: break
            }
        }
        return TaskItem(
            id: item.id, title: title, body: body, todo: todo, priority: priority, tags: tags,
            scheduled: scheduled, deadline: deadline, parent: parent, archived: item.archived,
            hasConflict: item.hasConflict, isUnsent: item.isUnsent)
    }
}

extension String {
    var isBlank: Bool { allSatisfy { $0.isWhitespace } }
}
