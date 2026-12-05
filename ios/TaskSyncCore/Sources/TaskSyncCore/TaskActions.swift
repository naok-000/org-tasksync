import Foundation

/// Builds the operations for each user action: create, complete, cancel,
/// archive, move and edits.
public enum TaskActions {
    // MARK: Sanitizing (same rules as the Emacs side)

    /// No line of a body may start a heading, and an `:END:` that closes no drawer
    /// opened in the body gets a leading space too (protocol §3.2).
    public static func sanitizeBody(_ s: String) -> String {
        var inDrawer = false
        return s.replacingOccurrences(of: "\r\n", with: "\n")
            .split(separator: "\n", omittingEmptySubsequences: false).map { line -> String in
                let stars = line.prefix(while: { $0 == "*" })
                if !stars.isEmpty, let next = line.dropFirst(stars.count).first, next == " " || next == "\t" {
                    return " " + String(line)
                }
                if line.hasPrefix(":END:") {
                    if inDrawer { inDrawer = false; return String(line) }
                    return " " + String(line)
                }
                if line.range(of: "^:[A-Za-z0-9_-]+:[ \t]*$", options: .regularExpression) != nil {
                    inDrawer = true
                }
                return String(line)
            }
            .joined(separator: "\n")
            .replacingOccurrences(of: "[ \t\n\r]+$", with: "", options: .regularExpression)
    }

    public static func sanitizeTitle(_ s: String) -> String {
        s.replacingOccurrences(of: "[\r\n]+", with: " ", options: .regularExpression)
            .trimmingCharacters(in: CharacterSet(charactersIn: " \t\n\r"))
    }

    /// Splits user input into valid org tags.
    public static func parseTags(_ s: String) -> [String] {
        var seen = Set<String>()
        // "#" is allowed inside an org tag; only a leading one ("#健康") is dropped.
        return s.split(whereSeparator: { $0 == " " || $0 == "," || $0 == ":" || $0 == "、" || $0 == "　" })
            .map { String($0.drop(while: { $0 == "#" }).filter { $0.isLetter || $0.isNumber || "_@#%".contains($0) }) }
            // org's archive tag hides the heading from the agenda; archiving has its own action
            .filter { !$0.isEmpty && $0 != "ARCHIVE" && seen.insert($0).inserted }
    }

    // MARK: Operations

    /// A new heading, under `parent` (in `state`) or at the top of the inbox file.
    public static func create(title: String, body: String = "", todo: String,
                              scheduled: String? = nil, deadline: String? = nil,
                              tags: [String] = [], priority: String? = nil,
                              parent: TaskNode? = nil, in state: TaskState = TaskState(),
                              id: String = UUID().uuidString.lowercased()) -> OpDraft {
        var d = OpDraft(op: .create, id: id)
        d.parent = parent?.id
        // Only used until the parent is known on the reading side (§3.1).
        d.file = parent.map { state.effectiveFile(of: $0.id) } ?? TaskNode.inboxFile
        d.fields = [
            Field.title.rawValue: .string(sanitizeTitle(title)),
            Field.todo.rawValue: .string(todo),
            Field.priority.rawValue: .optionalString(priority),
            Field.tags.rawValue: .strings(tags),
            Field.scheduled.rawValue: .optionalString(OrgTimestamp.normalize(scheduled)),
            Field.deadline.rawValue: .optionalString(OrgTimestamp.normalize(deadline)),
            Field.body.rawValue: .string(sanitizeBody(body)),
            Field.properties.rawValue: .object([:]),
            Field.archived.rawValue: .bool(false),
        ]
        return d
    }

