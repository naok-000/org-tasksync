# iOS side

`TaskSyncCore/` is a Swift package with the core rules of `docs/DESIGN.md` sections 2 to 4, the same ones `emacs/` implements: the field registry, events (parsed and validated once from a JSON line, written back with the keys in order), and picking the value to show with its conflicts, and the app logic below. It does not depend on UIKit, SwiftUI or libgit2, and builds for iOS, and it is checked against the shared vectors in `spec/vectors/`, read from the repository.

The app logic below the screens (`docs/IOS.md`, "App logic") is here too, as plain Swift with no UI, so the later SwiftUI screens only display it and call it (below). The screens are in `App/` (below). `GitStore`, the git store of DESIGN section 5.1 on libgit2 (below), is the separate `TaskSyncGit` target of the same package.

## App logic

| Type                                     | What it is                                                                                                                                                                                                                 |
| ---------------------------------------- | -------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `TaskID`, `Parent`                       | A task's ID, never empty and never `file:...`; where a task sits, `.file(path)` or `.task(id)`.                                                                                                                            |
| `OrgTimestamp`                           | Parses one `<...>` or `[...]` stamp for its date and optional time. Repeaters and warnings are checked for form, kept in `text`, and left out of ordering. `OrgTimestamp(year:month:day:time:)` writes one.                |
| `LocalState(directory:)`                 | `pending.jsonl`, `cache.jsonl`, `cache-version` in a directory the caller owns. Each file is replaced by writing a temporary file and renaming it, so a crash keeps the old or the new content.                            |
| `TaskModel(events:pendingIDs:)`          | The picked state as `TaskItem`s, and the views: `agenda()`, `agendaSections(today:filter:)`, `filterChoices(today:)`, `outline()`, `archived()`, `conflictList()`. `LocalState.model()` builds it from cache plus pending. |
| `CivilDate`                              | A calendar day with its own arithmetic (days, months with Org's overflow, weekday), so dates behave the same on every platform.                                                                                            |
| `TaskEditor(local:device:todoKeywords:)` | Every user action as events, kept as pending, including `complete(_:today:)`, which moves a repeating task to its next date. `device` defaults to `"iphone"`, the keywords to `TODO`, `DONE`, `CANCELLED`.                 |
| `SyncEngine(store:local:)`               | `sync()`: add pending, drop exactly those from pending, list, replace the cache.                                                                                                                                           |

The screens need three calls: `local.model()` to read, a `TaskEditor` method to write, and `SyncEngine.sync()` to exchange. A screen keeps no state of its own.

Choices that `docs/IOS.md` leaves open:

- Edits that change nothing (the shown value, with one candidate) make no event. An edit of a field with several candidates always makes one.
- A task without a `title` or a valid `parent` event, such as one a malformed log leaves half made, is not a task and is not shown.
- `agendaSections` is the home screen: 期限切れ, 今日 (always), each of the next seven days that has tasks, 日付なし (active TODO tasks with no date; a task with no keyword is a note and is left out). DONE, CANCELLED and archived tasks are left out; dated tasks more than seven days away wait until they are near. Within a section: by day, timed tasks by time before untimed ones, priority A, B, C, none, title. The filter is one file (the file of the task's nearest ancestor) and one tag, both must match; tags are the task's own, not inherited. `filterChoices` counts the tasks the agenda can show, whatever the current filter.
- Completing: each SCHEDULED or DEADLINE stamp with a repeater moves, the keyword stays; otherwise DONE. `+1w` adds once; `++1w` adds until after today; `.+1w` adds to today. A day number a month lacks runs over as in Org (Jan 31 `+1m` is Mar 3). Time and warning stay. Hour repeaters (`+4h`) are refused with `unsupportedRepeater`.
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

On macOS libgit2 comes from nixpkgs through the flake. Its shell sets `CPATH` for the header and `LIBGIT2_LIB` for the library, and the link needs `-Xlinker -L$LIBGIT2_LIB`, because SwiftPM's pkg-config lookup does not work in the nix shell.

## Run the tests

Run the tests on Linux, in about ten seconds once built:

```sh
scripts/test-swift.sh
```

It uses the flake's `swift` shell, which has Swift's corelibs Foundation, and exits non-zero if the build or a test fails. `scripts/check.sh` runs it with the other checks that need no Mac.

The app runs on Apple's Foundation, which differs from corelibs in places. To run the same tests against it on the Mac mini, with no Xcode, from any machine that can `ssh naotaro-lab-macmini`:

```sh
scripts/test-swift.sh --mac
```

It copies the repository to `~/org-tasksync-build/` on the Mac mini and runs the tests there from the flake's `aarch64-darwin` shell. The `swift-core` CI job runs them on macOS on every push.

On a Mac where the flake's shell is available, run them directly:

```sh
cd ios/TaskSyncCore && nix develop ../.. -c bash -c 'swift run -Xlinker -L$LIBGIT2_LIB TaskSyncCoreTests'
```

The tests are an executable that calls `XCTMain`, not a `swift test` target, because the nix toolchain cannot run either test framework on macOS 15: `swift test` stops with "XCTest not available; download and install Xcode", and Swift Testing's macro plugin in nixpkgs is built for macOS 26 and does not load. With Xcode, the same test files can move to a regular `.testTarget`.

## The app

`App/` is the SwiftUI app (`docs/IOS.md`, "Screens"): the agenda as the root of a `NavigationStack` with no tab bar, its toolbar (sync status with a badge, filter menu, more menu), filter capsules, the glass quick-add bar and the toast with 元に戻す; the capture sheet; the task detail; ファイル別; アーカイブ; 設定; and the sync sheet. UI text is Japanese, in a String Catalog (`Localizable.xcstrings`, source language ja), so English can be added as another language later; strings with interpolation are not in the catalog yet and fall back to their key. It depends on the `TaskSyncCore` product and compiles `TaskSyncGit/GitStore.swift` itself against libgit2 for iOS (below). No `.xcodeproj` is committed; `App/project.yml` is the source.

The app targets iOS 26 or later. Liquid Glass comes from the standard bars, toolbar, sheets and menus, plus a glass background on the quick-add bar and the toast; rows stay plain, in system colours and text styles, so Dynamic Type, light and dark, and Reduce Transparency work as in system apps. At accessibility text sizes a row puts the time above the title.

The app icon is a circle split into two halves, the computer's and the phone's, with one tick across the gap: two copies, one truth. `App/Icon/render.sh` draws it as SVG in three appearances (default, dark, and tinted, which is grayscale because iOS applies the tint) and renders each to an opaque 1024 px PNG in `OrgTaskSync/Assets.xcassets/AppIcon.appiconset` with resvg and ImageMagick from the flake's nixpkgs. Edit the script and run it again to change the icon; the PNGs are committed so a build needs neither tool.

### libgit2 for iOS

`libgit2/build.sh` downloads libgit2 1.9.1 (pinned, with its SHA-256), builds it with CMake as a static library with `USE_HTTPS=SecureTransport` and no SSH, for `iphoneos` (arm64) and `iphonesimulator` (arm64, x86_64), and writes `libgit2/build/libgit2.xcframework`. Its headers carry a module map named `CLibgit2` with the same shim as the package, so `GitStore.swift` compiles unchanged. It needs macOS with Xcode and cmake, and runs in CI before `xcodegen` (cached on the script's hash and `flake.lock`); run it by hand on a Mac before opening the project. `App/project.yml` compiles `GitStore.swift` as a source of the app and links the xcframework plus `Security`, `CoreFoundation` and `iconv`.

Xcode 26 comes from Apple and `xcode-select -p` must point at it, not at the Command Line Tools. cmake and XcodeGen come from the flake, at the versions CI uses:

```sh
nix shell .#ios-tools -c ios/libgit2/build.sh
cd ios/App
nix shell ../..#ios-tools -c xcodegen generate
open OrgTaskSync.xcodeproj
```

Use `nix shell`, not `nix develop`: the dev shell points `DEVELOPER_DIR` and `SDKROOT` at nix's macOS SDK, where Xcode finds no iOS SDK. An `xcodegen` installed in a nix-darwin or home-manager profile may print `No "base" settings found` and leave the app with no product name (Xcode then reports "Multiple commands produce …/.app"), because the profile does not link `share/xcodegen`, where it looks for its setting presets.

To install on your own iPhone, create `ios/App/Local.xcconfig`, which git ignores, with your team ID (Xcode, Settings, Accounts) and a bundle ID of your own, since `dev.orgtasksync.app` may be taken for a personal team:

```
DEVELOPMENT_TEAM = ABCDE12345
PRODUCT_BUNDLE_IDENTIFIER = dev.orgtasksync.app.yourname
```

`Signing.xcconfig` includes it, so it survives `xcodegen generate`. Then choose the iPhone as the run destination.

Run the scheme `OrgTaskSync` on an iPhone simulator. To see sample tasks, add the launch argument `-demo` in the scheme (Edit Scheme, Run, Arguments): the app then starts on an in-memory store of demo tasks with a fresh local state, `-appearance light` or `-appearance dark` pins the colour scheme, and `-toastSeconds N` keeps a toast on screen for N seconds instead of 4 (the UI tests pass 60, so a slow runner still finds 元に戻す). Without `-demo` the app syncs with the git store in Settings (`-storeURL file:///…`, `-deviceName`, `-storeUser` override them; `-testRemote ID` makes a bare repository in the app's cache to use as the store, `-stateName NAME` picks the local state folder, `-noAutoSync YES` turns off the automatic syncs after an edit and on leaving the app, and `-autoSyncSeconds N` waits N seconds after an edit instead of 3, all for the UI tests).

Tests follow a pyramid. The rules (sections, their order, what the agenda leaves out, filters, repeaters, archive, conflicts) live in `TaskSyncCore` and are tested there, in seconds, on Linux: `scripts/test-swift.sh` from the repository root. The UI tests (`OrgTaskSyncUITests`) only prove that each screen is wired to the core: it shows what the core computed, and a tap reaches the core. They run in Japanese on the demo data in two groups: journey tests (`AgendaTests`, `CaptureTests`, `DetailTests` and so on, one flow each, with a few checks on what the screen shows), and `ScreenshotGenerators`, which are not tests of the app: each reaches one screen in light and dark and attaches a screenshot, and fails only when the screen does not load. The agenda is also shot once at the accessibility text size AX2 (`-UIPreferredContentSizeCategoryName UICTContentSizeCategoryAccessibilityL`). Rows are found by their accessibility identifier (`row.<title>`), and controls and toasts by identifier too, so rewording a label does not fail a test; only the wording `docs/IOS.md` promises is queried as text. An absence check is made only on a list that is fully on screen, for example after filtering, because rows off screen do not exist in the accessibility tree. Run them:

```sh
xcodebuild test -project OrgTaskSync.xcodeproj -scheme OrgTaskSync \
  -destination 'platform=iOS Simulator,name=iPhone 16e' -resultBundlePath ui.xcresult
./export-screenshots.sh ui.xcresult screenshots
```

CI runs the same in the `ios-app` job on the `macos-26` runner and uploads the PNGs as the `screenshots` artifact (`agenda`, `agenda-filter`, `capture`, `task-detail`, `task-detail-conflict`, `files`, `archive`, `sync`, each `-light` and `-dark`, `agenda-accessibility-light.png`, and `home.png`, the home screen with the app icon), so the screens can be seen without Xcode. `pick-simulator.py` chooses the simulator: the newest iOS runtime, 26 or later, on the iPhone 16e when there is one, because it has the screen of the iPhone 14 (390 by 844 points, with a notch).

The GitHub macOS runner sometimes stalls for seconds, so a UI query, a launch or a toast times out in a test that has no defect. CI therefore runs the UI tests with `-retry-tests-on-failure -test-iterations 3`: a failed test runs again, up to three attempts in all, and the job fails only when a test fails all three. A retried test stays visible: `report-retries.py` reads the result bundle (`xcrun xcresulttool get test-results tests`) and, for each test that failed at least once and then passed, adds a `Flaky UI test` warning annotation with the test and its first failure message, and a line in the job summary. When no test needed a retry, the summary says so. A test that keeps showing up there needs fixing, even though the job passes.
