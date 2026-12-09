import Foundation
import Observation
import TaskSyncCore
import UIKit

/// A short message under the agenda, with an undo when a task left the list.
struct Toast: Identifiable {
    let id = UUID()
    let message: String
    var undo: (() -> Void)?
}

/// What the screens read and call. It holds the app logic of the package
/// (`LocalState`, `TaskEditor`, `SyncEngine`) and the picked state it shows;
/// the screens add no rules of their own.
@MainActor
@Observable
final class AppModel {
    let isDemo: Bool
    let local: LocalState
    private(set) var settings: StoreSettings
    private let store: StoreSync
    @ObservationIgnored private var autoSync: Task<Void, Never>?
    @ObservationIgnored private var backgroundTask = UIBackgroundTaskIdentifier.invalid

    private(set) var model = TaskModel(events: [])
    /// Tasks with an edit the store has not accepted yet.
    private(set) var unsentCount = 0
    private(set) var status: SyncStatus = .notConfigured
    /// When a sync last worked, kept across launches (`lastSync`).
    private(set) var lastSuccess: Date?
    private(set) var today = CivilDate(Date())
    var filter = AgendaFilter()
    var toast: Toast?
    var errorMessage: String?

    /// Edits carry the device of the setup the next sync uses, even when a
    /// settings change lands between two edits.
    var editor: TaskEditor { TaskEditor(local: local, device: store.setup.settings.device) }
    var todoKeywords: [String] { editor.todoKeywords }

    var sections: [AgendaSection] { model.agendaSections(today: today, filter: filter) }
    var choices: FilterChoices { model.filterChoices(today: today) }

    /// `demo` starts on a fresh in-memory store of sample tasks. Without it
    /// the app keeps its state in Application Support and syncs with the git
    /// store of its settings.
    init(demo: Bool) {
        isDemo = demo
        let defaults = UserDefaults.standard
        // Every demo launch starts with the later region closed.
        if demo { defaults.removeObject(forKey: "agendaLaterExpanded") }
        var stored = StoreSettings(
            url: defaults.string(forKey: "storeURL") ?? "",
            device: defaults.string(forKey: "deviceName") ?? StoreSettings.defaultDevice,
            user: defaults.string(forKey: "storeUser") ?? "")
        // UI tests: a bare repository in the app's cache that every launch of
        // the test shares, and a state folder of the launch's own.
        if let id = defaults.string(forKey: "testRemote") {
            let remote = URL.cachesDirectory.appendingPathComponent("test-remotes/\(id).git")
            if !FileManager.default.fileExists(atPath: remote.path) {
                try? GitStore.createBareRepository(at: remote)
            }
            stored.url = remote.absoluteString
        }
        settings = stored

        let directory: URL
        if demo {
            directory = FileManager.default.temporaryDirectory
                .appendingPathComponent("org-tasksync-demo-\(UUID().uuidString)")
        } else {
            let name = defaults.string(forKey: "stateName").map { "state-\($0)" } ?? "state"
            directory = URL.applicationSupportDirectory.appendingPathComponent(name)
        }
        let local = try! LocalState(directory: directory)
        self.local = local
        if demo {
            let demoStore = DemoStore()
            try? SyncEngine(store: demoStore, local: local).sync()
            // The demo writes as the default device, whatever Settings holds.
            store = StoreSync(local: local, setup: .init(settings: StoreSettings())) { _ in demoStore }
            status = .synced
            lastSuccess = Date()
            // One edit the store has not seen, so the sync badge has a count.
            _ = try? editor.capture(title: "牛乳を買う", in: .file("inbox.org"), todo: "TODO")
        } else {
            store = StoreSync(local: local, setup: .init(settings: stored, saved: Keychain.token(for:))) { setup in
                let s = setup.settings
                guard s.isConfigured else { throw NotConfigured() }
                let directory = URL.cachesDirectory
                    .appendingPathComponent("org-tasksync").appendingPathComponent(s.cloneFolder)
                let credentials = s.isHTTPS ? setup.token.map { Credentials(user: s.user, token: $0) } : nil
                return try GitStore(directory: directory, url: s.url, device: s.device, credentials: credentials)
            }
            // The app syncs as soon as it is active.
            status = stored.isConfigured ? .syncing : .notConfigured
            lastSuccess = defaults.object(forKey: "lastSync") as? Date
        }
        store.willSync = { [weak self] in self?.status = .syncing }
        store.didSync = { [weak self] in self?.finished($0) }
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
        scheduleSync()
    }