    /// Mark done.  A repeating task gets its next dates and goes back to a
    /// not-done keyword instead, as `org-auto-repeat-maybe` does.  Not done:
    /// LAST_REPEAT, and an Emacs-wide `org-todo-repeat-to-state`.
    public static func complete(_ node: TaskNode, keywords: Keywords, now: LocalDateTime) -> [OpDraft] {
        if node.isRepeating {
            var drafts: [OpDraft] = []
            if let s = node.scheduledTimestamp, s.repeater != nil {
                drafts.append(.set(node.id, .scheduled, .string(s.repeated(now: now).string)))
            }
            if let d = node.deadlineTimestamp, d.repeater != nil {
                drafts.append(.set(node.id, .deadline, .string(d.repeated(now: now).string)))
            }
            // org drops a scheduled date that does not repeat (a non-repeating
            // deadline stays); see the Emacs test org-drops-one-off-schedule.
            if let s = node.scheduledTimestamp, s.repeater == nil {
                drafts.append(.set(node.id, .scheduled, .null))
            }
            func shifted(_ text: String) -> String {
                var text = text
                for (range, ts) in OrgTimestamp.repeatingActive(in: text).reversed() {
                    text.replaceSubrange(range, with: ts.repeated(now: now).orgString)
                }
                return text
            }
            if shifted(node.title) != node.title {
                drafts.append(.set(node.id, .title, .string(shifted(node.title))))
            }
            if shifted(node.body) != node.body {
                drafts.append(.set(node.id, .body, .string(shifted(node.body)), base: node.bodyKey))
            }
            // org sets the state given by REPEAT_TO_STATE, or else, with the default
            // org-todo-repeat-to-state (nil), the first keyword; the Emacs-wide
            // setting is not in the logs
            let to = node.properties["REPEAT_TO_STATE"].flatMap { keywords.all.contains($0) ? $0 : nil }
                ?? keywords.todoKeyword
            if let to, to != node.todo {
                drafts.append(.set(node.id, .todo, .string(to)))
            }
            return drafts
        }
        guard let kw = keywords.doneKeyword else { return [] }
        return [.set(node.id, .todo, .string(kw))]
    }

    public static func cancel(_ node: TaskNode, keywords: Keywords) -> [OpDraft] {
        guard let kw = keywords.cancelKeyword else { return [] }
        return [.set(node.id, .todo, .string(kw))]
    }

    public static func archive(_ node: TaskNode) -> [OpDraft] {
        [.set(node.id, .archived, .bool(true))]
    }

    /// Dismiss a body that lost a concurrent edit (§5.3).
    public static func resolve(_ conflict: Conflict, of node: TaskNode) -> [OpDraft] {
        [.set(node.id, other: TaskNode.conflictField(conflict.stamp.key), .string(TaskNode.resolved))]
    }

    public static func unarchive(_ node: TaskNode) -> [OpDraft] {
        [.set(node.id, .archived, .bool(false))]
    }

    /// Move the date the task is shown on (scheduled, or else the deadline) by `days`.
    public static func postpone(_ node: TaskNode, days: Int = 1) -> [OpDraft] {
        if var s = node.scheduledTimestamp {
            s.date = s.date.adding(days: days)
            return [.set(node.id, .scheduled, .string(s.string))]
        }
        if var d = node.deadlineTimestamp {
            d.date = d.date.adding(days: days)
            return [.set(node.id, .deadline, .string(d.string))]
        }
        return []
    }

    /// Set a field other than the body, only when it changes.
    public static func set(_ node: TaskNode, _ field: Field, _ value: JSONValue) -> [OpDraft] {
        precondition(field != .body, "use editBody, which needs the body seen when editing started")
        var value = value
        switch field {
        case .title: value = .string(sanitizeTitle(value.stringValue ?? ""))
        case .scheduled, .deadline: value = .optionalString(OrgTimestamp.normalize(value.stringValue))
        default: break
        }
        guard node.json(field) != value else { return [] }
        return [.set(node.id, field, value)]
    }

    /// Replace the body. `seen` is `bodyKey` of the node when the user started
    /// editing: if another device changed the body since, the reducer keeps that
    /// version as a conflict instead of losing it (§5.3).
    public static func editBody(_ node: TaskNode, _ text: String, seen: String?) -> [OpDraft] {
        let value = JSONValue.string(sanitizeBody(text))
        guard node.json(.body) != value else { return [] }
        return [.set(node.id, .body, value, base: seen)]
    }

    /// Move under `parent` (nil: to the top level of the node's file).
    public static func move(_ node: TaskNode, under parent: TaskNode?, in state: TaskState) -> [OpDraft] {
        // The parent link, not the effective parent: a heading that a broken cycle
        // shows at the top level must still be moved there to leave the cycle.
        let link = state.isCreated(node.parent) ? node.parent : nil
        guard link != parent?.id else { return [] }
        var d = OpDraft(op: .move, id: node.id)
        d.parent = parent?.id
        d.file = state.effectiveFile(of: parent?.id ?? node.id)
        return [d]
    }
}
