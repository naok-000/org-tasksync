# IOS: shape of the Swift side

This is the implementation sketch for the iPhone side of `docs/DESIGN.md`. Workers build against it, and a change to the shape is recorded here with who accepted it.

The Swift package `ios/TaskSyncCore/` holds everything below the screens. It builds and tests on Linux and on macOS through the repository flake without Xcode (`scripts/test-swift.sh`); the app itself needs Xcode.

## Store

DESIGN section 5, the same interface as the Emacs store.

```swift
public protocol Store {
    func list() throws -> (events: [Event], version: String)
    func add(_ events: [Event]) throws -> String   // the new version; on failure nothing was kept
    func at(_ version: String) throws -> [Event]
}
```

- `GitStore` implements it with libgit2 through a SwiftPM system library target. On macOS libgit2 comes from nixpkgs through the flake. For iOS, `ios/libgit2/build.sh` builds a static `libgit2.xcframework`, and the app compiles `GitStore.swift` itself and links it.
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

`TaskEditor`, over the current picked state, turns each user action of VISION goal 5 into events. Every event made for a field lists in `replaces` all of that field's candidates, because the app shows every side of a conflict: the current ones for a single-field setter, and the ones the user saw for a saved draft or a chosen conflict value. A title with a line break is refused (`EditError.lineBreakInTitle`) wherever a title is written, since an org heading is one line.

- Change the TODO keyword, set or clear SCHEDULED and DEADLINE, edit the title and the body, change tags and priority.
- Capture a new task, at the top level of a file or as a child of a task: a new task ID and one event per field, replacing nothing.
- Archive a task: an `archived` event for the task and for each descendant (DESIGN section 8). Un-archive: the task alone.
- Move a task under another task or to the top level of a file, never under its own descendant.
- Save a `TaskDraft` in one step (`TaskEditor.save`), for the task detail screen. The draft holds only the fields the user changed (title, body, TODO keyword, priority, tags, SCHEDULED, DEADLINE, parent), each with the value wanted, the value the user saw when first changing it and the IDs of that field's candidates then. A field set to the value the user saw, whether changed and changed back or set to the value it already shows, is removed from the draft, so it follows syncs again and a later edit is made against the value then shown; tags compare as stored, sorted and each once. So the draft has changes exactly when saving writes an event. Saving checks every change first (unknown task, blank title, a line break in the title, TODO keyword, tags, move target) and writes nothing if one fails. Then it makes one event for each changed field, replacing the candidate IDs the user saw, not those at the time of saving, and keeps all events at once. So when another device changed the same field and a sync brought it in while the screen was open, the saved value and the other one are both candidates: a conflict, as in Emacs, never a silent overwrite of a value the user did not see. The single-field setters stay for the other screens.
- Resolve a conflict by choosing one of the candidates' values: an event with that value replacing every candidate of the conflict the user was shown (`FieldConflict.candidateIDs`), those with the shown value too. A candidate a sync brought after the conflict was shown is not replaced, so it stays a conflict.

The TODO keywords the app offers are a setting, by default `TODO`, `DONE`, `CANCELLED`.

### Views

- Agenda: active tasks with a SCHEDULED or DEADLINE date, ordered by that date, the earlier of the two when both are set, then by title. Org timestamps are parsed for their date and time; a repeater or warning cookie is kept in the text and ignored for ordering.
- Outline: the tree of active tasks from `parent`, after the loop rule, children in a stable order.
- Archived: archived tasks, for un-archiving.
- Conflicts: each conflicting field of a task, with every candidate's value, device and time.

## Screens

