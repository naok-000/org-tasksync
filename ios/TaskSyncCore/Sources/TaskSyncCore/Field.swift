/// The org priority letters.
public enum Priority: String, CaseIterable {
    case a = "A", b = "B", c = "C"
}

/// A value of one field, typed by the field's kind (DESIGN section 3).
/// The case says which field it belongs to, so an event cannot hold a
/// value of the wrong kind for its field.
public enum FieldValue: Equatable {
    case title(String)
    case body(String)
    case todo(String?)
    case priority(Priority?)
    case tags([String])
    case scheduled(String?)
    case deadline(String?)
    case parent(String)
    case archived(Bool)

    public var field: Field {
        switch self {
        case .title: return .title
        case .body: return .body
        case .todo: return .todo
        case .priority: return .priority
        case .tags: return .tags
        case .scheduled: return .scheduled
        case .deadline: return .deadline
        case .parent: return .parent
        case .archived: return .archived
        }
    }

    /// The value as DESIGN section 3 writes it in JSON.
    public var json: JSONValue {
        func opt(_ s: String?) -> JSONValue { s.map(JSONValue.string) ?? .null }
        switch self {
        case .title(let s), .body(let s), .parent(let s): return .string(s)
        case .todo(let s), .scheduled(let s), .deadline(let s): return opt(s)
        case .priority(let p): return opt(p?.rawValue)
        case .tags(let t): return .array(t.map(JSONValue.string))
        case .archived(let b): return .bool(b)
        }
    }
}

/// The field registry: one case per synced field, with everything that
/// depends on the field's kind. Code that needs per-field behaviour goes
/// through here instead of switching on names.
public enum Field: String, CaseIterable {
    // The order is the order conflicts list their fields in.
    case title, body, todo, priority, tags, scheduled, deadline, parent, archived

    /// How an empty value of the field is written in JSON.
    public var emptyJSON: JSONValue {
        switch self {
        case .tags: return .array([])
        case .archived: return .bool(false)
        default: return .null
        }
    }

    /// The typed value for `json`, or nil when `json` is not a value of
    /// this field's kind.
    public func value(from json: JSONValue) -> FieldValue? {
        func string() -> String? {
            if case .string(let s) = json { return s }
            return nil
        }
        func stringOrNull() -> String?? {
            switch json {
            case .null: return .some(nil)
            case .string(let s): return .some(s)
            default: return nil
            }
        }
        switch self {
        case .title: return string().map(FieldValue.title)
        case .body: return string().map(FieldValue.body)
        case .parent: return string().map(FieldValue.parent)
        case .todo: return stringOrNull().map(FieldValue.todo)
        case .scheduled: return stringOrNull().map(FieldValue.scheduled)
        case .deadline: return stringOrNull().map(FieldValue.deadline)
        case .priority:
            guard let s = stringOrNull() else { return nil }
            guard let letter = s else { return .priority(nil) }
            return Priority(rawValue: letter).map { .priority($0) }
        case .tags:
            guard case .array(let items) = json else { return nil }
            var tags: [String] = []
            for item in items {
                guard case .string(let s) = item else { return nil }
                tags.append(s)
            }
            return .tags(tags)
        case .archived:
            if case .bool(let b) = json { return .archived(b) }
            return nil
        }
    }
}
