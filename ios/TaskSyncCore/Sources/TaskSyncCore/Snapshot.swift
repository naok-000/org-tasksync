import Foundation

/// Snapshots of the merged state written by the Emacs package (§9). This app reads them
/// and does not write any.
public enum Snapshot {
    public static let version = 3
    static let suffix = ".snapshot.jsonl"

    /// A snapshot that cannot be used. Skipping it would lose the operations whose log
    /// files were deleted after it was written, so the sync stops instead.
    public struct Unusable: LocalizedError, Equatable {
        public var file: String
        public var reason: String
        public var errorDescription: String? {
            "スナップショット \(file) を使えないため同期を止めました（\(reason)）"
        }
    }

    /// The writer of a snapshot file name, or nil if the name is not a snapshot.
    public static func writer(ofFile name: String) -> String? {
        guard name.hasSuffix(suffix) else { return nil }
        let w = String(name.dropLast(suffix.count))
        return Writer.isValid(w) ? w : nil
    }

    /// The JSON lines of a snapshot file, decrypted.
    public static func lines(of text: String, file: String, cipher: LineCipher?) throws -> [String] {
        func fail(_ reason: String) -> Unusable { Unusable(file: file, reason: reason) }
        guard !text.isEmpty else { throw fail("空です") }
        guard text.hasSuffix("\n") else { throw fail("書き込みの途中です") }
        return try text.replacingOccurrences(of: "\r\n", with: "\n").split(separator: "\n").map { line in
            guard line.hasPrefix(LineCodec.encryptedPrefix) else { return String(line) }
            guard let cipher,
                  let sealed = Data(base64Encoded: String(line.dropFirst(LineCodec.encryptedPrefix.count))),
                  let plain = try? cipher.open(sealed) else {
                throw fail("復号できません。鍵を確認してください")
            }
            return String(decoding: plain, as: UTF8.self)
        }
    }

    /// The state that decrypted `lines` of `writer`'s snapshot describe, with its coverage.
    public static func parse(_ lines: [String], writer: String, file: String) throws -> TaskState {
        func fail(_ reason: String) -> Unusable { Unusable(file: file, reason: reason) }
        func object(_ line: String) throws -> [String: JSONValue] {
            guard case .object(let o)? = try? JSONDecoder().decode(JSONValue.self, from: Data(line.utf8)) else {
                throw fail("形式が不正です")
            }
            return o
        }
        guard let first = lines.first else { throw fail("空です") }
        let header = try object(first)
        guard header["v"]?.integral == version else {
            throw fail("この版より新しい形式です。アプリを更新してください")
        }
        guard header["snapshot"]?.stringValue == writer, let maxTs = header["max_ts"]?.stringValue,
              case .object(let covers)? = header["covers"] else { throw fail("形式が不正です") }
        guard header["nodes"]?.integral == lines.count - 1 else { throw fail("見出しの数が合いません") }
        var state = TaskState()
        state.maxTs = maxTs.isEmpty ? nil : maxTs
        for (w, seq) in covers {
            guard let n = seq.integral, n > 0 else { throw fail("形式が不正です") }
            state.coverage[w] = n
        }
        for line in lines.dropFirst() {
            guard let node = node(try object(line)) else { throw fail("形式が不正です") }
            state.nodes[node.id] = node
        }
        state.resolveTree()
        return state
    }

