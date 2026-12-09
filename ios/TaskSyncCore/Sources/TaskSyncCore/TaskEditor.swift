import Foundation

public enum EditError: Error, Equatable {
    case unknownTask(TaskID)
    /// A TODO keyword the app was not set up to offer.
    case unknownKeyword(String)
    /// A tag that is empty or has a space or a colon, which org cannot write.
    case invalidTag(String)
    /// The task is the new parent, or lies below it.
    case moveIntoDescendant(task: TaskID, parent: TaskID)
    /// The event is not among the picked events of the field.
    case notACandidate(String)
    /// The task repeats in hours, which marking done does not move.
    case unsupportedRepeater(TaskID)
    /// A title with nothing but spaces in it.
    case blankTitle
    /// A title with a line break, which an org heading cannot hold.
    case lineBreakInTitle
}

/// What marking a task done did.
public enum Completion: Equatable {
    /// The task became DONE.
    case done
    /// The task repeats: its keyword stays, and the stamps with a repeater
    /// moved to these dates.
    case repeated(scheduled: OrgTimestamp?, deadline: OrgTimestamp?)
}

/// Turns the user's actions (VISION goal 5) into events (IOS.md, Edits) and
/// keeps them as pending. Every event for a field lists all of the field's
/// candidates in `replaces`, since the app shows every side of a conflict:
/// the current ones for a single-field setter, and for a saved draft or a
/// chosen conflict value those the user saw. An action that would change
/// nothing makes no event.
public final class TaskEditor {
    public let local: LocalState
    public let device: String
    public let todoKeywords: [String]
    private let now: () -> Date
    private let makeID: () -> String

    public init(
        local: LocalState, device: String = "iphone",
        todoKeywords: [String] = ["TODO", "DONE", "CANCELLED"],
        now: @escaping () -> Date = Date.init,
        makeID: @escaping () -> String = { UUID().uuidString.lowercased() }
    ) {
        self.local = local
        self.device = device
        self.todoKeywords = todoKeywords
        self.now = now
        self.makeID = makeID
    }

    // MARK: Fields

    @discardableResult
    public func setTodo(_ task: TaskID, _ keyword: String?) throws -> [Event] {
        if let k = keyword, !todoKeywords.contains(k) { throw EditError.unknownKeyword(k) }
        return try set(task, .todo(keyword))
    }

    @discardableResult
    public func setScheduled(_ task: TaskID, _ stamp: OrgTimestamp?) throws -> [Event] {
        try set(task, .scheduled(stamp?.text))
    }

    @discardableResult
    public func setDeadline(_ task: TaskID, _ stamp: OrgTimestamp?) throws -> [Event] {
        try set(task, .deadline(stamp?.text))
    }

    @discardableResult
    public func setTitle(_ task: TaskID, _ title: String) throws -> [Event] {
        try checkLines(title)
        return try set(task, .title(title))
    }

    private func checkLines(_ title: String) throws {
        if title.contains(where: \.isNewline) { throw EditError.lineBreakInTitle }
    }

    @discardableResult
    public func setBody(_ task: TaskID, _ body: String) throws -> [Event] {
        try set(task, .body(body))
    }

    @discardableResult
    public func setPriority(_ task: TaskID, _ priority: Priority?) throws -> [Event] {
        try set(task, .priority(priority))
    }

    /// The tags are stored sorted, each once (DESIGN section 3).
    @discardableResult
    public func setTags(_ task: TaskID, _ tags: [String]) throws -> [Event] {
        try set(task, .tags(try normalized(tags)))
    }

    private func normalized(_ tags: [String]) throws -> [String] {
        for t in tags where t.isEmpty || t.contains(where: { $0 == ":" || $0.isWhitespace }) {
            throw EditError.invalidTag(t)
        }
        return sortedTags(tags)
    }

    /// Marks the task done, as Org does. When its SCHEDULED or DEADLINE stamp
    /// has a repeater, each such stamp moves to its next date (see
    /// `OrgTimestamp.nextOccurrence`) and the keyword stays; otherwise the
    /// keyword becomes DONE.
    @discardableResult
    public func complete(_ task: TaskID, today: CivilDate) throws -> Completion {
        let model = try local.model()
        guard let item = model.tasks[task] else { throw EditError.unknownTask(task) }
        let stamps = [item.scheduled, item.deadline]
        let hourly = stamps.contains { $0?.repeater?.unit == .hour }
        let next = stamps.map { $0?.nextOccurrence(after: today) }
        if next[0] == nil && next[1] == nil {
            if hourly { throw EditError.unsupportedRepeater(task) }
            try setTodo(task, "DONE")
            return .done
        }
        _ = try keep(
            [
                next[0].flatMap { make(task, .scheduled($0.text), model) },
                next[1].flatMap { make(task, .deadline($0.text), model) },
            ].compactMap { $0 })
        return .repeated(scheduled: next[0], deadline: next[1])
    }

    // MARK: Tasks

