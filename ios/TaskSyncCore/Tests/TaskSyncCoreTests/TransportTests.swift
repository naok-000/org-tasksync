import XCTest
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@testable import TaskSyncCore

/// Answers requests from a table of path -> status code.
final class StubProtocol: URLProtocol {
    nonisolated(unsafe) static var statuses: [String: Int] = [:]

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let status = Self.statuses[request.url!.path] ?? 500
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(status == 200 ? "[]".utf8 : #"{"message":"Not Found"}"#.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

final class TransportTests: XCTestCase {
    func transport() -> GitHubTransport {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubProtocol.self]
        return GitHubTransport(owner: "o", repo: "r", token: "t", session: URLSession(configuration: config))
    }

    func testMissingLogDirectoryIsEmpty() async throws {
        StubProtocol.statuses = ["/repos/o/r/contents/log": 404, "/repos/o/r": 200,
                                 "/repos/o/r/branches/main": 200]
        let files = try await transport().list()
        XCTAssertTrue(files.isEmpty)
    }

    func testEmptyRepositoryIsEmpty() async throws {
        StubProtocol.statuses = ["/repos/o/r/contents/log": 404, "/repos/o/r": 200,
                                 "/repos/o/r/branches/main": 404, "/repos/o/r/commits": 409]
        let files = try await transport().list()
        XCTAssertTrue(files.isEmpty)
    }

    func testMissingBranchIsAnError() async throws {
        StubProtocol.statuses = ["/repos/o/r/contents/log": 404, "/repos/o/r": 200,
                                 "/repos/o/r/branches/main": 404, "/repos/o/r/commits": 200]
        do {
            _ = try await transport().list()
            XCTFail("list() succeeded")
        } catch TransportError.http(404, _) {
        }
    }

    /// A token without access to a private repository gets 404, not 403.
    func testInaccessibleRepositoryIsAnError() async throws {
        StubProtocol.statuses = ["/repos/o/r/contents/log": 404, "/repos/o/r": 404]
        do {
            _ = try await transport().list()
            XCTFail("list() succeeded")
        } catch TransportError.http(404, _) {
        }
    }
}
