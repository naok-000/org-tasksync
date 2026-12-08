import CLibgit2
import TaskSyncCore
import Foundation

/// A libgit2 call failed. `message` is libgit2's own.
public struct GitError: Error, CustomStringConvertible {
    public let operation: String
    public let code: Int32
    public let message: String
    public var description: String { "git \(operation) failed (\(code)): \(message)" }
    /// The remote refused the user name or token, or wanted ones we lack.
    public var isAuthentication: Bool { code == GIT_EAUTH.rawValue }
}

/// The store's history lost content, so the fetched commit was not accepted
/// and the previous one is kept (DESIGN section 5.1).
public struct StoreRewritten: Error, CustomStringConvertible {
    public let file: String
    public let disappeared: Bool
    public var description: String {
        "\(file) \(disappeared ? "disappeared" : "lost content") in the store"
    }
}

/// The user name and token that HTTPS remotes ask for. The app keeps the
/// token in the Keychain.
public struct Credentials {
    public let user: String
    public let token: String
    public init(user: String, token: String) {
        self.user = user
        self.token = token
    }
}

/// What the libgit2 callbacks need, passed through their payload pointer.
private final class CallbackState {
    let credentials: Credentials?
    var credentialRequests = 0
    /// Why the server refused a ref in a push, if it did.
    var refused: String?
    init(_ credentials: Credentials?) { self.credentials = credentials }
}

private let libgit2Started: Void = { _ = git_libgit2_init() }()

private func check(_ code: Int32, _ operation: String) throws {
    guard code >= 0 else { throw lastError(code, operation) }
}

private func lastError(_ code: Int32, _ operation: String) -> GitError {
    let message = git_error_last().map { String(cString: $0.pointee.message) } ?? "unknown error"
    return GitError(operation: operation, code: code, message: message)
}

private func credentialCallback(
    out: UnsafeMutablePointer<UnsafeMutablePointer<git_credential>?>?,
    url: UnsafePointer<CChar>?, userFromUrl: UnsafePointer<CChar>?,
    allowed: UInt32, payload: UnsafeMutableRawPointer?
) -> Int32 {
    let state = Unmanaged<CallbackState>.fromOpaque(payload!).takeUnretainedValue()
    state.credentialRequests += 1
    // A wrong token makes libgit2 ask again and again; ask once.
    guard let c = state.credentials, state.credentialRequests == 1,
        allowed & GIT_CREDENTIAL_USERPASS_PLAINTEXT.rawValue != 0
    else { return GIT_EAUTH.rawValue }
    return git_credential_userpass_plaintext_new(out, c.user, c.token)
}

private func pushUpdateCallback(
    ref: UnsafePointer<CChar>?, status: UnsafePointer<CChar>?,
    payload: UnsafeMutableRawPointer?
) -> Int32 {
    if let status {
        Unmanaged<CallbackState>.fromOpaque(payload!).takeUnretainedValue().refused =
            String(cString: status)
    }
    return 0
}

/// The events of a git repository: one `<device>.jsonl` file per device in
/// the root, appended only by its device (DESIGN section 5.1). The clone is a
/// bare repository at `directory`; commits are made directly on the fetched
/// commit, so there is no working tree to keep in step.
public final class GitStore: Store {
    public let directory: URL
    public let url: String
    public let device: String
    private let credentials: Credentials?
    private let repo: OpaquePointer

    /// Lines the last read could not parse and skipped.
    public private(set) var skippedLines = 0

    /// How many times `add` pushes before it gives up.
    public static let pushAttempts = 5

    /// Called with the attempt number just before each push; tests use it to
    /// let another device push first.
    var beforePush: ((Int) throws -> Void)?

    /// Opens the clone at `directory`, cloning `url` there first if it is
    /// missing. `credentials` is nil for local and file URLs.
    public init(directory: URL, url: String, device: String, credentials: Credentials? = nil)
        throws
    {
        _ = libgit2Started
        self.directory = directory
        self.url = url
        self.device = device
        self.credentials = credentials

        var repo: OpaquePointer?
        if git_repository_open_ext(&repo, directory.path, UInt32(GIT_REPOSITORY_OPEN_NO_SEARCH.rawValue), nil) < 0 {
            let state = CallbackState(credentials)
            var options = git_clone_options()
            try check(git_clone_options_init(&options, UInt32(GIT_CLONE_OPTIONS_VERSION)), "clone options")
            options.bare = 1
            options.fetch_opts.callbacks.credentials = credentialCallback
            options.fetch_opts.callbacks.payload = Unmanaged.passUnretained(state).toOpaque()
            try withExtendedLifetime(state) {
                try check(git_clone(&repo, url, directory.path, &options), "clone \(url)")
            }
        }
        self.repo = repo!
    }

