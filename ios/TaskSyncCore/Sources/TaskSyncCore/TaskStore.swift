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
        /// How many of our lines of the file, from the start, the remote copy has.
        var lines: Int
        /// The remote copy has lines compaction removed or changed since.
        var stale: Bool?
    }

    struct RemoteLog: Codable {
        var sha: String
        var parsed: LineCodec.Parsed
    }

    struct Persisted: Codable {
        static let currentVersion = 2
        var version = Persisted.currentVersion
        var writer: String
        var own: [OwnLine] = []
        /// Own log files as last stored remotely.
        var pushed: [String: Pushed] = [:]
        /// Other writers' logs by file name.
        var remote: [String: RemoteLog] = [:]
        var lastSync: Date?
        /// Own lines after the last compaction.
        var compactMark: Int?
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
    /// Own lines are compacted during a sync once there are this many, and twice as
    /// many as after the previous compaction (as in Emacs); nil turns it off.
    public var compactMinLines: Int? = 1000
    public private(set) var state = TaskState()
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
        var latest: [String: (Int, String)] = [:]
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
        save()
        rebuild()
    }

    /// Append operations to this install's log.
    public func record(_ drafts: [OpDraft], now: Int64 = OpTime.nowMilliseconds()) throws {
        guard !drafts.isEmpty else { return }
        var seq = data.own.last?.op.seq ?? 0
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

    // MARK: Compaction

    /// Remove from this install's log the ops that no longer change the merged state,
    /// and replace old body texts by stubs (§9). The next push replaces the files.
    /// Returns the number of ops removed or stubbed.
    @discardableResult
    public func compact() throws -> Int {
        let plan = Compaction.plan(allOps, writer: data.writer)
        var next = data
        var own: [OwnLine] = []
        var seen: [String: Int] = [:]
        var stillPushed: [String: Int] = [:]
        var changed: Set<String> = []
        for line in data.own {
            let n = seen[line.file, default: 0]
            seen[line.file] = n + 1
            switch plan[line.op.key] {
            case .drop?:
                changed.insert(line.file)
                continue
            case .stub?:
                changed.insert(line.file)
                let stub = line.op.stub
                own.append(OwnLine(op: stub, line: try LineCodec.encode(stub, cipher: cipher), file: line.file))
            case nil:
                own.append(line)
            }
            if n < (data.pushed[line.file]?.lines ?? 0) { stillPushed[line.file, default: 0] += 1 }
        }
        for file in changed where next.pushed[file] != nil {
            next.pushed[file]?.lines = stillPushed[file] ?? 0
            next.pushed[file]?.stale = true
        }
        next.own = own
        next.compactMark = own.count
        try write(next)
        data = next
        rebuild()
        return plan.count
    }

    private var compactionDue: Bool {
        guard let min = compactMinLines else { return false }
        return data.own.count >= min && data.own.count >= 2 * (data.compactMark ?? 0)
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
                if compactionDue { try compact() }
                try await push(transport, generation: gen)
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
            guard let w = f.writer, w != data.writer, data.remote[f.name]?.sha != f.sha else { continue }
            let text = String(decoding: try await transport.fetch(f), as: UTF8.self)
            try checkDestination(gen)
            data.remote[f.name] = RemoteLog(sha: f.sha, parsed: LineCodec.parse(text, writer: w, cipher: cipher))
        }
        save()
        rebuild()
    }

    private func push(_ transport: LogTransport, generation gen: Int) async throws {
        let files = Dictionary(grouping: data.own, by: \.file)
        // A file compaction emptied has no lines left but must still be replaced.
        for name in Set(files.keys).union(data.pushed.keys).sorted() {
            let lines = files[name] ?? []
            guard lines.count > (data.pushed[name]?.lines ?? 0) || data.pushed[name]?.stale == true
            else { continue }
            let content = Data(lines.map { $0.line + "\n" }.joined().utf8)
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
                guard content.starts(with: remote) || isEarlierVersion(remote) else {
                    throw TransportError.writerInUse
                }
                sha = try await transport.put(name: name, content: content, sha: current.sha)
            }
            try checkDestination(gen)
            data.pushed[name] = Pushed(sha: sha, lines: lines.count)
            save()
        }
    }

    /// Whether `remote`, our file as stored remotely, holds only ops this install wrote:
    /// each still in our log (perhaps as a stub now) or removed by compaction.
    private func isEarlierVersion(_ remote: Data) -> Bool {
        let parsed = LineCodec.parse(String(decoding: remote, as: UTF8.self), writer: data.writer,
                                     cipher: cipher)
        guard parsed.undecryptable + parsed.unsupported + parsed.invalid == 0 else { return false }
        let ours = Dictionary(data.own.map { ($0.op.seq, $0.op) }, uniquingKeysWith: { a, _ in a })
        let lastSeq = data.own.last?.op.seq ?? 0
        return parsed.ops.allSatisfy { op in
            guard op.seq <= lastSeq else { return false }
            guard let mine = ours[op.seq] else { return true }
            return mine == op || mine == op.stub
        }
    }

    // MARK: Internals

    private func rebuild() {
        state = Reducer.reduce(allOps)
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
