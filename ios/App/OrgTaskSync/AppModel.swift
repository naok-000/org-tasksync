import Foundation
import Observation
import TaskSyncCore

/// A short message under the agenda, with an undo when a task left the list.
struct Toast: Identifiable {
    let id = UUID()
    let message: String
    var undo: (() -> Void)?
}

/// What the screens read and call. It holds the app logic of the package
/// (`LocalState`, `TaskEditor`, `SyncEngine`) and the picked state it shows;
/// the screens add no rules of their own.
@Observable
final class AppModel {
    let isDemo: Bool
    let local: LocalState
    let editor: TaskEditor
    private let engine: SyncEngine?

    private(set) var model = TaskModel(events: [])
    /// Tasks with an edit the store has not accepted yet.
    private(set) var unsentCount = 0
    private(set) var lastSync: Date?
    private(set) var today = CivilDate(Date())
    var filter = AgendaFilter()
    var toast: Toast?
    var errorMessage: String?

    var todoKeywords: [String] { editor.todoKeywords }

    var sections: [AgendaSection] { model.agendaSections(today: today, filter: filter) }
    var choices: FilterChoices { model.filterChoices(today: today) }

    /// `demo` starts on a fresh in-memory store of sample tasks. Without it
    /// the app keeps its state in Application Support and has no store yet:
    /// the real one comes with libgit2.
    init(demo: Bool) {
        isDemo = demo
        let directory: URL
        if demo {
            directory = FileManager.default.temporaryDirectory
                .appendingPathComponent("org-tasksync-demo-\(UUID().uuidString)")
        } else {
            directory = URL.applicationSupportDirectory.appendingPathComponent("state")
        }
        local = try! LocalState(directory: directory)
        editor = TaskEditor(local: local)
        engine = demo ? SyncEngine(store: DemoStore(), local: local) : nil
        if demo {
            try? engine?.sync()
            lastSync = Date()
            // One edit the store has not seen, so the sync badge has a count.
            _ = try? editor.capture(title: "牛乳を買う", in: .file("inbox.org"), todo: "TODO")
        }
        reload()
    }

    func reload() {
        today = CivilDate(Date())
        if let m = try? local.model() { model = m }
        unsentCount = Set(((try? local.pending()) ?? []).map(\.task)).count
    }

    /// Runs an edit, shows its error if it fails, and shows the result.
    func edit(_ action: () throws -> Void) {
        do { try action() } catch { errorMessage = "\(error)" }
        reload()
    }

    func show(_ message: String, undo: (() -> Void)? = nil) {
        toast = Toast(message: message, undo: undo)
    }

    func isFinished(_ task: TaskItem) -> Bool {
        task.todo == "DONE" || task.todo == "CANCELLED"
    }

    /// The circle of a row: mark the task done, or open a finished one again.
    func toggleDone(_ task: TaskItem) {
        if isFinished(task) {
            edit { try editor.setTodo(task.id, "TODO") }
            return
        }
        var completion: Completion?
        edit { completion = try editor.complete(task.id, today: today) }
        switch completion {
        case .done?:
            let before = task.todo
            show("「\(task.title)」を完了") { [self] in
                edit { try editor.setTodo(task.id, before) }
            }
        case .repeated(let s, let d)?:
            let next = [s, d].compactMap { $0 }.min { $0.isBefore($1) }
            let when = next.map { "\($0.month)/\($0.day)" } ?? ""
            show("「\(task.title)」を次回 \(when) へ")
        case nil: break
        }
    }

    /// The quick-add bar: an undated task in the inbox.
    func quickAdd(_ title: String) {
        let trimmed = title.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return }
        edit { _ = try editor.capture(title: trimmed, in: .file("inbox.org"), todo: "TODO") }
        show("「\(trimmed)」を追加")
    }

    func archive(_ task: TaskItem) {
        edit { try editor.archive(task.id) }
        show("「\(task.title)」をアーカイブ") { [self] in
            edit { try editor.unarchive(task.id) }
        }
    }

    func sync() async {
        guard let engine else {
            errorMessage = "ストアがまだ設定されていません。"
            return
        }
        do {
            try engine.sync()
            lastSync = Date()
        } catch {
            errorMessage = "\(error)"
        }
        reload()
    }

    /// The files tasks sit in, and the inbox a new task goes to by default.
    var files: [String] {
        var names: Set<String> = ["inbox.org"]
        for t in model.tasks.values { if case .file(let f) = t.parent { names.insert(f) } }
        return names.sorted()
    }

    var activeTasks: [TaskItem] {
        model.tasks.values.filter { !$0.archived }.sorted { ($0.title, $0.id) < ($1.title, $1.id) }
    }
}
