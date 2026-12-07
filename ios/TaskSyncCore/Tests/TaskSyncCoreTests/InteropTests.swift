import Foundation
import XCTest

@testable import TaskSyncCore
@testable import TaskSyncGit

/// Whole devices of the app over one bare repository, with the real
/// `GitStore`.
final class InteropTests: AppTestCase {
    static let allTests = [
        ("testOneDeviceEditsAndAnotherReceives", testOneDeviceEditsAndAnotherReceives),
        ("testOfflineEditsOnTwoDevicesMeetAsAConflictThatResolves", testOfflineEditsOnTwoDevicesMeetAsAConflictThatResolves),
        ("testAppEventsAreInTheCanonicalFormEmacsReads", testAppEventsAreInTheCanonicalFormEmacsReads),
    ]

    var remote: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        remote = root.appendingPathComponent("remote.git")
        try git("init", "--quiet", "--bare", "-b", "main", remote.path)
    }

    @discardableResult
    func git(_ args: String...) throws -> String {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        p.arguments = ["git"] + args
        p.currentDirectoryURL = root
        p.environment = ProcessInfo.processInfo.environment.merging([
            "GIT_CONFIG_GLOBAL": "/dev/null", "GIT_CONFIG_NOSYSTEM": "1",
        ]) { $1 }
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = Pipe()
        try p.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        XCTAssertEqual(p.terminationStatus, 0, "git \(args)")
        return String(decoding: data, as: UTF8.self)
    }

    /// One device: its app storage, its clone, its editor, its engine.
    struct Device {
        let local: LocalState
        let editor: TaskEditor
        let engine: SyncEngine
        func sync() throws { try engine.sync() }
        var model: TaskModel { try! local.model() }
    }

    func device(_ name: String) throws -> Device {
        let local = try makeLocal("app-\(name)")
        let store = try GitStore(
            directory: root.appendingPathComponent("clone-\(name)"), url: remote.absoluteString,
            device: name)
        // IDs are unique across devices, and the clock is the real one: the
        // two devices make edits at times that really differ.
        let editor = TaskEditor(local: local, device: name)
        return Device(local: local, editor: editor, engine: SyncEngine(store: store, local: local))
    }

    func testOneDeviceEditsAndAnotherReceives() throws {
        let phone = try device("iphone")
        let tablet = try device("ipad")
        let id = try phone.editor.capture(
            title: "Buy milk", in: .file("inbox.org"), todo: "TODO",
            scheduled: stamp("<2026-12-07 Mon 09:00>"))
        try phone.editor.setTags(id, ["home"])
        try phone.sync()
        try tablet.sync()
        let received = try XCTUnwrap(tablet.model.tasks[id])
        XCTAssertEqual(received.title, "Buy milk")
        XCTAssertEqual(received.tags, ["home"])
        XCTAssertEqual(received.scheduled?.text, "<2026-12-07 Mon 09:00>")
        XCTAssertEqual(tablet.model.agenda().map(\.task.id), [id])

        try tablet.editor.setTodo(id, "DONE")
        try tablet.editor.archive(id)
        try tablet.sync()
        try phone.sync()
        XCTAssertEqual(phone.model.tasks[id]?.todo, "DONE")
        XCTAssertEqual(phone.model.archived().map(\.id), [id])
        XCTAssertEqual(phone.model.tasks, tablet.model.tasks)
    }

    func testOfflineEditsOnTwoDevicesMeetAsAConflictThatResolves() throws {
        let phone = try device("iphone")
        let tablet = try device("ipad")
        let id = try phone.editor.capture(title: "Buy milk", in: .file("inbox.org"))
        try phone.sync()
        try tablet.sync()
        try phone.editor.setTitle(id, "Buy oat milk")
        try tablet.editor.setTitle(id, "Buy soy milk")
        try phone.sync()
        try tablet.sync()
        try phone.sync()
        XCTAssertEqual(phone.model.conflictList().count, 1)
        XCTAssertEqual(phone.model.tasks, tablet.model.tasks, "same events, same picked values")

        let others = try XCTUnwrap(phone.model.conflictList().first?.fields.first?.candidates)
        let oat = try XCTUnwrap(others.first { $0.value == .title("Buy oat milk") })
        try phone.editor.resolve(id, .title, choosing: oat.eventID)
        try phone.sync()
        try tablet.sync()
        XCTAssertEqual(tablet.model.conflictList(), [])
        XCTAssertEqual(tablet.model.tasks[id]?.title, "Buy oat milk")
        XCTAssertEqual(phone.model.tasks, tablet.model.tasks)
    }

    func testAppEventsAreInTheCanonicalFormEmacsReads() throws {
        let phone = try device("iphone")
        let id = try phone.editor.capture(
            title: "a/b \u{1}é日本 \"q\" \\", in: .file("dir/inbox.org"), body: "line1\nline2\ttab\n",
            todo: "TODO", priority: .a, tags: ["z", "a"],
            scheduled: stamp("<2026-12-07 Mon 09:00 +1w>"))
        try phone.editor.setTitle(id, "tab\u{1F}\u{7F}end")
        let made = try phone.local.pending()
        try phone.sync()

        // What reached the remote is exactly the canonical lines, one file
        // for this device, which Emacs reads and rewrites byte for byte.
        let file = try git("--git-dir", remote.path, "show", "main:iphone.jsonl")
        XCTAssertEqual(file, made.map { $0.line + "\n" }.joined())
        for line in file.split(separator: "\n") {
            XCTAssertEqual(try Event(line: String(line)).line, String(line))
            XCTAssertTrue(line.hasPrefix("{\"id\":\""), String(line))
            XCTAssertFalse(line.contains(", "), "no spaces between members")
        }
        XCTAssertTrue(file.contains(#""value":"a/b \u0001é日本 \"q\" \\""#))
        // Only controls below 0x20 are escaped; DEL is written raw.
        XCTAssertTrue(file.contains("\"value\":\"tab\\u001F\u{7F}end\""))
        XCTAssertTrue(file.contains(#""value":"line1\nline2\ttab\n""#))
        XCTAssertTrue(file.contains(#""field":"tags","value":["a","z"],"replaces":[]"#))
        XCTAssertTrue(file.contains(#""value":"<2026-12-07 Mon 09:00 +1w>""#))
        XCTAssertTrue(file.contains(#""value":"file:dir/inbox.org""#))
        XCTAssertTrue(file.contains(#""field":"priority","value":"A""#))
        XCTAssertTrue(file.contains(#""field":"archived","value":false"#))
        // The edit lists the event it replaced, as Emacs does.
        let title = try XCTUnwrap(made.first { $0.value == .title("tab\u{1F}\u{7F}end") })
        let original = try XCTUnwrap(made.first { $0.field == .title && $0.replaces.isEmpty })
        XCTAssertEqual(title.replaces, [original.id])
        XCTAssertTrue(file.contains("\"replaces\":[\"\(original.id)\"]"))
    }
}
