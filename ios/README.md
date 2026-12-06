# iOS side

`TaskSyncCore/` is a Swift package with the core rules of `docs/DESIGN.md` sections 2 to 4, the same ones `emacs/` implements: the field registry, events (parsed and validated once from a JSON line, written back with the keys in order), and picking the value to show with its conflicts, and the app logic below. It does not depend on UIKit, SwiftUI or libgit2, and builds for iOS, and it is checked against the shared vectors in `spec/vectors/`, read from the repository.

The app logic below the screens (`docs/IOS.md`, "App logic") is here too, as plain Swift with no UI, so the later SwiftUI screens only display it and call it (below). The screens are in `App/` (below). `GitStore`, the git store of DESIGN section 5.1 on libgit2 (below), is the separate `TaskSyncGit` target of the same package.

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

`GitStore(directory:url:device:credentials:)` implements `Store` (`docs/IOS.md`) with libgit2, in the `TaskSyncGit` target, reached through the system library target `CLibgit2`. It follows DESIGN section 5.1 as `emacs/org-tasksync-store.el` does, with these differences:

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

## The app

`App/` is the SwiftUI app (`docs/IOS.md`, "Screens"): Agenda, Tasks with Archived, task detail with the conflict banner, the capture sheet, Settings, and a search tab. It depends on `TaskSyncCore` only; `TaskSyncGit` joins once libgit2 is built for iOS. No `.xcodeproj` is committed; `App/project.yml` is the source.

The app targets iOS 26 or later and uses the system's Liquid Glass design through standard components only: the tab bar (with the search tab, minimized when a list scrolls down), navigation bars and toolbars, sheets, and the glass cancel and confirm buttons of the capture sheet. Content rows stay plain, in system colours and text styles, so Dynamic Type, light and dark, and Reduce Transparency work as in system apps. At accessibility text sizes a row puts the agenda's time under the title.

With Xcode 26 and XcodeGen (`brew install xcodegen`):

```sh
cd ios/App
xcodegen generate
open OrgTaskSync.xcodeproj
```

Run the scheme `OrgTaskSync` on an iPhone simulator. To see sample tasks, add the launch argument `-demo` in the scheme (Edit Scheme, Run, Arguments): the app then starts on an in-memory store of demo tasks with a fresh local state, and `-appearance light` or `-appearance dark` pins the colour scheme. Without `-demo` there is no store yet.

The UI tests (`OrgTaskSyncUITests`) open each screen in demo mode, check what it shows and attach a screenshot of it, in light and dark, and the agenda and a task once more at the accessibility text size AX2 (`-UIPreferredContentSizeCategoryName UICTContentSizeCategoryAccessibilityL`):

```sh
xcodebuild test -project OrgTaskSync.xcodeproj -scheme OrgTaskSync \
  -destination 'platform=iOS Simulator,name=iPhone 16e' -resultBundlePath ui.xcresult
./export-screenshots.sh ui.xcresult screenshots
```

CI runs the same in the `ios-app` job on the `macos-26` runner and uploads the PNGs as the `screenshots` artifact (`<screen>-light.png`, `<screen>-dark.png`, `<screen>-accessibility-light.png`), so the screens can be seen without Xcode. `pick-simulator.py` chooses the simulator: the newest iOS runtime, 26 or later, on the iPhone 16e when there is one, because it has the screen of the iPhone 14 (390 by 844 points, with a notch).