    deinit { git_repository_free(repo) }

    /// Makes an empty bare repository on branch `main` at `directory`, for the
    /// UI tests, which need a store the simulator can reach.
    public static func createBareRepository(at directory: URL) throws {
        _ = libgit2Started
        var options = git_repository_init_options()
        try check(
            git_repository_init_options_init(&options, UInt32(GIT_REPOSITORY_INIT_OPTIONS_VERSION)),
            "init options")
        options.flags = GIT_REPOSITORY_INIT_BARE.rawValue | GIT_REPOSITORY_INIT_MKPATH.rawValue
        var repo: OpaquePointer?
        try "main".withCString { head in
            options.initial_head = head
            try check(git_repository_init_ext(&repo, directory.path, &options), "init \(directory.path)")
        }
        git_repository_free(repo)
    }

    // MARK: Store

    public func list() throws -> (events: [Event], version: String) {
        try pull()
        guard let head = try remoteHead() else { return ([], "") }
        defer { git_commit_free(head) }
        return (try events(in: head), Self.hex(git_commit_id(head)))
    }

    public func at(_ version: String) throws -> [Event] {
        if version.isEmpty { return [] }
        var oid = git_oid()
        guard version.utf8.count == 40, git_oid_fromstr(&oid, version) == 0 else {
            throw GitError(operation: "at", code: -1, message: "\(version) is not a version")
        }
        var commit: OpaquePointer?
        try check(git_commit_lookup(&commit, repo, &oid), "find version \(version)")
        defer { git_commit_free(commit) }
        return try events(in: commit!)
    }

    public func add(_ events: [Event]) throws -> String {
        let (have, version) = try list()
        var seen = Set(have.map(\.id))
        let new = events.filter { seen.insert($0.id).inserted }
        if new.isEmpty { return version }

        let branch = try branchName()
        do {
            for attempt in 1...Self.pushAttempts {
                let commit = try commitOnRemoteHead(new, branch: branch)
                try beforePush?(attempt)
                if try push(branch: branch) {
                    var oid = commit
                    try setRef(remoteRef(branch), to: &oid)
                    return Self.hex(&oid)
                }
                if attempt < Self.pushAttempts { try pull() }
            }
            throw GitError(
                operation: "push", code: Int32(GIT_ENONFASTFORWARD.rawValue),
                message: "rejected \(Self.pushAttempts) times")
        } catch {
            try? drop(branch: branch)
            throw error
        }
    }

    // MARK: Fetching

    /// Fetches, and accepts the new remote head only if every .jsonl file
    /// only grew; otherwise puts the previous one back and throws.
    private func pull() throws {
        let oldBranch = try branchName()
        let old = try commit(named: remoteRef(oldBranch))
        defer { git_commit_free(old) }

        var remote: OpaquePointer?
        try check(git_remote_lookup(&remote, repo, "origin"), "find origin")
        defer { git_remote_free(remote) }
        let state = CallbackState(credentials)
        var options = git_fetch_options()
        try check(git_fetch_options_init(&options, UInt32(GIT_FETCH_OPTIONS_VERSION)), "fetch options")
        options.callbacks.credentials = credentialCallback
        options.callbacks.payload = Unmanaged.passUnretained(state).toOpaque()
        try withExtendedLifetime(state) {
            try check(git_remote_fetch(remote, nil, &options, nil), "fetch")
        }

        // The branch is the remote's default, whatever the clone's own HEAD
        // says: a clone of an empty remote names its unborn branch after the
        // machine's init.defaultBranch.
        let branch = try defaultBranch(of: remote)
        if branch != oldBranch {
            try check(git_repository_set_head(repo, "refs/heads/\(branch)"), "switch to \(branch)")
        }

        let ref = remoteRef(branch)
        guard branch == oldBranch, let old, let new = try commit(named: ref) else { return }
        defer { git_commit_free(new) }
        do {
            try checkGrew(from: old, to: new)
        } catch {
            var oid = git_commit_id(old).pointee
            try setRef(ref, to: &oid)
            throw error
        }
    }