Decided with the operator on a throwaway prototype (scratch `proto/agenda.html`, artifact https://claude.ai/artifact/7LSsyEiVaEzEZievnQnGie). The principle: a list shows only what it takes to choose a task; everything else lives where it does its job. SwiftUI with system components, iOS 26 or later so standard bars carry Liquid Glass; Japanese UI text. Screens display the app logic's views and call `TaskEditor` and `SyncEngine`; any rule, such as filtering or a repeat, lives in the package.

### Package split

`TaskSyncCore` stays pure (events, picking, loops, local state, sync, editor, views) and builds for iOS without libgit2. `TaskSyncGit` holds `GitStore` and the libgit2 system library. The app depends on the `TaskSyncCore` product and compiles `TaskSyncGit/GitStore.swift` as its own source, linking the iOS libgit2 xcframework, whose module map is named `CLibgit2` like the package's shim. `Package.swift` is unchanged, so Linux and the nix macOS build work as before.

### Agenda, the home screen

No tab bar. The agenda is the root of a `NavigationStack`.

- Sections: 期限切れ (red header) for dated tasks before today; 今日 with the date; 明日 with the date; then each day of the next seven days with its date and weekday; then one collapsible region, closed by default, holding the dated tasks more than seven days ahead (それ以降) and the undated active TODO tasks (日付なし).
- The region: its header is always visible, with a chevron and the number of tasks inside, and tapping it opens or closes the region; the choice is kept across launches (`@AppStorage`, `agendaLaterExpanded`). The header reads それ以降 when the region holds only later tasks, 日付なし when only undated ones, and それ以降・日付なし when both. Inside, the later tasks come first, ordered by date, each row showing its date in the form of the day headers and its time when the stamp has one; then the undated tasks, set off by a small 日付なし label when both kinds are present. The filter applies inside the region, and the region is not shown when it has no tasks. A task added from the quick-add bar is undated, so it lands in the closed region.
- A row is the done circle, the time only when the task has a clock time, and the title. Nothing else: no date (the section says it; only rows in the later part of the region show theirs, since that part has no day headers), no tags (they are a filter), no repeat (it belongs to capture and detail), no priority (it is the order). The one extra mark is ▲ on a task with a conflict, because it needs action.
- Order within a section: timed tasks by time, then priority A, B, C, none, then title.
- Tapping the circle marks the task done; a repeating task moves to its next date instead and stays TODO, as Org does. A short toast says what happened, with 元に戻す for a task that left the list.
- Tapping a row opens the task. A trailing swipe offers アーカイブ.
- Toolbar: leading, the sync status as a button with a badge for edits not yet sent, opening the sync sheet; trailing, the filter menu and a menu with ファイル別 (the outline), アーカイブ (archived tasks) and 設定.
- Filter, as org-agenda filters by category and tag: the menu has a ファイル section listing the files with their task counts and a タグ section listing the tags in use, most used first, with counts; choosing one filters, choosing it again clears, and すべて表示 clears all. One file and one tag can combine. The active filter shows under the large title as capsules, `work.org ✕`, `#仕事 ✕`.
- At the bottom, a glass quick-add bar: a text field `タスクを追加` whose send button adds an undated task to `inbox.org`, and a ⋯ button that opens the capture sheet.
- An empty agenda says so calmly with `ContentUnavailableView`.

### Capture

A sheet with the title field focused, then 期限 with quick choices なし (selected by default), 今日, 明日 and 日付を選ぶ (a date picker). Once a date is chosen, a segmented control chooses 期限 (DEADLINE, the default) or 予定 (SCHEDULED). One その他 row leads to place (file or parent task), tags, priority and repeat. A new task never gets a date the user did not choose.

### Task detail

A `Form` that changes a draft, not the task: 保存 at the top right writes the draft and goes back, and キャンセル at the top left goes back. The back button is hidden, so the swipe back is off too. 保存 is disabled while nothing differs from what the user saw or the title is blank. キャンセル with changes first asks in a confirmation dialog whose destructive button, 変更を破棄, throws the changes away. If saving fails, the error is shown and the screen stays.

From the top: a conflict section first when a field has a conflict, listing each candidate's value, device and time, marking the one shown, with これにする for each; the title; the state (TODO, DONE, CANCELLED); 期限 and 予定 with optional time and 繰り返し; priority, tags and place (moving the task); notes; アーカイブ.

Three actions stay immediate: これにする (which, once the choice is kept, also drops the draft's change to that field; if it fails, the change stays), アーカイブから戻す, and アーカイブ, which first saves the draft, archives and goes back, and does not archive if the save fails.

The draft is `TaskDraft` in the package (see Edits). The screen shows the draft's value for each field the user changed and the live value for the rest, so a sync while the screen is open still updates the fields the user did not touch. The title is a single-line field. The tags field shows the text as typed while it holds the tags shown, so a space typed before the next tag stays, and otherwise the tags shown, for example after これにする on a tags conflict.

### Other screens

- ファイル別: the outline of active tasks by file, with disclosure for children, same minimal rows.
- アーカイブ: archived tasks, a swipe to un-archive.
- Sync sheet: the status (`SyncStatus`: ストア未設定, 同期中, 同期済み, or 同期できませんでした with the reason), N件が未送信 beside it, the last successful sync time (kept across launches and shown during a sync too), 今すぐ同期, and the store address and device name.
- Settings: the store address, device name, HTTPS user name and access token. The token is in the Keychain only and never shown back: one generic password per HTTPS host, service `dev.orgtasksync.app`, with the lowercased host (`StoreSettings.httpsHost`) as its account, changed in place so a failed write keeps the old one. A token belongs to one host, since libgit2 gives it to whichever host asks. A token typed in is saved for the URL's host and always wins; one typed with a `file://` URL is used but not saved. With the token field empty, the URL gets the token in use if the host stays the same, and otherwise the token saved for its host, if any (`StoreSync.Setup.changed`). The launch takes the token saved for the saved URL's host, so an app killed while saving another host's token never pairs that token with the old URL. Nothing is deleted: a token saved for a host stays when the URL moves to another host, a typo for example, and is used again when the URL goes back. The token field shows 保存済み when a token is saved for the host typed in the URL field. Items saved by builds before this one have no account and are never read; the app had not been installed by a user yet, so there is no migration. Saving refuses, with a message, a device name that is not 1 to 64 of `A-Z a-z 0-9 . _ -` or starts with `.`, a URL that is not `file://` or `https://`, an `https` URL without a host or with `?`, `#`, `\` or `@` anywhere (libgit2 reads the host after the last `@` even past a `?` or `#`, where `URLComponents` stops, so the two could disagree on which host a token is for), and a URL with a user or token in it (`https://TOKEN@host/...`), so a token is never kept in `UserDefaults` or shown on a screen. An empty URL is allowed and means not set up. When the URL changes while edits are unsent, Settings first asks, in a confirmation dialog, whether to send those edits to the new store; a change of only the device, user or token, or one with nothing unsent, saves at once.

### The real store

- `StoreSettings` (url, device, user) lives in `UserDefaults` (`storeURL`, `deviceName`, `storeUser`). The clone is in the Caches directory, in `org-tasksync/<device>-<64-bit FNV-1a of the URL, 16 hex digits>`; only the phone reads that name, so it need not match the Emacs store's. Changing the URL empties the cache. The last successful sync time is kept in `UserDefaults` (`lastSync`) and belongs to the store: changing the URL clears it.
- `StoreSync` (in `TaskSyncCore`) runs the syncs and holds the setup a sync uses: the settings and the token. One sync runs at a time; the requests made while one runs are served by one more sync after it, so an edit made during a sync goes in the next one, and a request reports the error of the sync that served it. The store is built inside a sync on a background task (a clone goes over the network) and kept with the setup it was built for as one value, so a failed build leaves no store behind. Saving Settings writes the token to the Keychain, then is one setup change with it: it waits for the syncs asked for before it, empties the cache for another URL, applies, and asks for one sync. Unsent edits stay pending through any settings change and go to the store in force at the next sync, so an edit made before the first setup, or while the URL was wrong, is sent once the store is right. An edit carries the device of the setup in force when it was made, and keeps it. A sync runs when the app becomes active, 3 seconds after the last edit, from 今すぐ同期, and when the app goes to the background with edits unsent: then the wait is cancelled and the sync runs at once in background time (`beginBackgroundTask`), since a suspended app runs no timer. The automatic ones fail quietly into `SyncStatus`; 今すぐ同期 also shows an alert. `StoreRewritten` and an authentication failure have their own messages. `-demo` goes through the same code with `DemoStore`.
- Tests: `RealStoreTests` runs launches as devices `a` and `b` on one bare repository through the real libgit2 on the simulator: a task and an edit travel both ways, and two retitles made before either device saw the other end as a conflict whose candidates carry their devices; an edit made just before leaving the app reaches the store; the last sync time survives a relaunch whose sync fails; changing the URL with an edit unsent asks first, then shows no last sync for the new store; and a token saved for one host is not offered to another, a typo here, and is offered again when the host is typed back. A smoke test clones a public HTTPS repository over SecureTransport (its URL comes from `TEST_RUNNER_TASKSYNC_HTTPS_URL`; it is skipped when unset). A push over HTTPS with a token is not tested until the operator's own repository.
- Known gaps: a device name another device already uses in the store is not refused (Emacs refuses it at setup); two devices with one name would append to one file. A failed Keychain write is reported but not tested, since the simulator gives no way to make one fail.

### Screenshots

The UI tests open each screen in demo mode and CI uploads one PNG per screen: the agenda in light, dark and a large accessibility size, the agenda scrolled to the region after the week, closed and open (light and dark), the agenda with a filter active, capture with a date chosen, the task detail with a conflict, ファイル別, アーカイブ, and the sync sheet.

## Changes accepted

- Swift git store (commit `43d2535`): the clone is bare and each commit is built on the fetched commit, so moving onto a new remote head is making the commit again; an empty store's version is `""` and `at("")` is empty; `at` throws for an unknown version, where Emacs returns nil, so the app must treat that like a file without a version; the skipped-line count is a `skippedLines` property; the build passes the nix libgit2 through `CPATH` and `LIBGIT2_LIB` because SwiftPM's pkg-config lookup fails in the nix shell. HTTPS and the iOS build are untested until the Xcode phase. Accepted by the lead after review.
- App logic (commits `b878647` to `b2aeedd`, rebased): after a successful `add`, `sync()` writes the accepted events into the cache before removing them from pending, so a failed `list` right after cannot hide them; `capture` takes the keyword from the caller and the device name defaults to `iphone`; setting the value a field already shows, with one candidate, makes no event; an unknown task, a keyword outside the setting, or a tag with whitespace or `:` is refused; a pending line that fails to parse throws, while a damaged cache is rebuilt. The agenda keeps DONE tasks for the screen to filter and orders by date, untimed first, then title and ID; outline roots go by file then title, children by title then ID; an active task under an archived or unknown parent is a root. Accepted by the lead after review.
- Store branch (commits on `fix/store-branch`): CI on a clean runner showed libgit2 naming a fresh clone's branch after the machine's `init.defaultBranch`; `GitStore` now follows the remote's default branch, or `main` on an empty remote, as DESIGN 5.1 says, and tests point libgit2's config search paths at an empty folder. The Emacs store also switches a clone of an empty remote to `main`. Accepted by the lead after review.
- Real store (branch `ios/real-store`): the app syncs with the git store, as the Store and The real store sections above describe. The rules for when a sync runs, which store it uses and when a settings change applies are in `StoreSync` in the core and tested on Linux with in-memory stores; the app only maps its errors to messages and its callbacks to `SyncStatus`. libgit2 1.9.1 is built for iOS by `ios/libgit2/build.sh` in CI; the app compiles `GitStore.swift` itself rather than depending on `TaskSyncGit`. The sync UI test creates its bare repository inside the app (`-testRemote`), with a state folder per device (`-stateName`), `-noAutoSync` keeps an edit unsent on purpose, and `-autoSyncSeconds` lengthens the wait after an edit. Unsent edits are never refused a settings change; they go to the store in force at the next sync. The unsent count still counts tasks. Authenticated HTTPS push, signing and SSH are untested or out of scope. Left for the lead to accept.
- Screens (branch `ios/screens`, final CI run https://github.com/naok-000/org-tasksync/actions/runs/47639885463): the package declares iOS 17 so Xcode can build `TaskSyncCore` for iOS; a `-appearance light|dark` launch argument makes screenshots deterministic, since the simulator's appearance setting had no effect; the Agenda hides DONE and CANCELLED tasks; the swipe action sets the next keyword in the list and none after the last; sync ran on the main thread (since moved off it by `ios/real-store`); the Xcode project uses Swift 5 language mode and builds unsigned, without an app icon. Edits through the UI, larger Dynamic Type sizes, the real store and signing are not yet tested. Screenshots reviewed by the lead. Accepted by the lead after review.
- Agenda screens and their tests (branches `ios/agenda` and `ios/tests`, final CI run https://github.com/naok-000/org-tasksync/actions/runs/47668796769). The screens follow the Screens section above, with these deviations, which the operator saw in the screenshots and accepted:
  - The unsent count is red text beside the sync icon, not a corner badge, because a corner badge was clipped by the glass button. It counts tasks with unsent edits, not events.
  - A tap on the done circle acts at once, without the prototype's pause before the row leaves.
  - 今日 is always shown, with 今日の予定はありません when empty. The other days of the week are shown only when they have tasks.
  - Undo after archiving un-archives the task alone, not its children.
  - Dates in task detail show as `2026/12/06`, not in the agenda's Japanese form.

  The tests form a pyramid: the rules (sections, order, what the agenda leaves out, the filter and its counts, repeaters) are core tests that run on Linux in seconds (`scripts/test-swift.sh`); the UI tests are one journey per screen plus one screenshot test per screen and appearance, and they find rows by the text they show. The UI step takes about 14 minutes on GitHub's runners, and single-run timings vary two- to threefold, so it is a gate before merging, not a loop to iterate in. Accepted by the operator after reviewing the screenshots.

  Not yet accepted, because no screenshot shows them:
  - 日付なし holds only active tasks with a TODO keyword. A heading without one is treated as a note and left out.
  - Hourly repeaters such as `+4h` cannot be completed in the app; `complete` refuses them.
  - `++` and `.+` compare by date only, where Org compares the time of day too.
  - The filter counts cover every task the agenda can show, whatever the current filter, and tags are a task's own, not inherited.
  - Interpolated strings are not in the String Catalog and fall back to their Japanese key.

- Tasks beyond the week (branch `ios/agenda-later`): a task dated more than seven days ahead no longer drops out of the agenda. The core has `AgendaSectionKind.later`, after the seven days and before `.undated`, ordered by date, and the filter counts include these tasks. The screen puts `.later` and `.undated` in one collapsible region, closed by default and remembered across launches, as the Agenda section describes; the operator asked for 日付なし inside it. Moving 日付なし into a closed region changed the UI tests that looked for undated rows: they open the region first. The operator chose the closed region; the lead reviewed the screenshots and kept a later row's day and time on one line. Accepted by the lead after review.
- Task detail saves with 保存 and discards with キャンセル (branch `ios/detail-save`), instead of writing each field as it changes. The rules are `TaskDraft` and `TaskEditor.save` in the package, with core tests; the screen only shows the draft. Deviations from the plain reading of the request: the back button and the swipe back are gone; 保存 is disabled when the title is blank; これにする, アーカイブから戻す and アーカイブ stay immediate. An independent review found that typed tags stayed on screen after これにする, a field set back to its shown value stopped following sync, and これにする replaced candidates added after the conflict was drawn; the fix round fixed these and refuses a title with a line break. Accepted by the lead after an independent review of both rounds.
