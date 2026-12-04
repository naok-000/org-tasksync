import Foundation

/// Local copy of all logs plus this install's own log. Persists to a JSON file.
///
/// This install writes as `writer` ("<device name>@<install id>", protocol §1). A new
/// install (or a lost store) gets a new install id, so its files are only ever written
/// by itself and are never read back from the remote side.
@MainActor
public final class TaskStore {
    struct OwnLine: Codable {
        var op: Op
        var line: String
        var file: String
    }

    struct Pushed: Codable {
        var sha: String
        var lines: Int
    }

    struct RemoteLog: Codable {
        var sha: String
        var parsed: LineCodec.Parsed
    }

    struct RemoteSnapshot: Codable {
        var sha: String
        /// Decrypted JSON lines.
        var lines: [String]
    }

    struct Persisted: Codable {
        static let currentVersion = 2
        var version = Persisted.currentVersion
        var writer: String
        var own: [OwnLine] = []
        /// Own log files as last stored remotely.
        var pushed: [String: Pushed] = [:]
        /// Other writers' logs by file name. Ops that snapshots include are dropped.
        var remote: [String: RemoteLog] = [:]
        /// Snapshots by file name.
        var snapshots: [String: RemoteSnapshot]? = [:]
        /// Largest seq this install used; its own lines are dropped once deleted remotely.
        var lastSeq: Int?
        var lastSync: Date?
    }

    /// What is known about one writer (one install of a device).
    public struct WriterInfo: Identifiable, Hashable, Sendable {
        public var id: String { writer }
        public var writer: String
        public var name: String { Writer.deviceName(of: writer) }
        public var lastSeq: Int
        public var lastTs: String
        public var isThisDevice: Bool
        public var lastDate: Date? { OpTime.date(lastTs) }
    }

    /// Lines that could not be used, by reason (§2).
    public struct Skipped: Hashable, Sendable {
        public var undecryptable = 0
        public var unsupported = 0
        public var invalid = 0
        public var total: Int { undecryptable + unsupported + invalid }
    }

    private var data: Persisted
    private let fileURL: URL?
    public private(set) var state = TaskState()
    /// The merged snapshots, which `state` starts from.
    private var snapshotState = TaskState()
    /// Parsed snapshots by file name, with the version parsed.
    private var parsedSnapshots: [String: (sha: String, state: TaskState)] = [:]
    public private(set) var isSyncing = false
    private var syncRequested = false
    /// Changes when the destination is reset, so that a sync still talking to the
    /// old destination does not record what it got from there.
    private var generation = 0

    struct DestinationChanged: Error {}

    public var cipher: LineCipher? {
        didSet {
            // Lines we could not read before may be readable with the new key.
            for (name, log) in data.remote where log.parsed.undecryptable > 0 {
                data.remote[name]?.sha = ""
            }
        }
    }

    /// - Parameter directory: where to keep the store; nil keeps it in memory only.
    public init(directory: URL?, device: String) {
        if let directory {
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            fileURL = directory.appendingPathComponent("store.json")
        } else {
            fileURL = nil
        }
        if let url = fileURL, let raw = try? Data(contentsOf: url),
           let loaded = try? JSONDecoder().decode(Persisted.self, from: raw),
           loaded.version == Persisted.currentVersion {
            data = loaded
        } else {
            data = Persisted(writer: Writer.make(device: device))
        }
        joinSnapshots()
        rebuild()
    }

    // MARK: Reading

    public var writer: String { data.writer }
    public var device: String { Writer.deviceName(of: data.writer) }
    public var lastSync: Date? { data.lastSync }
    /// The device name can change only while this install has written nothing.
    public var canRename: Bool { data.own.isEmpty }

    /// Own operations not yet stored remotely, oldest first.
    public var pendingOps: [Op] {
        var seen: [String: Int] = [:]
        return data.own.filter { line in
            let n = seen[line.file, default: 0]
            seen[line.file] = n + 1
            return n >= (data.pushed[line.file]?.lines ?? 0)
        }.map(\.op)
    }

