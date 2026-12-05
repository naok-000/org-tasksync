import Foundation
import Network
import Observation
import TaskSyncCore

enum SyncPhase: Equatable {
    case notConfigured
    case synced
    case syncing
    case offline
    case error(String)

    var title: String {
        switch self {
        case .notConfigured: return "未設定"
        case .synced: return "同期済み"
        case .syncing: return "同期中"
        case .offline: return "オフライン"
        case .error: return "エラー"
        }
    }

    var systemImage: String {
        switch self {
        case .notConfigured: return "exclamationmark.arrow.triangle.2.circlepath"
        case .synced: return "checkmark.circle"
        case .syncing: return "arrow.triangle.2.circlepath"
        case .offline: return "wifi.slash"
        case .error: return "exclamationmark.triangle"
        }
    }
}

@MainActor
@Observable
final class AppModel {
    private(set) var state = TaskState()
    private(set) var pending: [Op] = []
    private(set) var writers: [TaskStore.WriterInfo] = []
    private(set) var lastSync: Date?
    private(set) var phase: SyncPhase = .notConfigured
    /// Why the last user action was not recorded, until the user dismisses it.
    /// Kept apart from `phase`, which every sync rewrites.
    var actionError: String?
    private(set) var isOnline = true
    private(set) var settings: SyncSettings
    private(set) var canRenameDevice = true

    @ObservationIgnored let store: TaskStore
    @ObservationIgnored private let monitor = NWPathMonitor()
    @ObservationIgnored private var pendingSync: Task<Void, Never>?

    static let tokenAccount = "github-token"
    static let keyAccount = "encryption-key"

    init(directory: URL? = AppModel.defaultDirectory) {
        let settings = Demo.isEnabled ? SyncSettings() : SyncSettings.load()
        self.settings = settings
        store = TaskStore(directory: Demo.isEnabled ? nil : directory, device: settings.deviceName)
        if Demo.isEnabled { Demo.populate(store) }
        if store.device != settings.deviceName {
            // The store already belongs to a device name; it wins.
            self.settings.deviceName = store.device
            if !Demo.isEnabled { self.settings.save() }
        }
        applyCipher()
        refresh()
        // The app syncs as soon as it is active
        phase = transport == nil ? .notConfigured : .syncing
        monitor.pathUpdateHandler = { [weak self] path in
            let online = path.status == .satisfied
            Task { @MainActor in
                guard let self else { return }
                let wasOffline = !self.isOnline
                self.isOnline = online
                if online && wasOffline { self.scheduleSync(after: .milliseconds(500)) }
                if !online && self.transport != nil { self.phase = .offline }
            }
        }
        monitor.start(queue: DispatchQueue(label: "OrgTaskSync.network"))
    }

