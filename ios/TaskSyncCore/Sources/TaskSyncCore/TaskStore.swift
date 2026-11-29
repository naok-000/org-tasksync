import Foundation

/// Local copy of all logs plus this device's own log. Persists to a JSON file.
@MainActor
public final class TaskStore {
    struct RemoteLog: Codable {
        var sha: String
        var ops: [Op]
        var unreadable: Int
    }

    struct Persisted: Codable {
        var version = 1
        var device: String
        var ownLines: [String] = []
        var ownOps: [Op] = []
        /// Number of own lines known to be stored remotely.
        var pushedCount = 0
        var ownRemoteSHA: String?
        /// Other devices' logs by file name.
        var remote: [String: RemoteLog] = [:]
        var lastSync: Date?
    }

    public struct DeviceInfo: Identifiable, Hashable, Sendable {
        public var id: String { name }
        public var name: String
        public var lastSeq: Int
        public var lastTs: String
        public var isThisDevice: Bool
        public var lastDate: Date? { OpTime.date(lastTs) }
    }

    private var data: Persisted
    private let fileURL: URL?
    public private(set) var state = TaskState()
    public private(set) var isSyncing = false
    public var cipher: LineCipher? {
        didSet {
            // Lines we could not read before may be readable with the new key.
            for (name, log) in data.remote where log.unreadable > 0 {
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
           let loaded = try? JSONDecoder().decode(Persisted.self, from: raw) {
            data = loaded
        } else {
            data = Persisted(device: device)
        }
        rebuild()
    }

    // MARK: Reading

    public var device: String { data.device }
    public var lastSync: Date? { data.lastSync }
    public var pendingOps: [Op] { Array(data.ownOps.dropFirst(data.pushedCount)) }
    public var hasOwnOps: Bool { !data.ownOps.isEmpty }
    public var unreadableLines: Int { data.remote.values.reduce(0) { $0 + $1.unreadable } }

    public var allOps: [Op] {
        data.remote.values.flatMap { $0.ops } + data.ownOps
    }

    public var devices: [DeviceInfo] {
        var latest: [String: (Int, String)] = [:]
        for op in allOps {
            let cur = latest[op.dev]
            if cur == nil || op.seq > cur!.0 { latest[op.dev] = (op.seq, op.ts) }
        }
        return latest.map { DeviceInfo(name: $0.key, lastSeq: $0.value.0, lastTs: $0.value.1,
                                       isThisDevice: $0.key == data.device) }
            .sorted { $0.name < $1.name }
    }

    // MARK: Writing

    /// Rename this device. Only possible before it has written anything.
    @discardableResult
    public func rename(device: String) -> Bool {
        guard data.ownOps.isEmpty, !device.isEmpty else { return false }
        data.device = device
        save()
        return true
    }

    /// Forget what is known about the remote side (e.g. after changing the repository).
    public func resetRemote() {
        data.remote = [:]
        data.ownRemoteSHA = nil
        data.pushedCount = 0
        save()
        rebuild()
    }

    /// Append operations to this device's log.
    public func record(_ drafts: [OpDraft], now: Int64 = OpTime.nowMilliseconds()) throws {
        guard !drafts.isEmpty else { return }
        var seq = data.ownOps.map(\.seq).max() ?? 0
        var ms = OpTime.next(after: state.maxTs, now: now)
        var lines: [String] = []
        var ops: [Op] = []
        for d in drafts {
            seq += 1
            let op = d.stamped(ts: OpTime.string(milliseconds: ms), dev: data.device, seq: seq)
            ms += 1
            lines.append(try LineCodec.encode(op, cipher: cipher))
            ops.append(op)
        }
        data.ownLines += lines
        data.ownOps += ops
        save()
        rebuild()
    }

    /// Add operations as if they had been received from another device (previews, demos, tests).
    public func addRemote(_ ops: [Op], name: String) {
        var log = data.remote[name] ?? RemoteLog(sha: "", ops: [], unreadable: 0)
        log.ops += ops
        data.remote[name] = log
        save()
        rebuild()
    }

    // MARK: Sync

    public func sync(using transport: LogTransport) async throws {
        guard !isSyncing else { return }
        isSyncing = true
        defer { isSyncing = false }

        let ownName = data.device + ".jsonl"
        let files = try await transport.list()
        for f in files where f.device != nil {
            if f.name == ownName {
                if f.sha != data.ownRemoteSHA {
                    let text = String(decoding: try await transport.fetch(f), as: UTF8.self)
                    adoptOwnRemote(LineCodec.parse(text, cipher: cipher), sha: f.sha)
                }
            } else if data.remote[f.name]?.sha != f.sha {
                let text = String(decoding: try await transport.fetch(f), as: UTF8.self)
                let parsed = LineCodec.parse(text, cipher: cipher)
                data.remote[f.name] = RemoteLog(sha: f.sha, ops: parsed.ops, unreadable: parsed.unreadable)
            }
        }
        if !files.contains(where: { $0.name == ownName }) {
            data.ownRemoteSHA = nil
            data.pushedCount = 0
        }
        rebuild()
        save()

        if data.pushedCount < data.ownLines.count {
            do {
                try await push(transport, name: ownName)
            } catch TransportError.conflict {
                // Someone (another install with the same device name?) wrote our file. Merge and retry.
                if let f = try await transport.list().first(where: { $0.name == ownName }) {
                    let text = String(decoding: try await transport.fetch(f), as: UTF8.self)
                    adoptOwnRemote(LineCodec.parse(text, cipher: cipher), sha: f.sha)
                }
                try await push(transport, name: ownName)
            }
        }
        data.lastSync = Date()
        save()
        rebuild()
    }

    private func push(_ transport: LogTransport, name: String) async throws {
        let count = data.ownLines.count
        let content = Data((data.ownLines.prefix(count).joined(separator: "\n") + "\n").utf8)
        let sha = try await transport.put(name: name, content: content, sha: data.ownRemoteSHA)
        data.ownRemoteSHA = sha
        data.pushedCount = count
    }

    /// Merge our own log as stored remotely (e.g. after reinstalling the app).
    private func adoptOwnRemote(_ parsed: LineCodec.Parsed, sha: String) {
        let remoteByKey = Dictionary(parsed.ops.map { ($0.key, $0) }, uniquingKeysWith: { a, _ in a })
        let remoteMax = parsed.ops.map(\.seq).max() ?? 0
        var lines = parsed.lines
        var ops = parsed.ops
        var next = max(remoteMax, 0)
        for (line, op) in zip(data.ownLines, data.ownOps) {
            if let r = remoteByKey[op.key], r == op { continue }  // already stored remotely
            if op.seq <= remoteMax {
                // Not pushed yet, and its number is taken: renumber it.
                next += 1
                var renumbered = op
                renumbered.seq = next
                if let l = try? LineCodec.encode(renumbered, cipher: cipher) {
                    lines.append(l)
                    ops.append(renumbered)
                }
            } else {
                next = max(next, op.seq)
                lines.append(line)
                ops.append(op)
            }
        }
        data.ownLines = lines
        data.ownOps = ops
        data.pushedCount = parsed.lines.count
        data.ownRemoteSHA = sha
    }

    // MARK: Internals

    private func rebuild() {
        state = Reducer.reduce(allOps)
    }

    private func save() {
        guard let fileURL else { return }
        if let raw = try? JSONEncoder().encode(data) {
            try? raw.write(to: fileURL, options: .atomic)
        }
    }
}
