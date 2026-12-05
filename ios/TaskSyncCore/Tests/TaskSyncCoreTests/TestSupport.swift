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

/// A cipher that only opens what it sealed with the same key. Like ChaChaPoly,
/// it seals the same line to other bytes each time.
struct KeyedCipher: LineCipher {
    var key: UInt8
    func seal(_ plaintext: Data) throws -> Data {
        Data([key, UInt8.random(in: 0...255)]) + Data(plaintext.map { $0 ^ key })
    }
    func open(_ sealed: Data) throws -> Data {
        guard sealed.first == key else { throw CipherError.authenticationFailed }
        return Data(sealed.dropFirst(2).map { $0 ^ key })
    }
}

@MainActor
final class Flag {
    var value = false
}

/// MemoryTransport whose first put() stores the file but loses the reply.
actor LosingReply: LogTransport {
    let inner = MemoryTransport()
    var lose = true
    func list() async throws -> [RemoteFile] { try await inner.list() }
    func fetch(_ file: RemoteFile) async throws -> Data { try await inner.fetch(file) }
    func put(name: String, content: Data, sha: String?) async throws -> String {
        let sha = try await inner.put(name: name, content: content, sha: sha)
        if lose { lose = false; throw URLError(.networkConnectionLost) }
        return sha
    }
}

/// MemoryTransport whose first put() fails with HTTP `status` after `delay`.
/// With `stores` it stores the file first, as a 502 after GitHub committed may.
actor RejectingPut: LogTransport {
    let inner = MemoryTransport()
    let status: Int
    let stores: Bool
    let delay: UInt64
    var reject = true
    init(status: Int = 403, stores: Bool = false, delay: UInt64 = 0) {
        self.status = status; self.stores = stores; self.delay = delay
    }
    func list() async throws -> [RemoteFile] { try await inner.list() }
    func fetch(_ file: RemoteFile) async throws -> Data { try await inner.fetch(file) }
    func put(name: String, content: Data, sha: String?) async throws -> String {
        guard reject else { return try await inner.put(name: name, content: content, sha: sha) }
        reject = false
        if delay > 0 { try await Task.sleep(nanoseconds: delay) }
        if stores { _ = try await inner.put(name: name, content: content, sha: sha) }
        throw TransportError.http(status, "rejected")
    }
}
