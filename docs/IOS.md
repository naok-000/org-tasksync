# IOS: shape of the Swift side

This is the implementation sketch for the iPhone side of `docs/DESIGN.md`. Workers build against it, and a change to the shape is recorded here with who accepted it.

The Swift package `ios/TaskSyncCore/` holds everything below the screens. It builds and tests on macOS through the repository flake without Xcode (`scripts/test-swift.sh`); the app itself will need Xcode.

## Store

DESIGN section 5, the same interface as the Emacs store.

```swift
public protocol Store {
    func list() throws -> (events: [Event], version: String)
    func add(_ events: [Event]) throws -> String   // the new version; on failure nothing was kept
    func at(_ version: String) throws -> [Event]
}
```

- `GitStore` implements it with libgit2 through a SwiftPM system library target. On macOS libgit2 comes from nixpkgs through the flake; the iOS build of libgit2 comes with the Xcode phase.
- `GitStore(directory:url:device:credentials:)`: the clone directory is owned by the caller (the app passes a folder in its cache container) and is cloned if missing. `credentials` is nil for local and file URLs; for HTTPS it supplies a user name and token, which the app keeps in the Keychain.
- Behaviour is DESIGN section 5.1, as `emacs/org-tasksync-store.el` implements it: one `<device>.jsonl` per device, appended only by its device; a version is the commit the remote branch points at; `list` fetches and checks that every file only grew and none disappeared, keeping the previous commit and throwing if not; `add` appends, commits and pushes, retrying a push rejected because another device pushed first up to 5 times after moving its commit onto the new remote head, and on any other failure drops the local commit and throws; `at` reads every file at that commit. Lines that fail to parse are skipped and counted.
