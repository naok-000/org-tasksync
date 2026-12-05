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
        /// Included in a PUT that GitHub may have stored. GitHub may hold the
        /// line then, even when `pushed` no longer says so, so its bytes never change.
        var everPut: Bool?
    }

    struct Pushed: Codable {
        var sha: String
        var lines: Int
    }

    struct RemoteLog: Codable {
        var sha: String
        var parsed: LineCodec.Parsed

        init(sha: String, parsed: LineCodec.Parsed) {
            self.sha = sha
            self.parsed = parsed
        }

        // A log stored without the count of decrypted lines is fetched again,
        // so that `push` does not take it for a log the key cannot open.
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            parsed = try c.decode(LineCodec.Parsed.self, forKey: .parsed)
            let counted = try c.nestedContainer(keyedBy: LineCodec.Parsed.CodingKeys.self, forKey: .parsed)
                .contains(.decrypted)
            sha = counted ? try c.decode(String.self, forKey: .sha) : ""
        }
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
        /// Largest op timestamp seen, so that a log file with fewer lines than
        /// before, as after a branch reset, cannot move the clock back (§5.1).
        var lastTs: String?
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
    public private(set) var isSyncing = false
    private var syncRequested = false
    private var requestedTransport: LogTransport?
    /// Changes when the destination is reset, so that a sync still talking to the
    /// old destination does not record what it got from there.
    private var generation = 0

    struct DestinationChanged: Error {}

    /// The encoded own lines, as they will be sent.
    var ownLines: [String] { data.own.map(\.line) }

    /// Encryption is on. Without a valid key, lines are then neither encoded
    /// nor sent, so that none goes out as plaintext.
    public var encryptionRequired = false {
        didSet { reencodeUnsent() }
    }

    /// How to encode own lines: `.some(nil)` as plaintext, nil not at all.
    private var encoder: LineCipher?? {
        if let cipher { return .some(cipher) }
        return encryptionRequired ? nil : .some(nil)
    }

    public var cipher: LineCipher? {
        didSet {
            // Lines we could not read before may be readable with the new key.
            for (name, log) in data.remote where log.parsed.undecryptable > 0 {
                data.remote[name]?.sha = ""
            }
            reencodeUnsent()
        }
    }

    /// Encrypt the own lines never included in a PUT with the current key, so
    /// that lines recorded before encryption was turned on, or with a wrong key,
    /// go out readable by the other devices.  Lines are never decrypted, so a
    /// key that becomes invalid does not make them plaintext; without a key,
    /// only lines left unencoded (empty) are encoded.  Lines once in a
    /// PUT stay: GitHub may hold them, and `push` then needs the new content to
    /// start with the remote bytes (§1: logs are append-only).
    private func reencodeUnsent() {
        guard let encoder else { return }
        var changed = false
        for i in data.own.indices where data.own[i].everPut != true && (encoder != nil || data.own[i].line.isEmpty) {
            if let line = try? LineCodec.encode(data.own[i].op, cipher: encoder), line != data.own[i].line {
                data.own[i].line = line
                changed = true
            }
        }
        if changed { save() }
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
        s.invalid += state.duplicateKeyOps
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

    /// Start over at a new destination under a new writer id. The own
    /// operations confirmed stored at the old destination are dropped, so that
    /// they do not reach the new one; the others, which GitHub may not hold,
    /// are kept, renumbered under the new writer.
    public func resetRemote() {
        generation += 1
        let writer = Writer.make(device: device)
        var keys: [String: String] = [:]
        var own: [OwnLine] = []
        var seen: [String: Int] = [:]
        for line in data.own {
            let n = seen[line.file, default: 0]
            seen[line.file] = n + 1
            if n < (data.pushed[line.file]?.lines ?? 0) { continue }
            var op = line.op
            op.dev = writer
            op.seq = own.count + 1
            if let base = op.base, let renumbered = keys[base] { op.base = renumbered }
            // An empty line is encoded by `reencodeUnsent` once it may be
            let encoded = encoder.flatMap { try? LineCodec.encode(op, cipher: $0) } ?? ""
            own.append(OwnLine(op: op, line: encoded, file: Writer.fileName(writer: writer, ts: op.ts)))
            keys[line.op.key] = op.key
        }
        data.writer = writer
        data.own = own
        data.remote = [:]
        data.pushed = [:]
        save()
        rebuild()
    }

    /// Append operations to this install's log.
    public func record(_ drafts: [OpDraft], now: Int64 = OpTime.nowMilliseconds()) throws {
        guard !drafts.isEmpty else { return }
        guard let encoder else { throw CipherError.invalidKey }
        var seq = data.own.last?.op.seq ?? 0
        var ms = OpTime.next(after: [state.maxTs, data.lastTs].compactMap { $0 }.max(), now: now)
        var lines: [OwnLine] = []
        for d in drafts {
            seq += 1
            let ts = OpTime.string(milliseconds: ms)
            let op = d.numbered(ts: ts, dev: data.writer, seq: seq)
            ms += 1
            lines.append(OwnLine(op: op, line: try LineCodec.encode(op, cipher: encoder),
                                 file: Writer.fileName(writer: data.writer, ts: ts)))
        }
        // Saved before it is shown: an edit the user sees must survive a restart.
        var next = data
        next.own += lines
        next.lastTs = lines.last?.op.ts
        try write(next)
        data = next
        rebuild()
    }

    /// Add operations as if they had been received from another device (previews, demos, tests).
    public func addRemote(_ ops: [Op], name: String) {
        // An empty sha never matches the listing, so a sync fetches the file again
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
            requestedTransport = transport
            return
        }
        isSyncing = true
        defer { isSyncing = false }
        try await runRounds(transport)
    }

    /// The rounds of `sync`, which keeps `isSyncing` set through all of them,
    /// also through a sync requested meanwhile that runs after them.
    private func runRounds(_ transport: LogTransport) async throws {
        let gen = generation
        requestedTransport = nil
        var rounds = 0
        do {
            repeat {
                syncRequested = false
                rounds += 1
                try await fetch(transport, generation: gen)
                try await push(transport, generation: gen)
                data.lastSync = Date()
                save()
            // At most 3 rounds: edits recorded while a round runs would otherwise
            // keep the loop going
            } while (syncRequested || !pendingOps.isEmpty) && rounds < 3
        } catch is DestinationChanged {
            // A sync requested meanwhile was given the new destination
            if let next = requestedTransport {
                try await runRounds(next)
            }
        } catch {
            // A sync asked for meanwhile, such as on returning to the foreground
            // after this one was cancelled, would otherwise be lost. It runs in a
            // new task, which the cancellation of this one does not reach, and
            // its outcome is the newer one, so it is what the caller gets.
            guard syncRequested, let next = requestedTransport else { throw error }
            try await Task { try await self.runRounds(next) }.value
        }
    }

    private func checkDestination(_ gen: Int) throws {
        if gen != generation { throw DestinationChanged() }
    }

    private func fetch(_ transport: LogTransport, generation gen: Int) async throws {
        let files = try await transport.list()
        try checkDestination(gen)
        // An own file that is gone or other than what was sent (a branch reset to
        // an older commit) is sent again in full.
        for (name, pushed) in data.pushed where !files.contains(where: { $0.name == name && $0.sha == pushed.sha }) {
            data.pushed[name] = nil
        }
        // Logs gone from the listing are dropped, as Emacs loses them on a pull:
        // every device then reads the same files.
        data.remote = data.remote.filter { name, _ in files.contains { $0.name == name } }
        // Files fetched before a failing one are kept, so the state and the clock
        // must include them whether or not the loop finishes
        defer {
            rebuild()
            if let ts = state.maxTs, ts > (data.lastTs ?? "") { data.lastTs = ts }
            save()
        }
        for f in files {
            guard let w = f.writer, w != data.writer, data.remote[f.name]?.sha != f.sha else { continue }
            let text = String(decoding: try await transport.fetch(f), as: UTF8.self)
            try checkDestination(gen)
            data.remote[f.name] = RemoteLog(sha: f.sha, parsed: LineCodec.parse(text, writer: w, cipher: cipher))
        }
    }

    private func push(_ transport: LogTransport, generation gen: Int) async throws {
        guard !pendingOps.isEmpty else { return }
        if encoder == nil || data.own.contains(where: { $0.line.isEmpty }) { throw CipherError.invalidKey }
        // Lines once in a PUT keep their bytes, so lines sent under a key the
        // other devices do not use would stay unreadable to them.
        let logs = data.remote.values
        if cipher != nil, logs.contains(where: { $0.parsed.undecryptable > 0 }),
           !logs.contains(where: { $0.parsed.decrypted > 0 }) {
            throw CipherError.wrongKey
        }
        let files = Dictionary(grouping: data.own, by: \.file)
        for name in files.keys.sorted() {
            let lines = files[name]!
            guard lines.count > (data.pushed[name]?.lines ?? 0) else { continue }
            // Lines recorded after a destination change must not go to the old one
            try checkDestination(gen)
            let content = Data((lines.map(\.line).joined(separator: "\n") + "\n").utf8)
            let fresh = data.own.indices.filter { data.own[$0].file == name && data.own[$0].everPut != true }
            // Unless the marks are on disk, a restart would encrypt these lines
            // again, and the retry would not match what GitHub may hold.
            var marked = data
            for i in fresh { marked.own[i].everPut = true }
            try write(marked)
            data = marked
            let sha: String
            do {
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
            } catch TransportError.http(let status, let message) where [401, 403, 404, 422].contains(status) {
                // 401/403/404/422: GitHub rejected the PUT without storing it; a 409
                // answered before the retry stored nothing either. A 5xx or a timeout
                // can come after the commit was made, so everPut stays set.
                // After a destination change `fresh` no longer indexes the own lines.
                try checkDestination(gen)
                for i in fresh { data.own[i].everPut = nil }
                save()
                // A key set while the PUT was in flight skipped these lines
                reencodeUnsent()
                throw TransportError.http(status, message)
            }
            try checkDestination(gen)
            data.pushed[name] = Pushed(sha: sha, lines: lines.count)
            save()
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