    /// The node of one snapshot line, or nil if it is malformed.
    static func node(_ o: [String: JSONValue]) -> TaskNode? {
        guard let id = o["id"]?.stringValue else { return nil }
        func fullStamp(_ v: JSONValue?) -> Stamp? {
            guard case .array(let a)? = v, a.count == 4,
                  let ts = a[0].stringValue, OpTime.milliseconds(ts) != nil,
                  let dev = a[1].stringValue, let seq = a[2].integral, seq > 0,
                  let kind = a[3].stringValue.flatMap(Op.Kind.init(rawValue:)) else { return nil }
            return Stamp(ts: ts, dev: dev, seq: seq, op: kind)
        }
        var node = TaskNode(id: id)
        if o["created"] != nil {
            guard let c = fullStamp(o["created"]) else { return nil }
            node.created = true
            node.createdStamp = c
        }
        // The stamp of the first create is written as [].
        func stamp(_ rest: ArraySlice<JSONValue>) -> Stamp? {
            rest.isEmpty ? node.createdStamp : fullStamp(.array(Array(rest)))
        }
        if let placed = o["placed"] {
            guard case .array(let a) = placed, let s = stamp(a[...]) else { return nil }
            let parent = o["parent"] ?? .null, file = o["file"] ?? .null
            guard parent == .null || parent.stringValue != nil,
                  file == .null || file.stringValue.map(Op.isValidFile) == true else { return nil }
            node.setPlace(parent: parent.stringValue, file: file.stringValue, stamp: s)
        }
        guard case .object(let fields)? = o["fields"] ?? .object([:]) else { return nil }
        for (f, v) in fields {
            guard case .array(let a) = v, a.count == 1 || a.count == 5, Op.isValidValue(f, a[0]),
                  let s = stamp(a.dropFirst()) else { return nil }
            node.assign(f, a[0], stamp: s)
        }
        if let bc = o["body_create"] {
            guard case .array(let a) = bc, let s = stamp(a[...]) else { return nil }
            node.bodyCreate = s
        }
        if let cs = o["conflicts"] {
            guard case .array(let list) = cs else { return nil }
            for c in list {
                guard case .array(let a) = c, a.count == 1 || a.count == 5, let value = a[0].stringValue,
                      let s = stamp(a.dropFirst()) else { return nil }
                node.candidates.append(Conflict(value: value, stamp: s))
            }
        }
        if let acks = o["acks"] {
            guard case .array(let list) = acks else { return nil }
            for k in list {
                guard let k = k.stringValue else { return nil }
                node.acks.insert(k)
            }
        }
        return node
    }

    /// Merge snapshot states into one. A snapshot that includes no op beyond another
    /// one adds nothing.
    public static func join(_ states: [TaskState]) -> TaskState {
        var kept: [TaskState] = []
        for s in states where !kept.contains(where: { isDominated(s, by: $0) }) {
            kept.removeAll { isDominated($0, by: s) }
            kept.append(s)
        }
        var result = TaskState()
        for s in kept {
            for (id, node) in s.nodes {
                if var mine = result.nodes[id] {
                    mine.merge(node, coverage: result.coverage, otherCoverage: s.coverage)
                    result.nodes[id] = mine
                } else {
                    result.nodes[id] = node
                }
            }
            result.coverage.merge(s.coverage, uniquingKeysWith: max)
            if let t = s.maxTs, result.maxTs.map({ $0 < t }) ?? true { result.maxTs = t }
        }
        result.resolveTree()
        return result
    }

    static func isDominated(_ a: TaskState, by b: TaskState) -> Bool {
        a.coverage.allSatisfy { $0.value <= b.coverage[$0.key, default: 0] }
    }
}

extension TaskNode {
    /// Bodies that may yet turn out lost: the candidates, and the body when no edit was
    /// based on it.
    var bodyPool: [Conflict] {
        if let s = stamps["body"], !body.isEmpty, !acks.contains(s.key) {
            return [Conflict(value: body, stamp: s)] + candidates
        }
        return candidates
    }

    /// Merge the same heading from another snapshot. A body one snapshot includes but no
    /// longer keeps as a candidate was found not to be lost there.
    mutating func merge(_ other: TaskNode, coverage: [String: Int], otherCoverage: [String: Int]) {
        let pool = bodyPool, otherPool = other.bodyPool
        for (f, s) in other.stamps where s.wins(over: stamps[f]) {
            assign(f, other.json(f), stamp: s)
        }
        if let p = other.placeStamp { setPlace(parent: other.parent, file: other.file, stamp: p) }
        created = created || other.created
        if let c = other.createdStamp, createdStamp.map({ c.precedes($0) }) ?? true { createdStamp = c }
        if let c = other.bodyCreate, bodyCreate.map({ c.precedes($0) }) ?? true { bodyCreate = c }
        acks.formUnion(other.acks)
        func covered(_ s: Stamp, _ cov: [String: Int]) -> Bool { s.seq <= cov[s.dev, default: 0] }
        var result: [Conflict] = []
        for (mine, theirs, theirCoverage) in [(pool, otherPool, otherCoverage), (otherPool, pool, coverage)] {
            for c in mine {
                let key = c.stamp.key
                if !result.contains(where: { $0.stamp.key == key }) && key != stamps["body"]?.key
                    && isBodyEdit(c.stamp) && !acks.contains(key)
                    && (!covered(c.stamp, theirCoverage) || theirs.contains(where: { $0.stamp.key == key })) {
                    result.append(c)
                }
            }
        }
        candidates = result
    }
}
