import Foundation

/// One line of a log. See docs/protocol.md §3.
public struct Op: Hashable, Sendable, Codable {
    public enum Kind: String, Sendable, Codable {
        case create, set, move
    }

    /// The only format version this build reads and writes.
    public static let version = 2

    public var op: Kind
    public var id: String
    public var field: String?
    public var value: JSONValue?
    /// For `set body`: key of the op that set the body the writer saw (§5.3).
    public var base: String?
    public var parent: String?
    public var file: String?
    public var fields: [String: JSONValue]?
    public var ts: String
    /// Writer: "<device name>@<install id>".
    public var dev: String
    public var seq: Int

    public init(op: Kind, id: String, field: String? = nil, value: JSONValue? = nil,
                base: String? = nil, parent: String? = nil, file: String? = nil,
                fields: [String: JSONValue]? = nil, ts: String, dev: String, seq: Int) {
        self.op = op; self.id = id; self.field = field; self.value = value
        self.base = base; self.parent = parent; self.file = file; self.fields = fields
        self.ts = ts; self.dev = dev; self.seq = seq
    }

    /// Identity of an operation, and the form of `base`: "dev:seq".
    public var key: String { "\(dev):\(seq)" }

    public var stamp: Stamp { Stamp(ts: ts, dev: dev, seq: seq) }

    /// Total order of operations (§5).
    public static func ordered(_ a: Op, _ b: Op) -> Bool {
        if a.ts != b.ts { return a.ts < b.ts }
        if a.dev != b.dev { return a.dev < b.dev }
        return a.seq < b.seq
    }

    enum CodingKeys: String, CodingKey {
        case v, op, id, field, value, base, parent, file, fields, ts, dev, seq
    }

    struct Unsupported: Error {}

    /// Decodes a v2 operation; throws for anything else (unknown version or kind,
    /// missing or mistyped keys). See §2.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        guard try c.decode(Int.self, forKey: .v) == Op.version else { throw Unsupported() }
        op = try c.decode(Kind.self, forKey: .op)
        id = try c.decode(String.self, forKey: .id)
        ts = try c.decode(String.self, forKey: .ts)
        dev = try c.decode(String.self, forKey: .dev)
        seq = try c.decode(Int.self, forKey: .seq)
        guard seq > 0, OpTime.milliseconds(ts) != nil else { throw Unsupported() }
        field = try? c.decodeIfPresent(String.self, forKey: .field)
        if op == .set && field == nil { throw Unsupported() }
        if c.contains(.value) {
            value = try c.decode(JSONValue.self, forKey: .value)
        }
        base = try? c.decodeIfPresent(String.self, forKey: .base)
        parent = try? c.decodeIfPresent(String.self, forKey: .parent)
        file = try? c.decodeIfPresent(String.self, forKey: .file)
        fields = try? c.decodeIfPresent([String: JSONValue].self, forKey: .fields)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(Op.version, forKey: .v)
        try c.encode(op, forKey: .op)
        try c.encode(id, forKey: .id)
        switch op {
        case .create:
            try c.encode(JSONValue.optionalString(parent), forKey: .parent)
            try c.encode(file ?? TaskNode.defaultFile, forKey: .file)
            try c.encode(fields ?? [:], forKey: .fields)
        case .set:
            try c.encode(field ?? "", forKey: .field)
            try c.encode(value ?? .null, forKey: .value)
            if field == "body" {
                try c.encode(JSONValue.optionalString(base), forKey: .base)
            }
        case .move:
            try c.encode(JSONValue.optionalString(parent), forKey: .parent)
            try c.encode(file ?? TaskNode.defaultFile, forKey: .file)
        }
        try c.encode(ts, forKey: .ts)
        try c.encode(dev, forKey: .dev)
        try c.encode(seq, forKey: .seq)
    }
}

/// Position of an operation in the total order; identifies the op that set a field.
public struct Stamp: Hashable, Sendable, Codable {
    public var ts: String
    public var dev: String
    public var seq: Int

    public init(ts: String, dev: String, seq: Int) { self.ts = ts; self.dev = dev; self.seq = seq }

    public var key: String { "\(dev):\(seq)" }
    public var date: Date? { OpTime.date(ts) }
    /// The device name part of the writer.
    public var deviceName: String { Writer.deviceName(of: dev) }
}

/// An operation before it gets its writer, sequence number and time.
public struct OpDraft: Hashable, Sendable {
    public var op: Op.Kind
    public var id: String
    public var field: String?
    public var value: JSONValue?
    public var base: String?
    public var parent: String?
    public var file: String?
    public var fields: [String: JSONValue]?

    public init(op: Op.Kind, id: String, field: String? = nil, value: JSONValue? = nil,
                base: String? = nil, parent: String? = nil, file: String? = nil,
                fields: [String: JSONValue]? = nil) {
        self.op = op; self.id = id; self.field = field; self.value = value
        self.base = base; self.parent = parent; self.file = file; self.fields = fields
    }

    public static func set(_ id: String, _ field: String, _ value: JSONValue, base: String? = nil) -> OpDraft {
        OpDraft(op: .set, id: id, field: field, value: value, base: base)
    }

    public func stamped(ts: String, dev: String, seq: Int) -> Op {
        Op(op: op, id: id, field: field, value: value, base: base, parent: parent,
           file: file, fields: fields, ts: ts, dev: dev, seq: seq)
    }
}

/// Writer ids and log file names (§1).
public enum Writer {
    /// Device names: 1 to 64 of A-Z a-z 0-9 _ -.
    public static func isValidDeviceName(_ s: String) -> Bool {
        (1...64).contains(s.count) && s.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_" || $0 == "-") }
    }

    static func isValidInstall(_ s: Substring) -> Bool {
        (6...16).contains(s.count) && s.allSatisfy { $0.isASCII && ($0.isLowercase || $0.isNumber) }
    }

    /// A new writer id for `device`, with a random install id.
    public static func make(device: String) -> String {
        let chars = Array("abcdefghijklmnopqrstuvwxyz0123456789")
        var rng = SystemRandomNumberGenerator()
        return device + "@" + String((0..<8).map { _ in chars[Int(rng.next() % UInt64(chars.count))] })
    }

    public static func deviceName(of writer: String) -> String {
        writer.split(separator: "@", maxSplits: 1).first.map(String.init) ?? writer
    }

    /// The log file an operation of `writer` with timestamp `ts` belongs to.
    public static func fileName(writer: String, ts: String) -> String {
        "\(writer).\(ts.prefix(7)).jsonl"
    }

    /// The writer of a log file name, or nil if the name is not a log file.
    public static func writer(ofFile name: String) -> String? {
        guard name.hasSuffix(".jsonl") else { return nil }
        let parts = name.dropLast(6).split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 2 else { return nil }
        let w = parts[0].split(separator: "@", omittingEmptySubsequences: false)
        let month = Array(parts[1].utf8)
        guard w.count == 2, isValidDeviceName(String(w[0])), isValidInstall(w[1]),
              month.count == 7, month[4] == UInt8(ascii: "-"),
              month.enumerated().allSatisfy({ $0.offset == 4 || (48...57).contains($0.element) })
        else { return nil }
        return String(parts[0])
    }
}
