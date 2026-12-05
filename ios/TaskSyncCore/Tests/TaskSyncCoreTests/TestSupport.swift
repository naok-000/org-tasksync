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

/// MemoryTransport whose list() takes a while, like a slow network.
actor SlowListTransport: LogTransport {
    let inner = MemoryTransport()

    func list() async throws -> [RemoteFile] {
        try await Task.sleep(nanoseconds: 300_000_000)
        return try await inner.list()
    }
    func fetch(_ file: RemoteFile) async throws -> Data { try await inner.fetch(file) }
    func put(name: String, content: Data, sha: String?) async throws -> String {
        try await inner.put(name: name, content: content, sha: sha)
    }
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
        return try names.filter { Writer.writer(ofFile: $0) != nil }.sorted().map {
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
}
