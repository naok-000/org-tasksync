import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

public struct RemoteFile: Hashable, Sendable {
    public var name: String   // e.g. "mac@k3f9qa.2026-12.jsonl"
    public var sha: String

    public init(name: String, sha: String) { self.name = name; self.sha = sha }

    /// The writer, or nil if this is not a log file (§1).
    public var writer: String? { Writer.writer(ofFile: name) }
}

public enum TransportError: LocalizedError {
    case http(Int, String)
    case conflict
    /// Our own log file has lines this install did not write.
    case writerInUse
    case invalidResponse
    case notConfigured

    public var errorDescription: String? {
        switch self {
        case .http(401, _): return "GitHub の認証に失敗しました（トークンを確認してください）"
        case .http(403, let m): return "GitHub へのアクセスが拒否されました: \(m)"
        case .http(404, _): return "リポジトリまたはブランチが見つかりません"
        case .http(let code, let m): return "GitHub のエラー (\(code)): \(m)"
        case .conflict: return "ほかの書き込みと衝突しました。もう一度同期してください"
        case .writerInUse: return "この端末のログに、この端末が書いていない行があります。同じ ID で書いている端末がほかにあります"
        case .invalidResponse: return "GitHub から想定外の応答がありました"
        case .notConfigured: return "転送方法が設定されていません"
        }
    }
}

/// Moves log files. Each writer only writes its own files.
public protocol LogTransport: Sendable {
    func list() async throws -> [RemoteFile]
    func fetch(_ file: RemoteFile) async throws -> Data
    /// Replace the content of `name`. `sha` is the version being replaced (nil for a new file).
    /// Returns the new version.
    func put(name: String, content: Data, sha: String?) async throws -> String
}

/// Uses a (private) GitHub repository as a plain file store through the REST API.
public struct GitHubTransport: LogTransport {
    public var owner: String
    public var repo: String
    public var branch: String
    public var directory: String
    public var token: String
    public var session: URLSession

    public init(owner: String, repo: String, branch: String = "main", directory: String = "log",
                token: String, session: URLSession = .shared) {
        self.owner = owner
        self.repo = repo
        self.branch = branch.isEmpty ? "main" : branch
        let trimmed = directory.trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
        self.directory = trimmed.isEmpty ? "log" : trimmed
        self.token = token
        self.session = session
    }

    func url(_ path: String, query: [URLQueryItem] = []) -> URL {
        var c = URLComponents()
        c.scheme = "https"
        c.host = "api.github.com"
        c.percentEncodedPath = "/repos/\(owner)/\(repo)/contents/" + path
            .split(separator: "/")
            .map { $0.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? String($0) }
            .joined(separator: "/")
        c.queryItems = query.isEmpty ? nil : query
        return c.url!
    }

    func repositoryURL(_ path: String = "") -> URL {
        var c = URLComponents()
        c.scheme = "https"
        c.host = "api.github.com"
        c.path = "/repos/\(owner)/\(repo)" + (path.isEmpty ? "" : "/" + path)
        return c.url!
    }

    func request(_ url: URL, method: String = "GET", accept: String = "application/vnd.github+json") -> URLRequest {
        var r = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
        r.httpMethod = method
        r.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        r.setValue(accept, forHTTPHeaderField: "Accept")
        r.setValue("2022-11-28", forHTTPHeaderField: "X-GitHub-Api-Version")
        r.setValue("OrgTaskSync", forHTTPHeaderField: "User-Agent")
        return r
    }

    func send(_ r: URLRequest) async throws -> (Data, Int) {
        let (data, response) = try await session.data(for: r)
        guard let http = response as? HTTPURLResponse else { throw TransportError.invalidResponse }
        return (data, http.statusCode)
    }

    static func message(_ data: Data) -> String {
        (try? JSONDecoder().decode([String: JSONValue].self, from: data))?["message"]?.stringValue
            ?? String(decoding: data.prefix(200), as: UTF8.self)
    }

