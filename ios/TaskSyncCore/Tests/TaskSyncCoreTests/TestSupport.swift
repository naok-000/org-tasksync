import XCTest
@testable import TaskSyncCore

/// Shared test vectors live in <repo>/testdata and are also used by the Emacs tests.
func testdata(_ name: String) throws -> [String: JSONValue] {
    let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()  // TaskSyncCoreTests
        .deletingLastPathComponent()  // Tests
        .deletingLastPathComponent()  // TaskSyncCore
        .deletingLastPathComponent()  // ios
        .deletingLastPathComponent()  // repository root
    let data = try Data(contentsOf: root.appendingPathComponent("testdata/\(name)"))
    return try JSONDecoder().decode([String: JSONValue].self, from: data)
}

/// MemoryTransport whose put() takes a while, like a slow network.
actor SlowPutTransport: LogTransport {
    private let inner = MemoryTransport()

    func list() async throws -> [RemoteFile] { try await inner.list() }
    func fetch(_ file: RemoteFile) async throws -> Data { try await inner.fetch(file) }
    func put(name: String, content: Data, sha: String?) async throws -> String {
        try await Task.sleep(nanoseconds: 300_000_000)
        return try await inner.put(name: name, content: content, sha: sha)
    }
    func delete(name: String, sha: String) async throws { try await inner.delete(name: name, sha: sha) }
}

/// A transport over a local directory, standing in for the GitHub repository.
struct DirectoryTransport: LogTransport {
    var directory: URL

    func sha(_ data: Data) -> String {
        var h: UInt64 = 0xcbf29ce484222325
        for b in data { h = (h ^ UInt64(b)) &* 0x100000001b3 }
        return String(h, radix: 16)
    }

    func list() async throws -> [RemoteFile] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        return try names.filter { Writer.writer(ofFile: $0) != nil || Snapshot.writer(ofFile: $0) != nil }
            .sorted().map {
            RemoteFile(name: $0, sha: sha(try Data(contentsOf: directory.appendingPathComponent($0))))
        }
    }

    func fetch(_ file: RemoteFile) async throws -> Data {
        try Data(contentsOf: directory.appendingPathComponent(file.name))
    }

    func put(name: String, content: Data, sha expected: String?) async throws -> String {
        let url = directory.appendingPathComponent(name)
        let current = try? Data(contentsOf: url)
        guard current.map(sha) == expected else { throw TransportError.conflict }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try content.write(to: url, options: .atomic)
        return sha(content)
    }

    func delete(name: String, sha expected: String) async throws {
        let url = directory.appendingPathComponent(name)
        guard let current = try? Data(contentsOf: url) else { return }
        guard sha(current) == expected else { throw TransportError.conflict }
        try FileManager.default.removeItem(at: url)
    }
}

/// Writes a snapshot the way the Emacs package does (the app itself writes none).
enum TestSnapshotWriter {
    static func json(_ s: Stamp?, created: Stamp?) -> [JSONValue] {
        guard let s else { return [] }
        if s.key == created?.key { return [] }
        return [.string(s.ts), .string(s.dev), .int(s.seq), .string(s.op.rawValue)]
    }

    static func text(_ state: TaskState, writer: String) -> String {
        var lines: [JSONValue] = []
        let covers = state.coverage.filter { $0.value > 0 }.mapValues { JSONValue.int($0) }
        lines.append(.object(["v": .int(3), "snapshot": .string(writer), "covers": .object(covers),
                              "max_ts": .string(state.maxTs ?? ""), "nodes": .int(state.nodes.count)]))
        for node in state.nodes.values.sorted(by: { $0.id < $1.id }) {
            let c = node.createdStamp
            var o: [String: JSONValue] = ["id": .string(node.id)]
            if let c { o["created"] = .array(json(c, created: nil)) }
            if let p = node.placeStamp {
                o["parent"] = .optionalString(node.parent)
                o["file"] = .optionalString(node.file)
                o["placed"] = .array(json(p, created: c))
            }
            var fields: [String: JSONValue] = [:]
            for (f, s) in node.stamps { fields[f] = .array([node.json(f)] + json(s, created: c)) }
            o["fields"] = .object(fields)
            if let b = node.bodyCreate { o["body_create"] = .array(json(b, created: c)) }
            if !node.candidates.isEmpty {
                o["conflicts"] = .array(node.candidates.map { .array([.string($0.value)] + json($0.stamp, created: c)) })
            }
            let acks = node.acks.filter { key in
                guard key != node.bodyKey, let i = key.lastIndex(of: ":"), let seq = Int(key[key.index(after: i)...])
                else { return true }
                return seq > state.coverage[String(key[..<i]), default: 0]
            }
            if !acks.isEmpty { o["acks"] = .strings(acks.sorted()) }
            lines.append(.object(o))
        }
        return lines.map { String(decoding: try! JSONEncoder().encode($0), as: UTF8.self) + "\n" }.joined()
    }
}

/// Check `state` against an "expect" object of testdata/.
func checkExpect(_ name: String, _ state: TaskState, _ expect: JSONValue,
                 file: StaticString = #filePath, line: UInt = #line) {
    for (id, expected) in expect.objectValue! {
        guard let node = state.nodes[id] else { XCTFail("\(name): missing \(id)", file: file, line: line); continue }
        for (key, value) in expected.objectValue! {
            let msg = "\(name) / \(id) / \(key)"
            switch key {
            case "created": XCTAssertEqual(node.created, value.boolValue, msg, file: file, line: line)
            case "parent": XCTAssertEqual(node.parent, value.stringValue, msg, file: file, line: line)
            case "file": XCTAssertEqual(node.file, value.stringValue, msg, file: file, line: line)
            case "effective_parent":
                XCTAssertEqual(state.effectiveParent(of: id), value.stringValue, msg, file: file, line: line)
            case "effective_file":
                XCTAssertEqual(state.effectiveFile(of: id), value.stringValue, msg, file: file, line: line)
            case "effective_archived":
                XCTAssertEqual(state.isEffectivelyArchived(id), value.boolValue, msg, file: file, line: line)
            case "conflicts":
                XCTAssertEqual(node.conflicts.map(\.value), value.arrayValue!.compactMap { $0.stringValue },
                               msg, file: file, line: line)
            default:
                var probe = TaskNode(id: id)
                probe.set(key, value, stamp: Stamp(ts: "", dev: "", seq: 0), base: nil)
                XCTAssertEqual(node.json(key), probe.json(key), msg, file: file, line: line)
            }
        }
    }
}

func ops(_ v: JSONValue) throws -> [Op] {
    try JSONDecoder().decode([Op].self, from: JSONEncoder().encode(v))
}
