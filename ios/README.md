# iOS side

`TaskSyncCore/` is a Swift package with the core rules of `docs/DESIGN.md` sections 2 to 4, the same ones `emacs/` implements: the field registry, events (parsed and validated once from a JSON line, written back with the keys in order), and picking the value to show with its conflicts, and `GitStore`, the git store of DESIGN section 5.1 on libgit2 (below). It does not depend on UIKit or SwiftUI, and it is checked against the shared vectors in `spec/vectors/`, read from the repository.

The app logic below the screens (`docs/IOS.md`, "App logic") is here too, as plain Swift with no UI, so the later SwiftUI screens only display it and call it (below). The screens are not here yet and will need Xcode.

## App logic

| Type                                     | What it is                                                                                                                                                                                                  |
| ---------------------------------------- | ----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `TaskID`, `Parent`                       | A task's ID, never empty and never `file:...`; where a task sits, `.file(path)` or `.task(id)`.                                                                                                             |
| `OrgTimestamp`                           | Parses one `<...>` or `[...]` stamp for its date and optional time. Repeaters and warnings are checked for form, kept in `text`, and left out of ordering. `OrgTimestamp(year:month:day:time:)` writes one. |
| `LocalState(directory:)`                 | `pending.jsonl`, `cache.jsonl`, `cache-version` in a directory the caller owns. Each file is replaced by writing a temporary file and renaming it, so a crash keeps the old or the new content.             |
| `TaskModel(events:pendingIDs:)`          | The picked state as `TaskItem`s, and the views: `agenda()`, `outline()`, `archived()`, `conflictList()`. `LocalState.model()` builds it from cache plus pending.                                            |
| `TaskEditor(local:device:todoKeywords:)` | Every user action as events, kept as pending. `device` defaults to `"iphone"`, the keywords to `TODO`, `DONE`, `CANCELLED`.                                                                                 |
| `SyncEngine(store:local:)`               | `sync()`: add pending, drop exactly those from pending, list, replace the cache.                                                                                                                            |

The screens need three calls: `local.model()` to read, a `TaskEditor` method to write, and `SyncEngine.sync()` to exchange. A screen keeps no state of its own.

Choices that `docs/IOS.md` leaves open:

- Edits that change nothing (the shown value, with one candidate) make no event. An edit of a field with several candidates always makes one.
- A task without a `title` or a valid `parent` event, such as one a malformed log leaves half made, is not a task and is not shown.
- Agenda items are the active (not archived) tasks, DONE ones included; the screen filters by `todo`. Order is date, then time (an untimed stamp first), then title, then ID. When SCHEDULED and DEADLINE are the same moment the item is the scheduled one. A stored `scheduled` or `deadline` that is not an org timestamp counts as no date.
- Outline: a task whose parent is archived or unknown is shown as a root, so no active task disappears. Roots are ordered by file, then title; children by title; equal titles by ID (UTF-8 bytes). The outline has no source order to keep.
- `sync()` writes the events the store accepted into the cache before removing them from pending, so a failing `list` never hides an edit.
- `LocalState` is safe to call from several threads; a pending line that does not parse throws, because dropping it would lose an edit.

## The git store

`GitStore(directory:url:device:credentials:)` implements `Store` (`docs/IOS.md`) with libgit2, reached through the system library target `CLibgit2`. It follows DESIGN section 5.1 as `emacs/org-tasksync-store.el` does, with these differences:

- The clone is a bare repository, cloned at `directory` if it is missing. Commits are made directly on the fetched commit, so there is no working tree to keep in step, and "rebase" is making the commit again on the new head.
- An empty store has version `""`. `at("")` returns nothing, and `at` throws for a version it does not know, where Emacs returns nil.
- `skippedLines` counts the lines the last read could not parse.
- A `StoreRewritten` error, not a generic one, reports lost content.

`credentials` (`Credentials(user:token:)`) is answered to libgit2's credential callback once, for HTTPS. The tests use local file URLs, so HTTPS and the callback are not tested. libgit2 pushes to a local path itself without running the remote's hooks, so the push-failure tests make the remote read-only.

On macOS libgit2 comes from nixpkgs through the flake. Its shell sets `CPATH` for the header and `LIBGIT2_LIB` for the library, and the link needs `-Xlinker -L$LIBGIT2_LIB`, because SwiftPM's pkg-config lookup does not work in the nix shell. The iOS build of libgit2 comes with the Xcode phase.

## Run the tests

The tests run on the Mac mini with no Xcode, from the flake's `aarch64-darwin` shell. From any machine that can `ssh naotaro-lab-macmini`:

```sh
scripts/test-swift.sh
```

It copies the repository to `~/org-tasksync-build/` on the Mac mini, runs the tests there with `nix develop`, and exits non-zero if the build or a test fails.

On a Mac where the flake's shell is available, run them directly:

```sh
cd ios/TaskSyncCore && nix develop ../.. -c bash -c 'swift run -Xlinker -L$LIBGIT2_LIB TaskSyncCoreTests'
```

The tests are an executable that calls `XCTMain`, not a `swift test` target, because the nix toolchain cannot run either test framework on macOS 15: `swift test` stops with "XCTest not available; download and install Xcode", and Swift Testing's macro plugin in nixpkgs is built for macOS 26 and does not load. With Xcode, the same test files can move to a regular `.testTarget`.
