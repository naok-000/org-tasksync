import Foundation
import XCTest

@testable import TaskSyncCore

struct TestError: Error, Equatable {}

/// A `Store` in memory, for tests that do not need git. It can be told to fail.
final class InMemoryStore: Store {
    private(set) var events: [Event] = []
    private var history: [[Event]] = [[]]
    /// Every `add` that reached the store, in order.
    private(set) var addCalls: [[Event]] = []
    var failAdd: Error?
    var failList: Error?

    var version: String { "v\(history.count - 1)" }

    func list() throws -> (events: [Event], version: String) {
        if let e = failList { throw e }
        return (events, version)
    }

    func add(_ new: [Event]) throws -> String {
        addCalls.append(new)
        if let e = failAdd { throw e }
        var seen = Set(events.map(\.id))
        let fresh = new.filter { seen.insert($0.id).inserted }
        if !fresh.isEmpty {
            events += fresh
            history.append(events)
        }
        return version
    }

    func at(_ version: String) throws -> [Event] {
        guard version.hasPrefix("v"), let n = Int(version.dropFirst()), n < history.count else {
            throw TestError()
        }
        return history[n]
    }
}

/// A test case with a directory of its own, removed afterwards.
class AppTestCase: XCTestCase {
    var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("org-tasksync-app-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: root)
    }

    func makeLocal(_ name: String = "local") throws -> LocalState {
        try LocalState(directory: root.appendingPathComponent(name))
    }

    /// An editor with IDs `e1`, `e2`, ... and a clock that moves one second a
    /// call from 2026-12-06 00:00:00 UTC.
    func makeEditor(
        _ local: LocalState, device: String = "iphone", keywords: [String] = ["TODO", "DONE", "CANCELLED"]
    ) -> TaskEditor {
        var ids = 0
        var seconds = 0.0
        return TaskEditor(
            local: local, device: device, todoKeywords: keywords,
            now: {
                seconds += 1
                return Date(timeIntervalSince1970: 1_796_515_200 + seconds)
            },
            makeID: {
                ids += 1
                return "e\(ids)"
            })
    }
}

/// An event written by hand, with `at` as a time of day on 2026-12-06.
func ev(
    _ id: String, _ task: String, _ value: FieldValue, _ at: String = "10:00:00",
    replaces: [String] = [], device: String = "mac"
) -> Event {
    Event(
        id: id, task: task, value: value, replaces: replaces,
        at: EventTime("2026-12-06T\(at).000Z")!, device: device)
}

/// All nine fields of a task, as a capture makes them, with IDs `<task>-<field>`.
func seed(
    _ task: String, _ title: String, parent: String = "file:a.org", todo: String? = "TODO",
    scheduled: String? = nil, deadline: String? = nil, archived: Bool = false,
    at: String = "09:00:00"
) -> [Event] {
    let values: [FieldValue] = [
        .title(title), .body(""), .todo(todo), .priority(nil), .tags([]),
        .scheduled(scheduled), .deadline(deadline), .parent(parent), .archived(archived),
    ]
    return values.map { ev("\(task)-\($0.field.rawValue)", task, $0, at) }
}

func tid(_ s: String) -> TaskID { TaskID(s)! }

/// The conflict of a field of a task, as the detail screen shows it.
func shownConflict(_ model: TaskModel, _ task: TaskID, _ field: Field) throws -> FieldConflict {
    try XCTUnwrap(
        model.conflictList().first { $0.task.id == task }?.fields.first { $0.field == field })
}
func stamp(_ s: String) -> OrgTimestamp { OrgTimestamp(s)! }
