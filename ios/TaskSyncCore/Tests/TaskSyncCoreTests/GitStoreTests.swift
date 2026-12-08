import CLibgit2
import Foundation
import XCTest

@testable import TaskSyncCore
@testable import TaskSyncGit

/// The folder libgit2 reads its global, XDG and system git config from during
/// the tests, so the machine's own settings (`init.defaultBranch`, say) cannot
/// change what they do. It holds no config unless a test writes one.
let isolatedGitConfigDirectory: URL = {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("org-tasksync-gitconfig-\(UUID().uuidString)")
    try! FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
}()

func isolateLibgit2Config() {
    _ = git_libgit2_init()
    for level in [GIT_CONFIG_LEVEL_SYSTEM, GIT_CONFIG_LEVEL_XDG, GIT_CONFIG_LEVEL_GLOBAL, GIT_CONFIG_LEVEL_PROGRAMDATA] {
        precondition(
            tasksync_set_config_search_path(Int32(level.rawValue), isolatedGitConfigDirectory.path) == 0)
    }
}

/// The list of emacs/test/org-tasksync-store-test.el, against bare
/// repositories made with the flake's git and local file URLs. HTTPS and its
/// credential callback are not exercised.
final class GitStoreTests: XCTestCase {
    static let allTests = [
        ("testEmptyStoreListsNothing", testEmptyStoreListsNothing),
        ("testEventAddedByOneDeviceIsListedByAnother", testEventAddedByOneDeviceIsListedByAnother),
        ("testAddingTwiceMakesOneLineAndOneCommit", testAddingTwiceMakesOneLineAndOneCommit),
        ("testBothDevicesCommitBeforePushing", testBothDevicesCommitBeforePushing),
        ("testRejectedFiveTimesFailsAndLeavesNoLocalCommit", testRejectedFiveTimesFailsAndLeavesNoLocalCommit),
        ("testRewrittenHistoryThrowsAndKeepsThePreviousCommit", testRewrittenHistoryThrowsAndKeepsThePreviousCommit),
        ("testADeletedDeviceFileIsRefused", testADeletedDeviceFileIsRefused),
        ("testAFileWithoutAFinalNewlineKeepsBothEdits", testAFileWithoutAFinalNewlineKeepsBothEdits),
        ("testUnparseableLinesAreSkipped", testUnparseableLinesAreSkipped),
        ("testVersionsNameStoreStates", testVersionsNameStoreStates),
        ("testFailedPushLeavesNoLocalCommit", testFailedPushLeavesNoLocalCommit),
        ("testFailedFirstPushLeavesAnEmptyClone", testFailedFirstPushLeavesAnEmptyClone),
        ("testDeletingTheCloneIsHarmless", testDeletingTheCloneIsHarmless),
        ("testEmptyRemoteGetsItsFirstCommitOnMainWhateverTheGlobalConfigSays", testEmptyRemoteGetsItsFirstCommitOnMainWhateverTheGlobalConfigSays),
        ("testRemoteWithAnotherDefaultBranchIsUsedAsIs", testRemoteWithAnotherDefaultBranchIsUsedAsIs),
        ("testWhatTheSwiftStoreWritesIsWhatEmacsReads", testWhatTheSwiftStoreWritesIsWhatEmacsReads),
        ("testABareRepositoryMadeByTheStoreIsASharedRemote", testABareRepositoryMadeByTheStoreIsASharedRemote),
    ]