    nonisolated static var defaultDirectory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("OrgTaskSync", isDirectory: true)
    }

    // MARK: Derived data

    var keywords: Keywords { state.keywords }

    func agenda(_ range: AgendaRange, today: Date = Date()) -> [AgendaSection] {
        Agenda.sections(state, today: CivilDate(today), range: range)
    }

    func node(_ id: String?) -> TaskNode? { id.flatMap { state.nodes[$0] } }

    func describe(_ op: Op) -> String { OpDescriber.describe(op, state: state) }

    /// "親 › 子" style path for a heading.
    func path(of id: String) -> String {
        (state.ancestors(of: id).reversed().compactMap { state.nodes[$0]?.title } + [state.nodes[id]?.title ?? ""])
            .joined(separator: " › ")
    }

    // MARK: Actions

    /// Record `drafts`.  Return false, with the reason in `actionError`, when nothing
    /// was recorded; the caller then keeps what the user typed.
    @discardableResult
    func perform(_ drafts: [OpDraft]) -> Bool {
        guard !drafts.isEmpty else { return true }
        // Recorded lines are never rewritten: one recorded now would stay unencrypted.
        if settings.encryption && store.cipher == nil {
            actionError = "暗号化の鍵が正しくないため、変更を記録できません。同期の画面で鍵を設定してください"
            return false
        }
        do {
            try store.record(drafts)
        } catch {
            actionError = "変更を保存できませんでした: \(error.localizedDescription)"
            return false
        }
        refresh()
        scheduleSync()
        return true
    }

    func complete(_ node: TaskNode) {
        let drafts = TaskActions.complete(node, keywords: keywords, now: LocalDateTime(Date()))
        if drafts.isEmpty { actionError = Self.noCommonKeyword; return }
        perform(drafts)
    }

    static let noCommonKeyword = "Emacs ごとの TODO キーワードに共通のものがないため、記録できません。各 Emacs の org-todo-keywords をそろえてください"

    func postpone(_ node: TaskNode) { perform(TaskActions.postpone(node, days: 1)) }
    func cancel(_ node: TaskNode) {
        let drafts = TaskActions.cancel(node, keywords: keywords)
        if drafts.isEmpty { actionError = "Emacs の TODO キーワードに CANCELLED がないため、取り消せません"; return }
        perform(drafts)
    }
    func archive(_ node: TaskNode) { perform(TaskActions.archive(node)) }
    func unarchive(_ node: TaskNode) { perform(TaskActions.unarchive(node)) }
    func resolve(_ conflict: Conflict, of node: TaskNode) { perform(TaskActions.resolve(conflict, of: node)) }

    @discardableResult
    func set(_ node: TaskNode, _ field: Field, _ value: JSONValue) -> Bool {
        perform(TaskActions.set(node, field, value))
    }

    /// `seen` is the node's `bodyKey` when the user started editing.
    @discardableResult
    func editBody(_ node: TaskNode, _ text: String, seen: String?) -> Bool {
        perform(TaskActions.editBody(node, text, seen: seen))
    }

    func move(_ node: TaskNode, under parentID: String?) {
        perform(TaskActions.move(node, under: self.node(parentID), in: state))
    }

    @discardableResult
    func create(title: String, body: String, scheduled: OrgTimestamp?, deadline: OrgTimestamp?,
                tags: [String], parentID: String?) -> Bool {
        guard let todo = keywords.todoKeyword else { actionError = Self.noCommonKeyword; return false }
        return perform([TaskActions.create(title: title, body: body, todo: todo,
                                    scheduled: scheduled?.string, deadline: deadline?.string,
                                    tags: tags, parent: node(parentID), in: state)])
    }

    // MARK: Settings

    var token: String { Keychain.get(Self.tokenAccount) ?? "" }
    var encryptionKey: String { Keychain.get(Self.keyAccount) ?? "" }

    func update(settings new: SyncSettings, token: String, encryptionKey: String) {
        var new = new
        if new.deviceName != settings.deviceName {
            store.rename(device: new.deviceName)  // refused for an invalid name or after the first op
            new.deviceName = store.device
        }
        let destinationChanged = !new.sameDestination(as: settings)
        settings = new
        settings.save()
        if token != self.token { Keychain.set(token, for: Self.tokenAccount) }
        if encryptionKey != self.encryptionKey { Keychain.set(encryptionKey, for: Self.keyAccount) }
        applyCipher()
        if destinationChanged { store.resetRemote() }
        refresh()
        if transport == nil {
            phase = .notConfigured
        } else {
            scheduleSync(after: .milliseconds(300))
        }
    }

    var encryptionKeyIsValid: Bool {
        (try? ChaChaPolyCipher(base64Key: encryptionKey)) != nil
    }

    private func applyCipher() {
        store.encryptionRequired = settings.encryption
        store.cipher = settings.encryption ? (try? ChaChaPolyCipher(base64Key: encryptionKey)) : nil
    }

    // MARK: Sync

    var transport: LogTransport? {
        guard settings.transport == .github,
              !settings.owner.isEmpty, !settings.repo.isEmpty, !token.isEmpty else { return nil }
        return GitHubTransport(owner: settings.owner.trimmingCharacters(in: .whitespaces),
                               repo: settings.repo.trimmingCharacters(in: .whitespaces),
                               branch: settings.branch, directory: settings.directory, token: token)
    }

    func scheduleSync(after delay: Duration = .seconds(2)) {
        // Cancel only the wait: a sync that already runs must not be cancelled, or its
        // requests fail. A sync requested meanwhile makes it go round once more.
        pendingSync?.cancel()
        pendingSync = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled else { return }
            Task { await self?.sync() }
        }
    }

    func sync() async {
        guard let transport else {
            phase = .notConfigured
            return
        }
        guard isOnline else {
            phase = .offline
            return
        }
        if store.isSyncing {
            try? await store.sync(using: transport)  // only asks the running sync to go round again
            return
        }
        if settings.encryption && store.cipher == nil {
            phase = .error("暗号化の鍵が正しくありません")
            return
        }
        phase = .syncing
        do {
            try await store.sync(using: transport)
            refresh()
            phase = Self.phase(for: store.skipped)
        } catch let error as URLError where [.notConnectedToInternet, .networkConnectionLost, .timedOut,
                                              .cannotFindHost, .cannotConnectToHost].contains(error.code) {
            refresh()
            phase = .offline
        } catch {
            refresh()
            phase = .error(error.localizedDescription)
        }
    }

    /// Lines that could not be used are reported by reason (protocol §2).
    static func phase(for skipped: TaskStore.Skipped) -> SyncPhase {
        var problems: [String] = []
        if skipped.undecryptable > 0 {
            problems.append("復号できない行が \(skipped.undecryptable) 行あります（暗号化の鍵を確認してください）")
        }
        if skipped.unsupported > 0 {
            problems.append("対応していない形式の行が \(skipped.unsupported) 行あります（アプリを更新してください）")
        }
        if skipped.invalid > 0 {
            problems.append("不正な行が \(skipped.invalid) 行あります")
        }
        return problems.isEmpty ? .synced : .error(problems.joined(separator: "\n"))
    }

    private func refresh() {
        state = store.state
        pending = store.pendingOps
        writers = store.writers
        lastSync = store.lastSync
        canRenameDevice = store.canRename
    }
}