    /// Saves a draft of the task detail; false when it was refused, with the
    /// reason shown.
    func save(_ draft: TaskDraft) -> Bool {
        var saved = false
        edit {
            try editor.save(draft)
            saved = true
        }
        return saved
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

    /// Whether syncs run without being asked: never in the demo, and not
    /// under `-noAutoSync`, which lets a UI test keep an edit unsent.
    private var syncsByItself: Bool { !isDemo && !UserDefaults.standard.bool(forKey: "noAutoSync") }

    /// Syncs 3 seconds after the last edit; each edit restarts the wait, like
    /// `org-tasksync-auto-sync-delay`. `-autoSyncSeconds N` changes the wait,
    /// for a UI test that leaves the app before it ends.
    func scheduleSync() {
        guard syncsByItself else { return }
        let seconds = UserDefaults.standard.double(forKey: "autoSyncSeconds")
        autoSync?.cancel()
        autoSync = Task {
            try? await Task.sleep(for: .seconds(seconds > 0 ? seconds : 3))
            guard !Task.isCancelled else { return }
            await self.sync(quiet: true)
        }
    }

    /// The app is going to the background: a suspended app runs no timer, so
    /// unsent edits go now instead of after the wait, in background time
    /// asked of the system.
    func syncBeforeSuspending() {
        guard syncsByItself, unsentCount > 0 else { return }
        autoSync?.cancel()
        endBackgroundTask()
        let id = UIApplication.shared.beginBackgroundTask(withName: "sync") { [weak self] in
            self?.endBackgroundTask()
        }
        backgroundTask = id
        Task {
            await sync(quiet: true)
            if backgroundTask == id { endBackgroundTask() }
        }
    }

    private func endBackgroundTask() {
        guard backgroundTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(backgroundTask)
        backgroundTask = .invalid
    }

    /// Exchanges edits with the store, one sync at a time; asked during a
    /// sync, this waits for the one after it. A `quiet` sync, one the user did
    /// not ask for, sets the status only, so being offline raises no alert.
    func sync(quiet: Bool = false) async {
        do {
            try await store.request().value
        } catch {
            if !quiet { errorMessage = Self.message(for: error) }
        }
    }

    private struct NotConfigured: Error {}

    private func finished(_ error: Error?) {
        if let error {
            status = error is NotConfigured ? .notConfigured : .failed(Self.message(for: error))
        } else {
            status = .synced
            lastSuccess = Date()
            if !isDemo { UserDefaults.standard.set(lastSuccess, forKey: "lastSync") }
        }
        reload()
    }

    private static func message(for error: Error) -> String {
        switch error {
        case is NotConfigured:
            return "ストアがまだ設定されていません。"
        case let e as StoreRewritten:
            return "ストアの履歴から内容が失われています（\(e.file)）。他の端末で履歴を書き換えていないか確認してください。"
        case let e as GitError where e.isAuthentication:
            return "認証に失敗しました。設定のユーザー名とアクセストークンを確認してください。"
        default:
            return "\(error)"
        }
    }

    /// Saves new store settings and, if given, a new token, then syncs once
    /// with both. Refused (`StoreSettings.Invalid`) for settings the store
    /// cannot take, and (`Keychain.Failure`) when the token cannot be kept.
    /// A token is saved for the URL's HTTPS host; with no new token, the URL
    /// gets the token saved for its host, if any, and a token saved for
    /// another host stays where it is. It waits for the sync under way,
    /// since it belongs to the old settings. Unsent edits stay pending and go
    /// to the new store. Another store empties the cache and forgets the last
    /// sync time, so neither shows as the new store's.
    func save(_ new: StoreSettings, token: String) async throws {
        try new.validate()
        let typed = token.isEmpty ? nil : token
        let setup = store.setup.changed(to: new, typedToken: typed, saved: Keychain.token(for:))
        if let typed, let host = new.httpsHost {
            try Keychain.setToken(typed, for: host)
        }
        let old = settings
        try await store.change(to: setup)
        settings = new
        let defaults = UserDefaults.standard
        if new.url != old.url {
            lastSuccess = nil
            defaults.removeObject(forKey: "lastSync")
        }
        defaults.set(new.url, forKey: "storeURL")
        defaults.set(new.device, forKey: "deviceName")
        defaults.set(new.user, forKey: "storeUser")
        reload()
    }

    /// Whether a token is saved for the HTTPS host of these settings.
    func hasToken(for settings: StoreSettings) -> Bool {
        settings.httpsHost.flatMap(Keychain.token(for:)) != nil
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