    /// Makes a task: one event for each field, replacing nothing. A `parent`
    /// of `.task` must be a known task.
    @discardableResult
    public func capture(
        title: String, in parent: Parent, body: String = "", todo: String? = nil,
        priority: Priority? = nil, tags: [String] = [], scheduled: OrgTimestamp? = nil,
        deadline: OrgTimestamp? = nil
    ) throws -> TaskID {
        let model = try local.model()
        if case .task(let p) = parent, model.tasks[p] == nil { throw EditError.unknownTask(p) }
        if let k = todo, !todoKeywords.contains(k) { throw EditError.unknownKeyword(k) }
        try checkLines(title)
        let id = TaskID.new()
        let time = EventTime.at(now())
        let values: [FieldValue] = [
            .title(title), .body(body), .todo(todo), .priority(priority),
            .tags(try normalized(tags)), .scheduled(scheduled?.text), .deadline(deadline?.text),
            .parent(parent.value), .archived(false),
        ]
        try local.addPending(
            values.map {
                Event(
                    id: makeID(), task: id.rawValue, value: $0, replaces: [], at: time,
                    device: device)
            })
        return id
    }

    /// Archives the task and each of its descendants (DESIGN section 8).
    @discardableResult
    public func archive(_ task: TaskID) throws -> [Event] {
        let model = try local.model()
        guard model.tasks[task] != nil else { throw EditError.unknownTask(task) }
        return try keep(
            ([task] + model.descendants(of: task)).compactMap {
                make($0, .archived(true), model)
            })
    }

    /// Un-archives the task alone.
    @discardableResult
    public func unarchive(_ task: TaskID) throws -> [Event] {
        try set(task, .archived(false))
    }

    /// Moves the task under another task or to the top level of a file.
    @discardableResult
    public func move(_ task: TaskID, to parent: Parent) throws -> [Event] {
        try checkMove(task, to: parent, try local.model())
        return try set(task, .parent(parent.value))
    }

    private func checkMove(_ task: TaskID, to parent: Parent, _ model: TaskModel) throws {
        guard case .task(let p) = parent else { return }
        guard model.tasks[p] != nil else { throw EditError.unknownTask(p) }
        if p == task || model.descendants(of: task).contains(p) {
            throw EditError.moveIntoDescendant(task: task, parent: p)
        }
    }

    /// Saves a draft in one step. Every change is checked first, and when one
    /// is refused nothing is written. Then each changed field gets one event,
    /// replacing the candidates the user saw, and all of them are kept
    /// together.
    @discardableResult
    public func save(_ draft: TaskDraft) throws -> [Event] {
        let model = try local.model()
        guard model.tasks[draft.task] != nil else { throw EditError.unknownTask(draft.task) }
        let time = EventTime.at(now())
        var events: [Event] = []
        for field in Field.allCases {
            guard let change = draft.changes[field] else { continue }
            let wanted = try checked(change.wanted, of: draft.task, model)
            events.append(
                Event(
                    id: makeID(), task: draft.task.rawValue, value: wanted, replaces: change.seenIDs,
                    at: time, device: device))
        }
        return try keep(events)
    }

    /// The value as it is written, or the reason it cannot be.
    private func checked(_ value: FieldValue, of task: TaskID, _ model: TaskModel) throws -> FieldValue {
        switch value {
        case .title(let t):
            if t.isBlank { throw EditError.blankTitle }
            try checkLines(t)
        case .todo(let k?):
            if !todoKeywords.contains(k) { throw EditError.unknownKeyword(k) }
        case .tags(let tags):
            return .tags(try normalized(tags))
        case .parent(let p):
            if let parent = Parent(value: p) { try checkMove(task, to: parent, model) }
        default: break
        }
        return value
    }

    /// Settles a conflict the user was shown with the value of one of its
    /// candidates, replacing every candidate the conflict had then. A
    /// candidate that arrived after it was shown is not replaced, so it stays
    /// a conflict.
    @discardableResult
    public func resolve(_ task: TaskID, _ conflict: FieldConflict, choosing eventID: String) throws -> [Event] {
        guard try local.model().tasks[task] != nil else { throw EditError.unknownTask(task) }
        guard let chosen = conflict.candidates.first(where: { $0.eventID == eventID }) else {
            throw EditError.notACandidate(eventID)
        }
        return try keep(
            [
                Event(
                    id: makeID(), task: task.rawValue, value: chosen.value,
                    replaces: conflict.candidateIDs, at: EventTime.at(now()), device: device)
            ])
    }

    // MARK: Making events

    private func set(_ task: TaskID, _ value: FieldValue) throws -> [Event] {
        let model = try local.model()
        guard model.tasks[task] != nil else { throw EditError.unknownTask(task) }
        return try keep([make(task, value, model)].compactMap { $0 })
    }

    /// The event setting `value`, or nil when the field already shows it and
    /// has no other candidate.
    private func make(_ task: TaskID, _ value: FieldValue, _ model: TaskModel) -> Event? {
        let current = model.pickedEvents(task, value.field)
        let ids = model.candidateIDs(task, value.field)
        if ids.count == 1, current.first?.value == value { return nil }
        return Event(
            id: makeID(), task: task.rawValue, value: value, replaces: ids,
            at: EventTime.at(now()), device: device)
    }

    private func keep(_ events: [Event]) throws -> [Event] {
        try local.addPending(events)
        return events
    }
}