    /// The branch the remote's HEAD names, or `main` if it has no commits yet.
    /// Valid after a fetch, which leaves the remote's refs known.
    private func defaultBranch(of remote: OpaquePointer?) throws -> String {
        var buffer = git_buf()
        defer { git_buf_dispose(&buffer) }
        let code = git_remote_default_branch(&buffer, remote)
        if code == GIT_ENOTFOUND.rawValue { return "main" }
        try check(code, "read the remote's default branch")
        return String(cString: buffer.ptr).replacingOccurrences(of: "refs/heads/", with: "")
    }

    /// Every .jsonl file of `old` starts `new`'s file of the same name.
    private func checkGrew(from old: OpaquePointer, to new: OpaquePointer) throws {
        let oldTree = try tree(of: old), newTree = try tree(of: new)
        defer { git_tree_free(oldTree); git_tree_free(newTree) }
        for i in 0..<git_tree_entrycount(oldTree) {
            let name = String(cString: git_tree_entry_name(git_tree_entry_byindex(oldTree, i)))
            guard name.hasSuffix(".jsonl") else { continue }
            let before = try blob(named: name, in: oldTree)!
            guard let after = try blob(named: name, in: newTree) else {
                throw StoreRewritten(file: name, disappeared: true)
            }
            guard after.starts(with: before) else {
                throw StoreRewritten(file: name, disappeared: false)
            }
        }
    }

    // MARK: Writing

    /// Commits `new` appended to this device's file, on top of the remote
    /// head, and points the local branch at it.
    private func commitOnRemoteHead(_ new: [Event], branch: String) throws -> git_oid {
        let parent = try remoteHead()
        defer { git_commit_free(parent) }
        let parentTree = try parent.map { try tree(of: $0) }
        defer { git_tree_free(parentTree) }

        let file = "\(device).jsonl"
        var content = try parentTree.flatMap { try blob(named: file, in: $0) } ?? Data()
        if let last = content.last, last != UInt8(ascii: "\n") { content.append(UInt8(ascii: "\n")) }
        for e in new { content.append(Data((e.line + "\n").utf8)) }

        var blobOid = git_oid()
        try content.withUnsafeBytes {
            try check(git_blob_create_from_buffer(&blobOid, repo, $0.baseAddress, $0.count), "write blob")
        }
        var builder: OpaquePointer?
        try check(git_treebuilder_new(&builder, repo, parentTree), "tree builder")
        defer { git_treebuilder_free(builder) }
        try check(git_treebuilder_insert(nil, builder, file, &blobOid, GIT_FILEMODE_BLOB), "insert \(file)")
        var treeOid = git_oid()
        try check(git_treebuilder_write(&treeOid, builder), "write tree")
        var newTree: OpaquePointer?
        try check(git_tree_lookup(&newTree, repo, &treeOid), "find tree")
        defer { git_tree_free(newTree) }

        var signature: UnsafeMutablePointer<git_signature>?
        try check(git_signature_now(&signature, device, "\(device)@org-tasksync.invalid"), "signature")
        defer { git_signature_free(signature) }
        var parents: [OpaquePointer?] = [parent].filter { $0 != nil }
        var commitOid = git_oid()
        try check(
            git_commit_create(
                &commitOid, repo, nil, signature, signature, nil,
                "Add \(new.count) event(s) from \(device)", newTree, parents.count, &parents),
            "commit")
        try setRef("refs/heads/\(branch)", to: &commitOid)
        return commitOid
    }

    /// Pushes the local branch. False if another device pushed first; throws
    /// for any other failure.
    private func push(branch: String) throws -> Bool {
        var remote: OpaquePointer?
        try check(git_remote_lookup(&remote, repo, "origin"), "find origin")
        defer { git_remote_free(remote) }
        let state = CallbackState(credentials)
        var options = git_push_options()
        try check(git_push_options_init(&options, UInt32(GIT_PUSH_OPTIONS_VERSION)), "push options")
        options.callbacks.credentials = credentialCallback
        options.callbacks.push_update_reference = pushUpdateCallback
        options.callbacks.payload = Unmanaged.passUnretained(state).toOpaque()

        let spec = strdup("refs/heads/\(branch):refs/heads/\(branch)")
        defer { free(spec) }
        var specs = [spec]
        let code = withExtendedLifetime(state) {
            specs.withUnsafeMutableBufferPointer { buffer in
                var refspecs = git_strarray(strings: buffer.baseAddress, count: 1)
                return git_remote_push(remote, &refspecs, &options)
            }
        }
        if code == GIT_ENONFASTFORWARD.rawValue { return false }
        try check(code, "push")
        if let refused = state.refused {
            if refused.contains("fast-forward") || refused.contains("fetch first") { return false }
            throw GitError(operation: "push", code: -1, message: refused)
        }
        return true
    }

