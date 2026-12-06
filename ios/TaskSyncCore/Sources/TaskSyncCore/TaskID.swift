import Foundation

/// UTF-8 byte order, the order DESIGN compares IDs in.
func bytesLess(_ a: String, _ b: String) -> Bool {
    a.utf8.lexicographicallyPrecedes(b.utf8)
}

/// A task's ID. It is never empty and never starts with `file:`, so it
/// cannot be mistaken for a top-level `parent` value.
public struct TaskID: Hashable, Comparable, CustomStringConvertible {
    public let rawValue: String

    public init?(_ rawValue: String) {
        guard !rawValue.isEmpty, !rawValue.hasPrefix("file:") else { return nil }
        self.rawValue = rawValue
    }

    /// A new random ID, the lower-case UUID form Emacs writes.
    public static func new() -> TaskID { TaskID(UUID().uuidString.lowercased())! }

    public var description: String { rawValue }

    public static func < (a: TaskID, b: TaskID) -> Bool { bytesLess(a.rawValue, b.rawValue) }
}

/// Where a task sits: the top level of a synced file, or under a task.
public enum Parent: Hashable {
    /// `path` is relative to `org-directory`.
    case file(String)
    case task(TaskID)

    /// Reads a `parent` field value (DESIGN section 3).
    public init?(value: String) {
        if value.hasPrefix("file:") {
            let path = String(value.dropFirst(5))
            guard !path.isEmpty else { return nil }
            self = .file(path)
        } else if let id = TaskID(value) {
            self = .task(id)
        } else {
            return nil
        }
    }

    /// The value of the `parent` field.
    public var value: String {
        switch self {
        case .file(let path): return "file:" + path
        case .task(let id): return id.rawValue
        }
    }
}
