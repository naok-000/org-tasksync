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

## App logic

Everything the screens need, as plain Swift that tests run without a screen. It lives in the package, so it builds and tests on macOS without Xcode.

### Local state

DESIGN section 6.2: the app's own storage is a source of truth for edits the store has not accepted.

- `LocalState(directory:)` keeps two files in the app's storage: `pending.jsonl`, the events made on this device that the store has not accepted yet, and `cache.jsonl` plus `cache-version`, the events and version from the last successful `list`. The cache may be deleted at any time; pending events may not.
- The app shows the picked view of cache plus pending, so an edit shows at once, offline included.

### Sync

- `SyncEngine(store:local:)`, `sync()`: `add` the pending events if any; when `add` returns, remove exactly those events from `pending.jsonl`; then `list` and replace the cache. A failure leaves pending as it was and throws. Pending events already carry their IDs, so an `add` repeated after a crash between `add` and the removal keeps nothing twice.

### Edits

`TaskEditor`, over the current picked state, turns each user action of VISION goal 5 into events. Every event made for a field lists in `replaces` all of that field's current candidates, because the app shows every side of a conflict.

- Change the TODO keyword, set or clear SCHEDULED and DEADLINE, edit the title and the body, change tags and priority.
- Capture a new task, at the top level of a file or as a child of a task: a new task ID and one event per field, replacing nothing.
- Archive a task: an `archived` event for the task and for each descendant (DESIGN section 8). Un-archive: the task alone.
- Move a task under another task or to the top level of a file, never under its own descendant.
- Resolve a conflict by choosing one of the candidates' values: an event with that value replacing every candidate.

The TODO keywords the app offers are a setting, by default `TODO`, `DONE`, `CANCELLED`.

### Views

- Agenda: active tasks with a SCHEDULED or DEADLINE date, ordered by that date, the earlier of the two when both are set, then by title. Org timestamps are parsed for their date and time; a repeater or warning cookie is kept in the text and ignored for ordering.
- Outline: the tree of active tasks from `parent`, after the loop rule, children in a stable order.
- Archived: archived tasks, for un-archiving.
- Conflicts: each conflicting field of a task, with every candidate's value, device and time.

## Screens

SwiftUI, following Apple's Human Interface Guidelines with system components only, so the app looks like an iPhone app and new screens slot in without a design system of its own. Screens only display the app logic's views and call `TaskEditor` and `SyncEngine`; they hold no rules of their own.

### Package split

`TaskSyncCore` stays pure (events, picking, loops, local state, sync, editor, views) and builds for iOS without libgit2. `TaskSyncGit` holds `GitStore` and the libgit2 system library. The app depends on `TaskSyncCore` now and on `TaskSyncGit` once libgit2 is built for iOS.

### App

- `ios/App/`: an XcodeGen `project.yml`, so no `.xcodeproj` is committed; app target `OrgTaskSync`, iOS 17 or later, iPhone only.
- `AppModel` (`@Observable`) owns `LocalState`, `SyncEngine` and `TaskEditor` and exposes the views. A launch argument `-demo` starts it on an in-memory store seeded with sample tasks, which the screenshots and UI tests use.
- A tab bar: Agenda, Tasks, Settings.
  - Agenda: sections Overdue, Today, Tomorrow, then by date; each row shows the TODO keyword, title, tags and time, with swipe actions for the next TODO keyword and Archive. Pull to refresh runs a sync.
  - Tasks: the outline by file, with disclosure for children, and an Archived entry at the end for un-archiving.
  - Task detail: title, TODO keyword, priority, tags, SCHEDULED and DEADLINE with clear buttons, body, Move, Add child, Archive. A conflicting field shows a banner listing every candidate's value, device and time, with a button to keep each one.
  - Capture: a sheet from a toolbar button on Agenda and Tasks, with title, place (file or parent), TODO keyword and dates.
  - Settings: the store address and device name, the number of edits not yet sent, and the last sync time. The access token and the real store come with libgit2.

### Screenshots

A UI test target opens every screen above in demo mode, captures each as an attachment, and CI exports the attachments from the result bundle and uploads them, one PNG per screen, in light and dark appearance.

## Changes accepted

- Swift git store (commit `43d2535`): the clone is bare and each commit is built on the fetched commit, so moving onto a new remote head is making the commit again; an empty store's version is `""` and `at("")` is empty; `at` throws for an unknown version, where Emacs returns nil, so the app must treat that like a file without a version; the skipped-line count is a `skippedLines` property; the build passes the nix libgit2 through `CPATH` and `LIBGIT2_LIB` because SwiftPM's pkg-config lookup fails in the nix shell. HTTPS and the iOS build are untested until the Xcode phase. Accepted by the lead after review.
- App logic (commits `b878647` to `b2aeedd`, rebased): after a successful `add`, `sync()` writes the accepted events into the cache before removing them from pending, so a failed `list` right after cannot hide them; `capture` takes the keyword from the caller and the device name defaults to `iphone`; setting the value a field already shows, with one candidate, makes no event; an unknown task, a keyword outside the setting, or a tag with whitespace or `:` is refused; a pending line that fails to parse throws, while a damaged cache is rebuilt. The agenda keeps DONE tasks for the screen to filter and orders by date, untimed first, then title and ID; outline roots go by file then title, children by title then ID; an active task under an archived or unknown parent is a root. Accepted by the lead after review.
- Store branch (commits on `fix/store-branch`): CI on a clean runner showed libgit2 naming a fresh clone's branch after the machine's `init.defaultBranch`; `GitStore` now follows the remote's default branch, or `main` on an empty remote, as DESIGN 5.1 says, and tests point libgit2's config search paths at an empty folder. The Emacs store also switches a clone of an empty remote to `main`. Accepted by the lead after review.
- Screens (branch `ios/screens`, final CI run https://github.com/naok-000/org-tasksync/actions/runs/47639885463): the package declares iOS 17 so Xcode can build `TaskSyncCore` for iOS; a `-appearance light|dark` launch argument makes screenshots deterministic, since the simulator's appearance setting had no effect; the Agenda hides DONE and CANCELLED tasks; the swipe action sets the next keyword in the list and none after the last; without `-demo` there is no store yet, and Settings keeps the address and device name without using them; sync runs on the main thread, fine for the demo, to move off it with the real store; the Xcode project uses Swift 5 language mode and builds unsigned, without an app icon. Edits through the UI, larger Dynamic Type sizes, the real store and signing are not yet tested. Screenshots reviewed by the lead. Accepted by the lead after review.
