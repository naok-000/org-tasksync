import Foundation
import TaskSyncCore

/// One file of spec/vectors/, read from the repository, not a copy.
struct Vector {
    struct Expected: Equatable {
        let task: String
        let field: String
        let shown: JSONValue
        let conflict: Bool
        let others: [JSONValue]
    }

    let name: String
    let events: [Event]
    let expected: [Expected]

    /// spec/vectors/ in the repository this file is in: five levels up from
    /// this file's directory is the repository root.
    static let directory: URL = {
        var url = URL(fileURLWithPath: #filePath)
        for _ in 0..<5 { url.deleteLastPathComponent() }
        return url.appendingPathComponent("spec/vectors")
    }()

    static func all() throws -> [Vector] {
        let files = try FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: nil
        ).filter { $0.pathExtension == "json" }.sorted { $0.path < $1.path }
        return try files.map(Vector.init(file:))
    }

    static func named(_ name: String) throws -> Vector {
        try Vector(file: directory.appendingPathComponent(name))
    }

    init(file: URL) throws {
        let name = file.lastPathComponent
        self.name = name
        let text = try String(contentsOf: file, encoding: .utf8)
        guard case .object(let o) = try JSONValue(parsing: text),
            case .array(let evs)? = o["events"], case .array(let exp)? = o["expected"]
        else { throw VectorError(message: "\(name) is not a vector file") }
        events = try evs.map(Event.init(json:))
        expected = try exp.map { item in
            guard case .object(let x) = item, case .string(let task)? = x["task"],
                case .string(let field)? = x["field"], let shown = x["shown"],
                case .bool(let conflict)? = x["conflict"], case .array(let others)? = x["others"]
            else { throw VectorError(message: "\(name) has a bad expected entry") }
            return Expected(
                task: task, field: field, shown: shown, conflict: conflict, others: others)
        }
    }
}

struct VectorError: Error { let message: String }
