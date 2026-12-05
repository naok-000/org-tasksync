import Foundation

/// The fields of a heading (§3.2).  A new case stops the switches over it
/// without a default from compiling; `TaskActions.create` and the views are
/// updated by hand.
public enum Field: String, CaseIterable, Sendable {
    case title, todo, priority, tags, scheduled, deadline, body, properties, archived
}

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

    /// Whether two ops under one (dev, seq) are the same (§3): numbers count by
    /// value, as the Emacs package compares them.
    public func sameContent(as other: Op) -> Bool {
        func canonical(_ o: Op) -> Op {
            var c = o
            c.value = o.value?.canonical
            c.fields = o.fields?.mapValues(\.canonical)
            return c
        }
        return canonical(self) == canonical(other)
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

    /// Whether a parsed JSON object is a v2 operation with values of the right types
    /// (§2). The Emacs package applies the same rules.
    public static func isValid(_ o: [String: JSONValue]) -> Bool {
        func stringOrNull(_ k: String) -> Bool {
            switch o[k] {
            case nil, .null?, .string?: return true
            default: return false
            }
        }
        guard o["v"]?.integral == version,
              let kind = o["op"]?.stringValue.flatMap(Kind.init(rawValue:)),
              o["id"]?.stringValue != nil, o["dev"]?.stringValue != nil,
              let seq = o["seq"]?.integral, seq > 0,
              let ts = o["ts"]?.stringValue, OpTime.milliseconds(ts) != nil,
              stringOrNull("parent"), stringOrNull("base"), stringOrNull("field")
        else { return false }
        switch o["file"] {
        case nil, .null?: break
        case .string(let f)?: guard isValidFile(f) else { return false }
        default: return false
        }
        switch kind {
        case .set:
            guard let field = o["field"]?.stringValue else { return false }
            return isValidValue(field, o["value"] ?? .null)
        case .create:
            guard case .object(let fields)? = o["fields"] ?? .object([:]) else { return false }
            return fields.allSatisfy { isValidValue($0.key, $0.value) }
        case .move:
            return true
        }
    }

    /// The operation in a JSON object from a log, or nil when `isValid` rejects it.
    public init?(json o: [String: JSONValue]) {
        guard Op.isValid(o),
              let kind = o["op"]?.stringValue.flatMap(Kind.init(rawValue:)),
              let id = o["id"]?.stringValue, let ts = o["ts"]?.stringValue,
              let dev = o["dev"]?.stringValue, let seq = o["seq"]?.integral
        else { return nil }
        self.init(op: kind, id: id, field: o["field"]?.stringValue, value: o["value"],
                  base: o["base"]?.stringValue, parent: o["parent"]?.stringValue,
                  file: o["file"]?.stringValue, fields: o["fields"]?.objectValue,
                  ts: ts, dev: dev, seq: seq)
    }

    /// Whether `value` has the type `field` needs (§3.2).
    public static func isValidValue(_ field: String, _ value: JSONValue) -> Bool {
        func strings(_ v: JSONValue?) -> Bool {
            guard case .array(let a)? = v else { return false }
            return a.allSatisfy { $0.stringValue != nil }
        }
        guard let f = Field(rawValue: field) else {
            if field == "keywords" {
                guard case .object(let o) = value else { return false }
                return strings(o["active"]) && strings(o["done"])
            }
            return true
        }
        switch f {
        case .title, .body: return value.stringValue != nil
        case .todo, .priority, .scheduled, .deadline: return value == .null || value.stringValue != nil
        case .tags: return strings(value)
        case .properties:
            guard case .object(let o) = value else { return false }
            return o.values.allSatisfy { $0.stringValue != nil }
        case .archived: return value.boolValue != nil
        }
    }

    /// A file name in a log: relative, inside the org directory, ending in .org (§3.1).
    public static func isValidFile(_ f: String) -> Bool {
        f.hasSuffix(".org") && !f.hasPrefix("/") && !f.hasPrefix("~")
            && !f.contains("\\") && !f.contains("\0")
            && !f.split(separator: "/", omittingEmptySubsequences: false).contains { $0 == ".." || $0 == "." }
    }

    /// Decodes an operation without checking it, as stored by this app: lines
    /// from a log go through `init?(json:)`.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        op = try c.decode(Kind.self, forKey: .op)
        id = try c.decode(String.self, forKey: .id)
        ts = try c.decode(String.self, forKey: .ts)
        dev = try c.decode(String.self, forKey: .dev)
        guard let s = try c.decode(JSONValue.self, forKey: .seq).integral else { throw Unsupported() }
        seq = s
        field = try c.decodeIfPresent(String.self, forKey: .field)
        if c.contains(.value) { value = try c.decode(JSONValue.self, forKey: .value) }  // keeps null as .null
        base = try c.decodeIfPresent(String.self, forKey: .base)
        parent = try c.decodeIfPresent(String.self, forKey: .parent)
        file = try c.decodeIfPresent(String.self, forKey: .file)
        fields = try c.decodeIfPresent([String: JSONValue].self, forKey: .fields)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(Op.version, forKey: .v)
        try c.encode(op, forKey: .op)
        try c.encode(id, forKey: .id)
        switch op {
        case .create:
            try c.encode(JSONValue.optionalString(parent), forKey: .parent)
            try c.encode(file ?? TaskNode.inboxFile, forKey: .file)
            try c.encode(fields ?? [:], forKey: .fields)
        case .set:
            try c.encode(field ?? "", forKey: .field)
            try c.encode(value ?? .null, forKey: .value)
            if field == "body" {
                try c.encode(JSONValue.optionalString(base), forKey: .base)
            }
        case .move:
            try c.encode(JSONValue.optionalString(parent), forKey: .parent)
            try c.encode(file ?? TaskNode.inboxFile, forKey: .file)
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

    public static func set(_ id: String, _ field: Field, _ value: JSONValue, base: String? = nil) -> OpDraft {
        OpDraft(op: .set, id: id, field: field.rawValue, value: value, base: base)
    }

    /// A set of a field that is not a heading field, such as `conflict:KEY`.
    public static func set(_ id: String, other field: String, _ value: JSONValue) -> OpDraft {
        OpDraft(op: .set, id: id, field: field, value: value)
    }

    public func numbered(ts: String, dev: String, seq: Int) -> Op {
        Op(op: op, id: id, field: field, value: value, base: base, parent: parent,
           file: file, fields: fields, ts: ts, dev: dev, seq: seq)
    }
}