    /// Puts the local branch back to the remote head, so the clone holds no
    /// commit the remote lacks.
    private func drop(branch: String) throws {
        let ref = "refs/heads/\(branch)"
        if let head = try remoteHead() {
            defer { git_commit_free(head) }
            var oid = git_commit_id(head).pointee
            try setRef(ref, to: &oid)
        } else {
            var reference: OpaquePointer?
            if git_reference_lookup(&reference, repo, ref) == 0 {
                defer { git_reference_free(reference) }
                try check(git_reference_delete(reference), "delete \(ref)")
            }
        }
    }

    // MARK: Reading

    private func events(in commit: OpaquePointer) throws -> [Event] {
        let tree = try tree(of: commit)
        defer { git_tree_free(tree) }
        var seen = Set<String>()
        var events: [Event] = []
        var skipped = 0
        for i in 0..<git_tree_entrycount(tree) {
            let name = String(cString: git_tree_entry_name(git_tree_entry_byindex(tree, i)))
            guard name.hasSuffix(".jsonl"), let data = try blob(named: name, in: tree) else { continue }
            let text = String(decoding: data, as: UTF8.self)
            for line in text.split(separator: "\n", omittingEmptySubsequences: true) {
                guard let event = try? Event(line: String(line)) else {
                    skipped += 1
                    continue
                }
                if seen.insert(event.id).inserted { events.append(event) }
            }
        }
        skippedLines = skipped
        return events
    }

    private func branchName() throws -> String {
        var head: OpaquePointer?
        try check(git_reference_lookup(&head, repo, "HEAD"), "read HEAD")
        defer { git_reference_free(head) }
        guard let target = git_reference_symbolic_target(head) else {
            throw GitError(operation: "read HEAD", code: -1, message: "HEAD is not on a branch")
        }
        return String(cString: target).replacingOccurrences(of: "refs/heads/", with: "")
    }

    private func remoteRef(_ branch: String) -> String { "refs/remotes/origin/\(branch)" }

    private func remoteHead() throws -> OpaquePointer? {
        try commit(named: remoteRef(try branchName()))
    }

    /// The commit a reference names, or nil if there is no such reference.
    private func commit(named ref: String) throws -> OpaquePointer? {
        var reference: OpaquePointer?
        let code = git_reference_lookup(&reference, repo, ref)
        if code == GIT_ENOTFOUND.rawValue { return nil }
        try check(code, "find \(ref)")
        defer { git_reference_free(reference) }
        var commit: OpaquePointer?
        try check(git_commit_lookup(&commit, repo, git_reference_target(reference)), "find commit of \(ref)")
        return commit
    }

    private func setRef(_ name: String, to oid: inout git_oid) throws {
        var reference: OpaquePointer?
        try check(git_reference_create(&reference, repo, name, &oid, 1, nil), "update \(name)")
        git_reference_free(reference)
    }

    private func tree(of commit: OpaquePointer) throws -> OpaquePointer {
        var tree: OpaquePointer?
        try check(git_commit_tree(&tree, commit), "read tree")
        return tree!
    }

    /// The content of the file `name` in the root of `tree`, or nil if absent.
    private func blob(named name: String, in tree: OpaquePointer) throws -> Data? {
        guard let entry = git_tree_entry_byname(tree, name) else { return nil }
        var blob: OpaquePointer?
        try check(git_blob_lookup(&blob, repo, git_tree_entry_id(entry)), "read \(name)")
        defer { git_blob_free(blob) }
        return Data(bytes: git_blob_rawcontent(blob), count: Int(git_blob_rawsize(blob)))
    }

    private static func hex(_ oid: UnsafePointer<git_oid>!) -> String {
        var buffer = [CChar](repeating: 0, count: 41)
        git_oid_tostr(&buffer, 41, oid)
        return String(cString: buffer)
    }
}
