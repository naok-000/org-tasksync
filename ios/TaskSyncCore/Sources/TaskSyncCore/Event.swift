/// Why a line is not an event.
public struct BadEvent: Error, Equatable, CustomStringConvertible {
    public let message: String
    public var description: String { "Bad org-tasksync event: \(message)" }
}

/// When an edit was made: UTC as `YYYY-MM-DDTHH:MM:SS.sssZ`, so that
/// comparing two as strings compares the times.
public struct EventTime: Equatable {
    public let text: String

    public init?(_ text: String) {
        let b = Array(text.utf8)
        guard b.count == 24 else { return nil }
        // Digit positions; the rest must be these separators.
        let separators: [Int: UInt8] = [
            4: UInt8(ascii: "-"), 7: UInt8(ascii: "-"), 10: UInt8(ascii: "T"),
            13: UInt8(ascii: ":"), 16: UInt8(ascii: ":"), 19: UInt8(ascii: "."),
            23: UInt8(ascii: "Z"),
        ]
        for i in 0..<24 {
            if let s = separators[i] {
                guard b[i] == s else { return nil }
            } else {
                guard (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(b[i]) else { return nil }
            }
        }
        func num(_ r: Range<Int>) -> Int { r.reduce(0) { $0 * 10 + Int(b[$1] - UInt8(ascii: "0")) } }
        let year = num(0..<4), month = num(5..<7), day = num(8..<10)
        guard (1...12).contains(month) else { return nil }
        let leap = year % 4 == 0 && (year % 100 != 0 || year % 400 == 0)
        let days = [31, leap ? 29 : 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31][month - 1]
        guard (1...days).contains(day), num(11..<13) < 24, num(14..<16) < 60,
            num(17..<19) < 60
        else { return nil }
        self.text = text
    }
}

/// One edit to one field of one task (DESIGN section 2). Parsing is the
/// only place that validates; everything else trusts an `Event`.
public struct Event: Equatable {
    public let id: String
    public let task: String
    public let value: FieldValue
    public let replaces: [String]
    public let at: EventTime
    public let device: String

    public var field: Field { value.field }

    public init(
        id: String, task: String, value: FieldValue, replaces: [String],
        at: EventTime, device: String
    ) {
        self.id = id
        self.task = task
        self.value = value
        self.replaces = replaces
        self.at = at
        self.device = device
    }

    /// Parses one line of JSON. Unknown keys are ignored.
    public init(line: String) throws {
        let json: JSONValue
        do {
            json = try JSONValue(parsing: line)
        } catch {
            throw BadEvent(message: "not valid JSON: \(error)")
        }
        try self.init(json: json)
    }

    public init(json: JSONValue) throws {
        guard case .object(let o) = json else { throw BadEvent(message: "not a JSON object") }
        func string(_ key: String) throws -> String {
            guard let v = o[key] else { throw BadEvent(message: "missing key `\(key)`") }
            guard case .string(let s) = v else {
                throw BadEvent(message: "key `\(key)` is not a string")
            }
            return s
        }
        let id = try string("id")
        let task = try string("task")
        let fieldName = try string("field")
        guard let field = Field(rawValue: fieldName) else {
            throw BadEvent(message: "unknown field `\(fieldName)`")
        }
        let atText = try string("at")
        let device = try string("device")
        guard let raw = o["value"] else { throw BadEvent(message: "missing key `value`") }
        guard let rawReplaces = o["replaces"] else {
            throw BadEvent(message: "missing key `replaces`")
        }
        guard let value = field.value(from: raw) else {
            throw BadEvent(message: "value of `\(fieldName)` has the wrong type: \(raw.text)")
        }
        guard let at = EventTime(atText) else {
            throw BadEvent(message: "malformed `at`: \(JSONValue.quoted(atText))")
        }
        guard case .array(let items) = rawReplaces else {
            throw BadEvent(message: "`replaces` is not a list of event IDs")
        }
        var replaces: [String] = []
        for item in items {
            guard case .string(let s) = item else {
                throw BadEvent(message: "`replaces` is not a list of event IDs")
            }
            replaces.append(s)
        }
        self.init(id: id, task: task, value: value, replaces: replaces, at: at, device: device)
    }

    /// The event as one line of JSON, keys in the order of DESIGN section 2.
    public var line: String {
        let q = JSONValue.quoted
        return "{\"id\":\(q(id)),\"task\":\(q(task)),\"field\":\(q(field.rawValue))"
            + ",\"value\":\(value.json.text)"
            + ",\"replaces\":\(JSONValue.array(replaces.map(JSONValue.string)).text)"
            + ",\"at\":\(q(at.text)),\"device\":\(q(device))}"
    }
}