    public var skipped: Skipped {
        var s = Skipped()
        for log in data.remote.values {
            s.undecryptable += log.parsed.undecryptable
            s.unsupported += log.parsed.unsupported
            s.invalid += log.parsed.invalid
        }
        s.invalid += state.conflictingOps
        return s
    }

    public var allOps: [Op] {
        data.remote.values.flatMap { $0.parsed.ops } + data.own.map(\.op)
    }

    public var writers: [WriterInfo] {
        var latest: [String: (Int, String)] = snapshotState.coverage.mapValues { ($0, "") }
        for op in allOps {
            let cur = latest[op.dev]
            if cur == nil || op.seq > cur!.0 { latest[op.dev] = (op.seq, op.ts) }
        }
        return latest.map { WriterInfo(writer: $0.key, lastSeq: $0.value.0, lastTs: $0.value.1,
                                       isThisDevice: $0.key == data.writer) }
            .sorted { $0.writer < $1.writer }
    }

    // MARK: Writing

    /// Rename this device. Only possible before it has written anything.
    @discardableResult
    public func rename(device: String) -> Bool {
        guard canRename, Writer.isValidDeviceName(device) else { return false }
        data.writer = Writer.make(device: device)
        save()
        return true
    }

    /// Forget what is known about the remote side (e.g. after changing the repository).
    public func resetRemote() {
        generation += 1
        data.remote = [:]
        data.pushed = [:]
        data.snapshots = [:]
        joinSnapshots()
        save()
        rebuild()
    }

    /// Append operations to this install's log.
    public func record(_ drafts: [OpDraft], now: Int64 = OpTime.nowMilliseconds()) throws {
        guard !drafts.isEmpty else { return }
        var seq = max(data.own.last?.op.seq ?? 0, data.lastSeq ?? 0,
                      snapshotState.coverage[data.writer, default: 0])
        var ms = OpTime.next(after: state.maxTs, now: now)
        var lines: [OwnLine] = []
        for d in drafts {
            seq += 1
            let ts = OpTime.string(milliseconds: ms)
            let op = d.stamped(ts: ts, dev: data.writer, seq: seq)
            ms += 1
            lines.append(OwnLine(op: op, line: try LineCodec.encode(op, cipher: cipher),
                                 file: Writer.fileName(writer: data.writer, ts: ts)))
        }
        // Saved before it is shown: an edit the user sees must survive a restart.
        var next = data
        next.own += lines
        try write(next)
        data = next
        rebuild()
    }

    /// Add operations as if they had been received from another device (previews, demos, tests).
    public func addRemote(_ ops: [Op], name: String) {
        var log = data.remote[name] ?? RemoteLog(sha: "", parsed: LineCodec.Parsed())
        log.parsed.ops += ops
        data.remote[name] = log
        save()
        rebuild()
    }

    // MARK: Sync

    /// Fetch the logs that changed, then send this install's new lines. A call made
    /// while a sync is running makes that sync go round once more instead.
    public func sync(using transport: LogTransport) async throws {
        guard !isSyncing else {
            syncRequested = true
            return
        }
        isSyncing = true
        defer { isSyncing = false }
        let gen = generation
        var rounds = 0
        do {
            repeat {
                syncRequested = false
                rounds += 1
                try await fetch(transport, generation: gen)
                try await push(transport, generation: gen)
                try await deleteCovered(transport, generation: gen)
                data.lastSync = Date()
                save()
            } while (syncRequested || !pendingOps.isEmpty) && rounds < 3
        } catch is DestinationChanged {
            // The next sync talks to the new destination.
        }
    }

    private func checkDestination(_ gen: Int) throws {
        if gen != generation { throw DestinationChanged() }
    }

