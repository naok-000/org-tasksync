import Foundation
import Observation
import TaskSyncCore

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
    private(set) var unsentCount = 0
    private(set) var lastSync: Date?
    var errorMessage: String?

    var todoKeywords: [String] { editor.todoKeywords }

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
        if demo { try? engine?.sync(); lastSync = Date() }
        reload()
    }

    func reload() {
        if let m = try? local.model() { model = m }
        unsentCount = (try? local.pending().count) ?? 0
    }

    /// Runs an edit, shows its error if it fails, and shows the result.
    func edit(_ action: () throws -> Void) {
        do { try action() } catch { errorMessage = "\(error)" }
        reload()
    }

    func sync() async {
        guard let engine else {
            errorMessage = "No store is set up yet."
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
}