    public func list() async throws -> [RemoteFile] {
        let (data, status) = try await send(request(url(directory, query: [URLQueryItem(name: "ref", value: branch)])))
        if status == 404 {
            // GitHub also answers 404 for a private repository the token cannot
            // read, and for a branch that does not exist
            guard try await send(request(repositoryURL())).1 == 200 else {
                throw TransportError.http(404, Self.message(data))
            }
            let branchStatus = try await send(request(repositoryURL("branches/\(branch)"))).1
            if branchStatus == 200 { return [] }  // no log directory yet
            // An empty repository has no branch yet; its first PUT creates it
            guard try await send(request(repositoryURL("commits"))).1 == 409 else {
                throw TransportError.http(404, "branch \(branch) not found")
            }
            return []
        }
        guard status == 200 else { throw TransportError.http(status, Self.message(data)) }
        struct Item: Decodable { var name: String; var sha: String; var type: String }
        guard let items = try? JSONDecoder().decode([Item].self, from: data) else {
            throw TransportError.invalidResponse
        }
        return items.filter { $0.type == "file" && Writer.writer(ofFile: $0.name) != nil }
            .map { RemoteFile(name: $0.name, sha: $0.sha) }
    }

    public func fetch(_ file: RemoteFile) async throws -> Data {
        let (data, status) = try await send(request(url("\(directory)/\(file.name)",
                                                        query: [URLQueryItem(name: "ref", value: branch)]),
                                                    accept: "application/vnd.github.raw+json"))
        guard status == 200 else { throw TransportError.http(status, Self.message(data)) }
        return data
    }

    public func put(name: String, content: Data, sha: String?) async throws -> String {
        var r = request(url("\(directory)/\(name)"), method: "PUT")
        var body: [String: JSONValue] = [
            "message": .string("org-tasksync: \(Writer.writer(ofFile: name) ?? name)"),
            "content": .string(content.base64EncodedString()),
            "branch": .string(branch),
        ]
        if let sha { body["sha"] = .string(sha) }
        r.httpBody = try JSONEncoder().encode(body)
        r.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let (data, status) = try await send(r)
        // 409: the sha is not the current one.  422 with a message about the sha:
        // the file exists and no sha was given.  Other 422s are real errors.
        if status == 409 || (status == 422 && Self.message(data).localizedCaseInsensitiveContains("sha")) {
            throw TransportError.conflict
        }
        guard status == 200 || status == 201 else { throw TransportError.http(status, Self.message(data)) }
        struct Response: Decodable {
            struct Content: Decodable { var sha: String }
            var content: Content
        }
        guard let res = try? JSONDecoder().decode(Response.self, from: data) else {
            throw TransportError.invalidResponse
        }
        return res.content.sha
    }
}

/// A transport backed by memory (tests and previews).
public actor MemoryTransport: LogTransport {
    private var files: [String: Data] = [:]
    private var version = 0
    private var shas: [String: String] = [:]

    public init() {}

    public func content(of name: String) -> String? {
        files[name].map { String(decoding: $0, as: UTF8.self) }
    }

    public func write(_ name: String, _ text: String) {
        version += 1
        files[name] = Data(text.utf8)
        shas[name] = "v\(version)"
    }

    /// Drop a file, as when the branch is reset to a commit without it.
    public func remove(_ name: String) {
        files[name] = nil
        shas[name] = nil
    }

    public func list() async throws -> [RemoteFile] {
        files.keys.sorted().map { RemoteFile(name: $0, sha: shas[$0]!) }
    }

    public func fetch(_ file: RemoteFile) async throws -> Data {
        guard let d = files[file.name] else { throw TransportError.http(404, "not found") }
        return d
    }

    public func put(name: String, content: Data, sha: String?) async throws -> String {
        guard shas[name] == sha else { throw TransportError.conflict }
        version += 1
        files[name] = content
        shas[name] = "v\(version)"
        return "v\(version)"
    }
}