    private func fetch(_ transport: LogTransport, generation gen: Int) async throws {
        let files = try await transport.list()
        for f in files {
            if let w = f.snapshotWriter {
                guard data.snapshots?[f.name]?.sha != f.sha else { continue }
                let text = String(decoding: try await transport.fetch(f), as: UTF8.self)
                try checkDestination(gen)
                let lines = try Snapshot.lines(of: text, file: f.name, cipher: cipher)
                parsedSnapshots[f.name] = (f.sha, try Snapshot.parse(lines, writer: w, file: f.name))
                data.snapshots = (data.snapshots ?? [:]).merging([f.name: RemoteSnapshot(sha: f.sha, lines: lines)]) { $1 }
                continue
            }
            guard let w = f.writer, w != data.writer, data.remote[f.name]?.sha != f.sha else { continue }
            let text = String(decoding: try await transport.fetch(f), as: UTF8.self)
            try checkDestination(gen)
            data.remote[f.name] = RemoteLog(sha: f.sha, parsed: LineCodec.parse(text, writer: w, cipher: cipher))
        }
        joinSnapshots()
        // A log file that disappeared is forgotten only once snapshots include it: its
        // writer deletes it after a snapshot does, but the snapshot may not be here yet.
        let listed = Set(files.map(\.name))
        for (name, log) in data.remote {
            let ops = log.parsed.ops.filter { !snapshotState.covers($0.stamp) }
            if ops.isEmpty && !listed.contains(name) {
                data.remote[name] = nil
            } else if ops.count != log.parsed.ops.count {
                data.remote[name]?.parsed.ops = ops
            }
        }
        save()
        rebuild()
    }

    /// Delete this install's log files that snapshots include (§9).
    private func deleteCovered(_ transport: LogTransport, generation gen: Int) async throws {
        let covered = snapshotState.coverage[data.writer, default: 0]
        guard covered > 0 else { return }
        let files = Dictionary(grouping: data.own, by: \.file)
        for name in files.keys.sorted() {
            let lines = files[name]!
            guard lines.allSatisfy({ $0.op.seq <= covered }),
                  let pushed = data.pushed[name], pushed.lines == lines.count else { continue }
            do {
                try await transport.delete(name: name, sha: pushed.sha)
            } catch TransportError.conflict {
                continue  // tried again at the next sync
            }
            try checkDestination(gen)
            data.lastSeq = max(data.lastSeq ?? 0, lines.map(\.op.seq).max() ?? 0)
            data.own.removeAll { $0.file == name }
            data.pushed[name] = nil
            save()
        }
    }

    private func push(_ transport: LogTransport, generation gen: Int) async throws {
        let files = Dictionary(grouping: data.own, by: \.file)
        for name in files.keys.sorted() {
            let lines = files[name]!
            guard lines.count > (data.pushed[name]?.lines ?? 0) else { continue }
            let content = Data((lines.map(\.line).joined(separator: "\n") + "\n").utf8)
            let sha: String
            do {
                sha = try await transport.put(name: name, content: content, sha: data.pushed[name]?.sha)
            } catch TransportError.conflict {
                // Only this install writes the file, so the remote copy should be an earlier
                // version of ours (e.g. a reply that never arrived). Replace it only then:
                // lines we do not have mean that another install uses our writer id.
                guard let current = try await transport.list().first(where: { $0.name == name }) else {
                    throw TransportError.conflict
                }
                let remote = try await transport.fetch(current)
                guard content.starts(with: remote) else { throw TransportError.writerInUse }
                sha = try await transport.put(name: name, content: content, sha: current.sha)
            }
            try checkDestination(gen)
            data.pushed[name] = Pushed(sha: sha, lines: lines.count)
            save()
        }
    }

    // MARK: Internals

    private func joinSnapshots() {
        snapshotState = Snapshot.join((data.snapshots ?? [:]).compactMap { name, snap in
            if let p = parsedSnapshots[name], p.sha == snap.sha { return p.state }
            guard let w = Snapshot.writer(ofFile: name),
                  let state = try? Snapshot.parse(snap.lines, writer: w, file: name) else { return nil }
            parsedSnapshots[name] = (snap.sha, state)
            return state
        })
    }

    private func rebuild() {
        state = Reducer.reduce(allOps, onto: snapshotState)
    }

    /// Save what was fetched or sent; losing it only means fetching or sending again.
    private func save() {
        try? write(data)
    }

    private func write(_ d: Persisted) throws {
        guard let fileURL else { return }
        try JSONEncoder().encode(d).write(to: fileURL, options: .atomic)
        // A restored backup would write as this install again and reuse sequence
        // numbers; a restored device starts as a new install instead.
        var url = fileURL
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? url.setResourceValues(values)
    }
}
