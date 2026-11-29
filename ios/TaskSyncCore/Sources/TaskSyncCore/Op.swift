import Foundation

/// One line of a device log. See docs/protocol.md.
public struct Op: Hashable, Sendable, Codable {
    public enum Kind: String, Sendable, Codable {
        case create, set, move
    }

    public var v: Int
    public var op: Kind
    public var id: String
    public var field: String?
    public var value: JSONValue?
    public var base: String?
    public var parent: String?
    public var file: String?
    public var fields: [String: JSONValue]?
    public var ts: String
    public var dev: String
    public var seq: Int

    public init(op: Kind, id: String, field: String? = nil, value: JSONValue? = nil,
                base: String? = nil, parent: String? = nil, file: String? = nil,
                fields: [String: JSONValue]? = nil, ts: String, dev: String, seq: Int) {
        self.v = 1
        self.op = op; self.id = id; self.field = field; self.value = value
        self.base = base; self.parent = parent; self.file = file; self.fields = fields
        self.ts = OpTime.normalize(ts); self.dev = dev; self.seq = seq
    }

    /// Identity of an operation; the same key means the same operation.
    public var key: String { "\(dev)|\(seq)" }

    /// Total order of operations.
    public var stamp: String { "\(ts)|\(dev)|\(seq)" }

    public static func ordered(_ a: Op, _ b: Op) -> Bool {
        if a.ts != b.ts { return a.ts < b.ts }
        if a.dev != b.dev { return a.dev < b.dev }
        return a.seq < b.seq
    }

    enum CodingKeys: String, CodingKey {
        case v, op, id, field, value, base, parent, file, fields, ts, dev, seq
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        v = try c.decode(Int.self, forKey: .v)
        op = try c.decode(Kind.self, forKey: .op)
        id = try c.decode(String.self, forKey: .id)
        field = try c.decodeIfPresent(String.self, forKey: .field)
        if c.contains(.value) {
            value = try c.decode(JSONValue.self, forKey: .value)
        }
        base = try? c.decodeIfPresent(String.self, forKey: .base)
        parent = try? c.decodeIfPresent(String.self, forKey: .parent)
        file = try? c.decodeIfPresent(String.self, forKey: .file)
        fields = try? c.decodeIfPresent([String: JSONValue].self, forKey: .fields)
        ts = OpTime.normalize(try c.decode(String.self, forKey: .ts))
        dev = try c.decode(String.self, forKey: .dev)
        seq = try c.decode(Int.self, forKey: .seq)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(v, forKey: .v)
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
            try c.encodeIfPresent(file, forKey: .file)
        }
        try c.encode(ts, forKey: .ts)
        try c.encode(dev, forKey: .dev)
        try c.encode(seq, forKey: .seq)
    }
}

/// An operation before it gets its device, sequence number and time.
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