    var root: URL!
    var remote: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("org-tasksync-test-\(UUID().uuidString)")
        remote = root.appendingPathComponent("remote.git")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try git(root, "init", "--quiet", "--bare", "-b", "main", remote.path)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: root)
    }

    // MARK: Helpers

    /// Runs git in `dir` and returns its standard output; fails the test on error.
    @discardableResult
    func git(_ dir: URL, _ args: String...) throws -> String {
        try gitResult(dir, args).out
    }

    func gitResult(_ dir: URL, _ args: [String]) throws -> (status: Int32, out: String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        p.arguments = ["git"] + args
        p.currentDirectoryURL = dir
        p.environment = ProcessInfo.processInfo.environment.merging([
            "GIT_CONFIG_GLOBAL": "/dev/null", "GIT_CONFIG_NOSYSTEM": "1",
            "GIT_AUTHOR_NAME": "t", "GIT_AUTHOR_EMAIL": "t@example.com",
            "GIT_COMMITTER_NAME": "t", "GIT_COMMITTER_EMAIL": "t@example.com",
        ]) { $1 }
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = Pipe()
        try p.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return (p.terminationStatus, String(decoding: data, as: UTF8.self))
    }

    /// The store of `device`, its clone next to the remote.
    func store(_ device: String) throws -> GitStore {
        try GitStore(
            directory: root.appendingPathComponent("clone-\(device)"),
            url: remote.absoluteString, device: device)
    }

    func clone(_ device: String) -> URL { root.appendingPathComponent("clone-\(device)") }

    func event(_ n: Int, _ device: String) throws -> Event {
        try Event(
            line: "{\"id\":\"id-\(n)\",\"task\":\"t\",\"field\":\"title\",\"value\":\"v\(n)\","
                + "\"replaces\":[],\"at\":\"2026-12-06T01:15:00.\(String(format: "%03d", n))Z\","
                + "\"device\":\"\(device)\"}")
    }

    func ids(_ events: [Event]) -> [String] { events.map(\.id).sorted() }

    func remoteCommits() throws -> Int {
        Int(try git(remote, "rev-list", "--count", "main").trimmingCharacters(in: .whitespacesAndNewlines))!
    }

    func remoteFile(_ name: String) throws -> String { try git(remote, "show", "main:\(name)") }

    // MARK: Tests

    func testABareRepositoryMadeByTheStoreIsASharedRemote() throws {
        let made = root.appendingPathComponent("made/remote.git")
        try GitStore.createBareRepository(at: made)
        let a = try GitStore(
            directory: clone("a2"), url: made.absoluteString, device: "a")
        let b = try GitStore(
            directory: clone("b2"), url: made.absoluteString, device: "b")
        let e = try event(1, "a")
        _ = try a.add([e])
        XCTAssertEqual(ids(try b.list().events), ["id-1"])
        XCTAssertEqual(try git(made, "rev-parse", "--abbrev-ref", "HEAD").trimmingCharacters(in: .whitespacesAndNewlines), "main")
    }

    func testEmptyStoreListsNothing() throws {
        let a = try store("a")
        let (events, version) = try a.list()
        XCTAssertEqual(events, [])
        XCTAssertEqual(version, "")
        XCTAssertEqual(try a.at(""), [])
    }

    func testEventAddedByOneDeviceIsListedByAnother() throws {
        let a = try store("a"), b = try store("b")
        _ = try a.add([event(1, "a")])
        XCTAssertEqual(ids(try b.list().events), ["id-1"])
    }

    func testAddingTwiceMakesOneLineAndOneCommit() throws {
        let a = try store("a")
        let events = [try event(1, "a"), try event(2, "a")]
        let v1 = try a.add(events)
        let v2 = try a.add(events)
        XCTAssertEqual(v1, v2)
        XCTAssertEqual(try remoteCommits(), 1)
        XCTAssertEqual(try remoteFile("a.jsonl").split(separator: "\n").count, 2)
    }

    func testBothDevicesCommitBeforePushing() throws {
        let a = try store("a"), b = try store("b")
        _ = try a.add([event(0, "a")])
        _ = try b.list()
        // B has committed, then A pushes, then B's push is rejected.
        b.beforePush = { attempt in
            if attempt == 1 { _ = try a.add([try self.event(1, "a")]) }
        }
        _ = try b.add([event(2, "b")])
        XCTAssertEqual(ids(try a.list().events), ["id-0", "id-1", "id-2"])
        XCTAssertEqual(ids(try b.list().events), ["id-0", "id-1", "id-2"])
        XCTAssertEqual(try remoteCommits(), 3)
    }

    func testRejectedFiveTimesFailsAndLeavesNoLocalCommit() throws {
        let a = try store("a"), b = try store("b")
        _ = try a.add([event(0, "a")])
        _ = try b.list()
        var n = 10
        b.beforePush = { _ in
            n += 1
            _ = try a.add([try self.event(n, "a")])
        }
        XCTAssertThrowsError(try b.add([event(2, "b")]))
        XCTAssertEqual(
            try git(clone("b"), "rev-parse", "refs/heads/main"),
            try git(clone("b"), "rev-parse", "refs/remotes/origin/main"))
        b.beforePush = nil
        XCTAssertFalse(ids(try b.list().events).contains("id-2"))
    }

    func testRewrittenHistoryThrowsAndKeepsThePreviousCommit() throws {
        let a = try store("a"), b = try store("b")
        let v1 = try a.add([event(1, "a")])
        let v2 = try a.add([event(2, "a")])
        _ = try b.list()
        try git(remote, "update-ref", "refs/heads/main", v1)  // a force-push to v1

        XCTAssertThrowsError(try b.list()) { error in
            let rewritten = error as? StoreRewritten
            XCTAssertEqual(rewritten?.file, "a.jsonl")
            XCTAssertEqual(rewritten?.disappeared, false)
        }
        XCTAssertEqual(try git(clone("b"), "rev-parse", "refs/remotes/origin/main").trimmingCharacters(in: .whitespacesAndNewlines), v2)
        XCTAssertEqual(ids(try b.at(v2)), ["id-1", "id-2"])
        XCTAssertThrowsError(try b.list())
    }

    /// DESIGN 5.1: a device file that disappears from the store is refused,
    /// like a rewritten one, and the previous commit is kept.
    func testADeletedDeviceFileIsRefused() throws {
        let a = try store("a"), b = try store("b")
        let v1 = try a.add([event(1, "a")])
        XCTAssertEqual(ids(try b.list().events), ["id-1"])
        let c = root.appendingPathComponent("worktree")
        try git(root, "clone", "--quiet", remote.path, c.path)
        try git(c, "rm", "--quiet", "a.jsonl")
        try git(c, "commit", "--quiet", "-m", "delete a.jsonl")
        try git(c, "push", "--quiet", "origin", "main")

        XCTAssertThrowsError(try b.list()) { error in
            let rewritten = error as? StoreRewritten
            XCTAssertEqual(rewritten?.file, "a.jsonl")
            XCTAssertEqual(rewritten?.disappeared, true)
        }
        XCTAssertEqual(
            try git(clone("b"), "rev-parse", "refs/remotes/origin/main").trimmingCharacters(in: .whitespacesAndNewlines), v1)
        XCTAssertEqual(ids(try b.at(v1)), ["id-1"])
    }

    /// A device file another tool left without its last newline: the next
    /// event must start a line of its own, or both would be skipped.
    func testAFileWithoutAFinalNewlineKeepsBothEdits() throws {
        let b = try store("b")
        let c = root.appendingPathComponent("worktree")
        try git(root, "clone", "--quiet", remote.path, c.path)
        try git(c, "checkout", "--quiet", "-b", "main")
        try event(1, "a").line.write(
            to: c.appendingPathComponent("a.jsonl"), atomically: true, encoding: .utf8)
        try git(c, "add", "a.jsonl")
        try git(c, "commit", "--quiet", "-m", "no final newline")
        try git(c, "push", "--quiet", "origin", "main")

        let a = try store("a")
        _ = try a.add([event(2, "a")])
        XCTAssertEqual(ids(try b.list().events), ["id-1", "id-2"])
        XCTAssertEqual(b.skippedLines, 0)
    }

    func testUnparseableLinesAreSkipped() throws {
        let a = try store("a"), b = try store("b")
        _ = try a.add([event(1, "a")])
        let c = root.appendingPathComponent("worktree")
        try git(root, "clone", "--quiet", remote.path, c.path)
        let file = c.appendingPathComponent("a.jsonl")
        let text = try String(contentsOf: file, encoding: .utf8)
        try (text + "not json\n{\"id\":\"x\",\"field\":\"from-the-future\"}\n")
            .write(to: file, atomically: true, encoding: .utf8)
        try git(c, "commit", "--quiet", "-am", "bad lines")
        try git(c, "push", "--quiet", "origin", "main")

        XCTAssertEqual(ids(try b.list().events), ["id-1"])
        XCTAssertEqual(b.skippedLines, 2)
    }

    func testVersionsNameStoreStates() throws {
        let a = try store("a"), b = try store("b")
        let v1 = try a.add([event(1, "a")])
        let v2 = try b.add([event(2, "b")])
        XCTAssertNotEqual(v1, v2)
        XCTAssertEqual(ids(try b.at(v1)), ["id-1"])
        XCTAssertEqual(ids(try b.at(v2)), ["id-1", "id-2"])
        let (events, version) = try a.list()
        XCTAssertEqual(version, v2)
        XCTAssertEqual(events, try a.at(v2))
        XCTAssertThrowsError(try a.at("0123456789abcdef0123456789abcdef01234567"))
        XCTAssertThrowsError(try a.at("--version"))
    }

    func testFailedPushLeavesNoLocalCommit() throws {
        let a = try store("a"), b = try store("b")
        _ = try a.add([event(1, "a")])
        try declinePushes()
        XCTAssertThrowsError(try a.add([event(2, "a")]))
        XCTAssertEqual(
            try git(clone("a"), "rev-parse", "refs/heads/main"),
            try git(clone("a"), "rev-parse", "refs/remotes/origin/main"))
        XCTAssertEqual(ids(try b.list().events), ["id-1"])
        try allowPushes()
        _ = try a.add([event(2, "a")])
        XCTAssertEqual(try remoteCommits(), 2)
        XCTAssertEqual(ids(try b.list().events), ["id-1", "id-2"])
    }

    func testFailedFirstPushLeavesAnEmptyClone() throws {
        let a = try store("a"), b = try store("b")
        try declinePushes()
        XCTAssertThrowsError(try a.add([event(1, "a")]))
        XCTAssertNotEqual(try gitResult(clone("a"), ["rev-parse", "--verify", "--quiet", "refs/heads/main"]).status, 0)
        try allowPushes()
        _ = try a.add([event(1, "a")])
        XCTAssertEqual(ids(try b.list().events), ["id-1"])
    }

    func testDeletingTheCloneIsHarmless() throws {
        let a = try store("a")
        _ = try a.add([event(1, "a")])
        try FileManager.default.removeItem(at: clone("a"))
        let again = try store("a")
        XCTAssertEqual(ids(try again.list().events), ["id-1"])
        _ = try again.add([event(2, "a")])
        XCTAssertEqual(try remoteFile("a.jsonl").split(separator: "\n").count, 2)
    }

    /// A device set up before anyone pushed gets an unborn local branch named
    /// by the machine's `init.defaultBranch`; the store must still use `main`.
    func testEmptyRemoteGetsItsFirstCommitOnMainWhateverTheGlobalConfigSays() throws {
        let config = isolatedGitConfigDirectory.appendingPathComponent(".gitconfig")
        try "[init]\n\tdefaultBranch = master\n".write(to: config, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: config) }

        let a = try store("a"), b = try store("b")
        _ = try a.add([event(1, "a")])
        XCTAssertEqual(try remoteCommits(), 1)
        XCTAssertNotEqual(try gitResult(remote, ["rev-parse", "--verify", "--quiet", "refs/heads/master"]).status, 0)
        XCTAssertEqual(ids(try b.list().events), ["id-1"])
        _ = try b.add([event(2, "b")])
        XCTAssertEqual(ids(try a.list().events), ["id-1", "id-2"])
    }

    /// The remote's HEAD wins over `main`.
    func testRemoteWithAnotherDefaultBranchIsUsedAsIs() throws {
        let other = root.appendingPathComponent("trunk.git")
        try git(root, "init", "--quiet", "--bare", "-b", "trunk", other.path)
        let c = root.appendingPathComponent("worktree")
        try git(root, "clone", "--quiet", other.path, c.path)
        try git(c, "commit", "--quiet", "--allow-empty", "-m", "first")
        try git(c, "push", "--quiet", "origin", "trunk")

        let a = try GitStore(
            directory: clone("a"), url: other.absoluteString, device: "a")
        _ = try a.add([event(1, "a")])
        XCTAssertEqual(try git(other, "rev-list", "--count", "trunk").trimmingCharacters(in: .whitespacesAndNewlines), "2")
        XCTAssertNotEqual(try gitResult(other, ["rev-parse", "--verify", "--quiet", "refs/heads/main"]).status, 0)
        let b = try GitStore(directory: clone("b"), url: other.absoluteString, device: "b")
        XCTAssertEqual(ids(try b.list().events), ["id-1"])
    }

    /// Emacs reads the repository the way `git show` and the shared event
    /// format do, so the files must hold exactly `Event.line`, one per line.
    func testWhatTheSwiftStoreWritesIsWhatEmacsReads() throws {
        var seen = Set<String>()
        let events = try Vector.all().flatMap(\.events).filter { seen.insert($0.id).inserted }
        XCTAssertGreaterThan(events.count, 10)
        let a = try store("a")
        _ = try a.add(events)
        XCTAssertEqual(try remoteFile("a.jsonl"), events.map { $0.line + "\n" }.joined())
        XCTAssertEqual(try store("b").list().events, events)
    }

    // MARK: Failure injection

    /// libgit2 pushes to a local path itself, without running the remote's
    /// hooks, so a remote that cannot be written to stands for any failure
    /// other than a rejection.
    func declinePushes() throws { try setPermissions(0o555, 0o444) }

    func allowPushes() throws { try setPermissions(0o755, 0o644) }

    func setPermissions(_ directories: Int, _ files: Int) throws {
        let fm = FileManager.default
        var paths = [remote.path]
        paths += (fm.enumerator(atPath: remote.path)?.allObjects as? [String] ?? []).map {
            remote.appendingPathComponent($0).path
        }
        for path in paths {
            var isDirectory: ObjCBool = false
            fm.fileExists(atPath: path, isDirectory: &isDirectory)
            try fm.setAttributes(
                [.posixPermissions: isDirectory.boolValue ? directories : files], ofItemAtPath: path)
        }
    }
}
