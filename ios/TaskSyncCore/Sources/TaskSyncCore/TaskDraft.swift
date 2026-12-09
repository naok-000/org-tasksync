/// The changes the user has made to one task on the detail screen, kept until
/// they save (`TaskEditor.save`) or throw them away. Only the fields the user
/// changed are in it.
///
/// For each changed field it keeps the value the user wants and what the user
/// saw when they first changed it: the value shown and the IDs of the field's
/// candidates. Saving replaces those IDs, not the candidates of the moment of
/// saving, so a value that arrived meanwhile and was never shown to the user
/// is not overwritten but becomes a conflict.
///
/// A field set to the value the user saw is not a change: it is removed, so
/// the field follows the model again, and a later edit is made against the
/// value then shown.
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
    /// The tags as last typed, which a tag list cannot hold: a space after the
    /// last tag, before the next is typed, would be lost.
    private var typedTags: String?

    public init(task: TaskID) { self.task = task }

    // MARK: Changing

    public mutating func setTitle(_ title: String, in model: TaskModel) { record(.title(title), model) }
    public mutating func setBody(_ body: String, in model: TaskModel) { record(.body(body), model) }
    public mutating func setTodo(_ keyword: String?, in model: TaskModel) { record(.todo(keyword), model) }
    public mutating func setPriority(_ priority: Priority?, in model: TaskModel) {
        record(.priority(priority), model)
    }
    public mutating func setTags(_ tags: [String], in model: TaskModel) { record(.tags(tags), model) }
    /// Sets the tags from text, as typed in a tags field.
    public mutating func setTags(typed text: String, in model: TaskModel) {
        typedTags = text
        setTags(splitTags(text), in: model)
    }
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
    mutating func drop(_ field: Field) { changes[field] = nil }

    /// Settles a conflict the screen showed with `editor` and, once that is
    /// kept, forgets the change of its field. When it is refused, the change
    /// stays.
    public mutating func resolve(
        _ conflict: FieldConflict, choosing eventID: String, with editor: TaskEditor
    ) throws {
        try editor.resolve(task, conflict, choosing: eventID)
        drop(conflict.field)
    }

    private mutating func record(_ value: FieldValue, _ model: TaskModel) {
        var change =
            changes[value.field]
            ?? Change(
                wanted: value, seen: model.pickedEvents(task, value.field).first?.value,
                seenIDs: model.candidateIDs(task, value.field))
        change.wanted = value
        changes[value.field] = isSame(value, change.seen) ? nil : change
    }

    /// True when `a` writes the value `b` holds; tags compare as stored.
    private func isSame(_ a: FieldValue, _ b: FieldValue?) -> Bool {
        if case .tags(let x) = a, case .tags(let y)? = b { return sortedTags(x) == sortedTags(y) }
        return a == b
    }

    // MARK: Showing

    /// True when saving would write something: some field wants a value other
    /// than the one the user saw.
    public var hasChanges: Bool { !changes.isEmpty }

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

    /// The text of the tags field for `shown`, the item as `applied` makes
    /// it: the text last typed while it still holds the tags shown, else the
    /// tags shown.
    public func tagsText(showing shown: TaskItem) -> String {
        if let text = typedTags, sortedTags(splitTags(text)) == sortedTags(shown.tags) { return text }
        return shown.tags.joined(separator: " ")
    }
}

/// The tags in text typed by the user, split at spaces and commas.
public func splitTags(_ text: String) -> [String] {
    text.split(whereSeparator: { $0 == " " || $0 == "," || $0 == "\u{3000}" }).map(String.init)
}

/// Tags as stored: sorted, each once (DESIGN section 3).
func sortedTags(_ tags: [String]) -> [String] {
    Array(Set(tags)).sorted { bytesLess($0, $1) }
}

extension String {
    var isBlank: Bool { allSatisfy { $0.isWhitespace } }
}
