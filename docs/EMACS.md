# EMACS: shape of the Emacs package

This is the implementation sketch for the Emacs side of `docs/DESIGN.md`: its modules, data shapes, and function boundaries. Workers build against it. A change to the shape is recorded here, with who accepted it, before or with the code that makes it.

Target: Emacs 29 or later, with the Org it ships. Package prefix `org-tasksync-`. The package lives in `emacs/`, its ERT tests in `emacs/test/`, and the test data shared with the Swift core in `spec/vectors/`. `scripts/test.sh` byte-compiles the package with warnings as errors and runs every test against the compiled files, split into parallel shards: one per CPU thread, at most 8, or `TASKSYNC_TEST_JOBS` of them (`TASKSYNC_TEST_JOBS=1` runs the suite in one Emacs). It prints one summary line, plus the output of each failing test. The suite takes about 16 s with 8 shards on a 4-core, 8-thread laptop, and 25 s with 4 shards.

## Shape chosen

The core is pure functions over plain data. Org files and the store are adapters at the edges, and they are the only code that does I/O.

```text
org files ──read──▶ org view, versions ─┐
store ──at(version)──▶ base ────────────┴─ import (diff) ──▶ new events ──add──▶ store
store ──list──▶ events, version ──▶ pick ──▶ picked view ──export──▶ org files (+ version line)
```

The store and the org files are the only sources of truth (DESIGN section 6). The package keeps no other state; the git clone it manages is a cache.

The rejected shape walked the org buffer once and made events and wrote values in the same pass. It needs fewer intermediate tables, but it mixes I/O with the rules, cannot be tested from `spec/vectors/` without org buffers, and still needs a separate path to insert tasks that arrive from other devices.

## Data shapes

| Shape       | Elisp type                                                                                                                           | Owner                     |
| ----------- | ------------------------------------------------------------------------------------------------------------------------------------ | ------------------------- |
| Event       | `cl-defstruct org-tasksync-event`: `id task field value replaces at device`                                                          | `org-tasksync-event.el`   |
| Field       | Symbol: `title body todo priority tags scheduled deadline parent archived`                                                           | `org-tasksync-field.el`   |
| Field value | String, `nil`, list of strings (`tags`), or `t`/`nil` (`archived`)                                                                   | `org-tasksync-field.el`   |
| View        | Hash table, `equal` test: task ID → alist of `(FIELD . VALUE)`                                                                       | the module that builds it |
| Candidates  | Hash table, `equal` test: `(TASK . FIELD)` → list of events                                                                          | `org-tasksync-pick.el`    |
| Base        | Hash table: `(TASK . FIELD)` → `(VALUE . IDS)`: what the org files showed after the last sync, IDS being the candidates behind VALUE | `org-tasksync-diff.el`    |
| Version     | String naming a store state; for git, a commit hash                                                                                  | `org-tasksync-store.el`   |
| Store spec  | The defcustom `org-tasksync-store`: `(METHOD ADDRESS)`, for now `(git URL)`                                                          | `org-tasksync-store.el`   |

Fields live in one registry, the constant `org-tasksync-fields`, a list of `org-tasksync-field` structs with the slots `symbol`, `empty`, `valid-p`, `reader`, and `writer`. `empty` is how an empty value is written to JSON: `:null`, `:false`, or `[]`. Reading is strict about it, so `tags` must be `[]` and `archived` must be `false` when empty. `valid-p` checks a decoded value's type; `title`, `body`, and `parent` must be strings. `reader` and `writer` are the org adapter's, from unit 2. Code that needs per-field behaviour looks it up in the registry instead of branching on the field name.

Events are parsed and checked once, when read from a line of JSON. Every other function trusts an `org-tasksync-event`.

## Modules

### `org-tasksync-field.el`

- `org-tasksync-fields`: the registry.
- `(org-tasksync-field-get FIELD)` → the registry entry, or nil for an unknown symbol. Reading an event compares field names as strings, so input is never interned.

### `org-tasksync-event.el`

- `(org-tasksync-event-read LINE)` → event, or signals `org-tasksync-bad-event` naming what is wrong. Keys it does not know are ignored.
- `(org-tasksync-event-write EVENT)` → one line of JSON, keys in the order of DESIGN section 2.
- `(org-tasksync-event-new TASK FIELD VALUE REPLACES)` → event with a fresh UUID, `at` now in UTC as `YYYY-MM-DDTHH:MM:SS.sssZ`, and `device` from `org-tasksync-device-name`, a defcustom. The UUID comes from a small local version 4 function, so Org is not loaded.

### `org-tasksync-pick.el`

Pure. Implements DESIGN section 4.

- `(org-tasksync-candidates EVENTS)` → candidates table. Each list is free of duplicate IDs and sorted with the event to show first.
- `(org-tasksync-shown CANDS)` → the event shown from one candidate list: latest `at`, then greater `id`.
- `(org-tasksync-conflict-p CANDS)` → non-nil when one candidate list does not all have the same value.
- `(org-tasksync-picked-view EVENTS)` → `(VIEW . IDS)`. VIEW is a view of the shown values. IDS maps each `(TASK . FIELD)` to the IDs of all its candidates, which are what an edit of that value replaces.

### `org-tasksync-org.el`

The only module that knows Org.

- `(org-tasksync-org-read FILES)` → `(VIEW . PLACES)`. VIEW is the org view; PLACES maps each task ID to the `file:NAME` of the file it sits in. Gives every heading without `:ID:` a new one first, and saves the buffer if it had no unsaved changes before. Before any of that, it signals a `user-error` and changes nothing if Org reads no `:ID:` for a heading in FILES but an `:ID:` line with a value sits before the next heading.
- `(org-tasksync-org-versions FILES)` → alist of `(FILE-KEY . VERSION)` read from each file's `#+TASKSYNC:` line; a file without one is absent.
- `(org-tasksync-org-snapshot FILES)` → an opaque value that changes when any of FILES changes on disk or in a buffer, or a visiting buffer gains unsaved changes. Export compares it with the value taken at import.
- `(org-tasksync-org-write FILES VIEW VERSION)` → updates fields of headings whose `:ID:` is in VIEW, inserts tasks that are not in any file yet under their parent, only into files in FILES, and sets each file's `#+TASKSYNC:` line to VERSION, adding the line at the top if missing. Fields whose value already matches are left untouched. The caller has checked the snapshot; this function writes unconditionally.
- A registry `reader` is a function of no arguments, run at a heading. A `writer` takes the new value, run at a heading. The `archived` writer, used on export when a present heading's picked `archived` is `t`, archives the subtree with `org-archive-subtree`, so it lands where `org-archive-location` says, exactly as a user's `C-c C-x C-a`. The `parent` writer moves the subtree as text in its own phase after inserts: under the parent heading as its last child, to the end of a `file:NAME` file at top level, or out of this device's files when the parent's chain ends at a file not in FILES. A move under the heading's own descendant is left undone.
- `body` is the text after the planning line and the property drawer, up to the next heading, without the `:LOGBOOK:` drawer. The LOGBOOK drawer stays local, so a state change logged by Org is not an edit of `body`.

### `org-tasksync-store.el`

DESIGN section 5.

- `(org-tasksync-store-open SPEC DEVICE)` → a store for the store spec, dispatching on its METHOD with `cl-defgeneric`/`cl-defmethod` on an `eql` specializer, so a new method is one new `cl-defmethod`.
- `(cl-defgeneric org-tasksync-store-list (STORE))` → `(EVENTS . VERSION)`.
- `(cl-defgeneric org-tasksync-store-add (STORE EVENTS))` → the new VERSION, or signals having kept none of EVENTS.
- `(cl-defgeneric org-tasksync-store-at (STORE VERSION))` → the events at VERSION.
- `org-tasksync-git-store`: struct with the clone's directory, the URL, and the device name. The clone lives in `org-tasksync-cache-directory` (default `$XDG_CACHE_HOME/org-tasksync/`, else `~/.cache/org-tasksync/`), in a folder named `<device>-<first 8 hex of the URL's SHA-1>`; opening the store clones it there if missing. A version is the commit `origin/<branch>` points at. Implements DESIGN section 5.1, including the growth check, which signals `org-tasksync-store-rewritten`. A push rejected because another device pushed first is retried up to 5 times after a fetch and rebase; any other push failure drops the local commit (`reset --hard` to the upstream) and signals an error with git's message.

### `org-tasksync.el`

Commands. The only module that calls the others in sequence.

- The synced files are the files `(org-agenda-files)` returns that lie under `org-directory`; others are skipped and reported once. `file:NAME` is a file's path relative to `org-directory`.
- `org-tasksync-device-name` defaults to `(system-name)`.
- `org-tasksync-sync`, DESIGN section 6.1: snapshot and read the files; compute the base from `store-at` of each distinct version; import; `store-add` the new events if any; `store-list`; if the snapshot is unchanged, write. When `store-add` or `store-list` fails, report it and stop without writing.
- `org-tasksync-setup`: with no events in the store, run a sync, which adopts the files since they have no version. Otherwise move the synced files to `org-tasksync-backup-<time>/` inside `org-directory`, `store-list`, and write every file the events name. Refuses when the store has an event whose `device` is this device's name.

## Import and export

`org-tasksync-diff.el` holds both as pure functions:

- `(org-tasksync-base PLACES VERSIONS EVENTS-AT)` → `(BASE . HOMES)`. VERSIONS is from `org-tasksync-org-versions`; EVENTS-AT maps a version to its events. For each task in PLACES, BASE holds the picked values and candidate IDs at the version of the file it sits in, or, when that version lacks the task, at another file's version that has it. HOMES maps each task some version has to the `file:NAME` that version's picked `parent` chain places it in, only for files in VERSIONS.
- `(org-tasksync-import-events ORG-VIEW BASE HOMES)` → new events. A field whose org value differs from BASE makes an event replacing BASE's IDs; a task without BASE entries is new, one event per field replacing nothing; a task in HOMES but absent from ORG-VIEW gets an `archived` event with value `t`, unless its picked `archived` is already `t`.
- Export does not insert archived tasks.
- Archiving (DESIGN section 8): import treats a present heading as `archived` nil and compares it with BASE like any field, so a heading the user moved back from the archive file makes an `archived` false event. A task in HOMES that the org view lacks gets an `archived` event unless BASE already says `t`; if no archive file has its ID, that same sync appends a copy rebuilt from the picked values to the archive file of the file it was in, via `org-archive-subtree` on a heading inserted for the purpose. The synced files exclude every archive file that `org-archive-location` gives for a synced file.

## Order of work

1. Field registry, events, pick, `spec/vectors/`, and an ERT runner. Pure, no Org.
2. Org adapter and local state, with import and export. Updating existing headings and inserting new ones. `parent` changes and `archived` come later.
3. Git store.
4. `org-tasksync-sync`, `org-tasksync-setup`, and a test with two Emacs devices sharing one bare git repository.

Units 2 and 3 touch separate files and can be built in parallel after unit 1.

## Unit 5: sources of truth

Rebuilds units 2 to 4 for DESIGN section 6: removes `org-tasksync-local.el` and `org-tasksync-recorded-after-export`, adds the version line, versions in the store interface, the managed clone, and the store spec. The shapes above are written for it.

## Changes accepted

- Unit 1 (commits `8c8712e` to `e36bf91`): the registry slots, strict empty forms, the `(VIEW . IDS)` return shape, sorted candidate lists, ignored unknown keys, and the local UUID function, as written above. Accepted by the lead after review.
- Unit 3 (commits `40590d7`, `9465bd6`): the growth check against the previously fetched commit, `add` running `list`'s fetch first, the push retry limit, and pushing unpushed commits even with nothing new. The last fixes a bug found in review. Accepted by the lead after review.
- Unit 2 (commits `dfef01d`, `c966b0a`): the reader and writer conventions, `org-tasksync-org-write` returning skipped files, and saving after adding IDs. Accepted by the lead after review. The lead then changed `org-tasksync-recorded-after-export` to compare with a fresh read, made a deleted heading an `archived` event, and made the synced files the `.org` files of one directory; unit 4 builds these.
- Unit 4 (commits `074b27b` to `581bce8`): the synced files are the agenda files under `org-directory`, replacing the one-directory rule; missing directories are created before a file is opened; setup's backup keeps each file's path relative to `org-directory`; sync adds pulled events to the local copy before pushing, so a failed push keeps the pull. Review found that a file leaving the synced set archived all its tasks on every device; now a missing task is archived only when its last file was read, and export inserts only into synced files, except setup on a joining device. Accepted by the lead after review.
- Unit 5 (commits `bdd151d` to `0084655`): `store-open` dispatches with a `(head git)` specializer; `EVENTS-AT` is an alist; `org-tasksync-base` also holds a deleted task's entries at its home version, so its `archived` event can list what it replaces; `archived` is never imported for a task with a base entry; `org-write` writes unconditionally after the caller's snapshot check; `store-at` returns nil for an unknown version, so such a file imports as new; files with unsaved buffers at the start sit out the whole sync; any error stops the sync as "sync stopped". Review found that export moved versions without writing `parent`, so a move made elsewhere was reverted; `parent` now has a writer. Setup's backup moved from the cache to `org-directory`. Verified in real terminal Emacs with the verify skill. Accepted by the lead after review.

## Unit 6: archiving

Builds DESIGN section 8 as written in the module sections above. It removes unit 5's rule that `archived` is never imported for a task with a base entry: export now moves archived headings out, so a present heading with an archived base can only be one the user brought back.

- Unit 6 (commits `4ee0d98` to `8cd167c`): the archive phase archives the shallowest headings first so a subtree stays whole; the `archived` writer runs in its own phase after parent moves, saves the archive file, and keeps the kill ring; the deleted-heading copy is built in a scratch buffer named after the home file, from the picked values, checking only that file's archive file. Review moved the copy to right after the push, so a refused export cannot lose it, and made sync and setup refuse an archive location inside the file itself. Verified in real terminal Emacs with the verify skill. Accepted by the lead after review.

## Unit 7: showing conflicts

Builds DESIGN section 4, "Showing a conflict".

- `org-tasksync-org.el` reads and writes the `:CONFLICT:` drawer. Reading gives, per task, the set of fields that still have an item in its drawer; the `body` reader leaves the drawer out, like `:LOGBOOK:`. Writing renders the drawer from the candidates, after the property drawer, and removes it when a task has no conflict. A field is in conflict when `org-tasksync-conflict-p` holds for its candidates.
- `org-tasksync-org-read` returns the drawer fields alongside the view and places, so the base can be compared with them.
- `org-tasksync-import-events`: for a field whose base candidates conflict, an org value equal to the base value but with the field's item missing from the drawer makes an event with that value replacing every base ID. An edited value already replaces every base ID.
- Export writes the drawer like a field: it changes only when the candidates change, so writing back what was read changes nothing.

## Changes accepted, continued

- Unit 7 (commits `ed1fb22` to the `keys.sh` fix): `org-tasksync-conflicts` lists each conflicting field's other candidates; `org-tasksync-org-read` returns `(VIEW PLACES DRAWERS)`; the base marks conflicting fields under `(conflict TASK . FIELD)`; `org-tasksync-org-write` takes the conflicts table as an optional fourth argument and leaves drawers alone without it; values render `(none)`, `(empty)`, tags joined with `:`, local time. Review made continuation lines start with ` |`, so a value can never end the drawer. The verify run also fixed `keys.sh` for literal text starting with `-`. Verified in real terminal Emacs. Accepted by the lead after review.
- Unit 8 (commits `38ff360` to `975504e`): `org-tasksync-pick` returns, per `(TASK . FIELD)`, the shown event first and then the other candidates, after the loop rule; `org-tasksync-set-aside` lists the set-aside events; `org-tasksync-picked-view` and `org-tasksync-conflicts` go through the rule, while candidate IDs stay the real candidates. The `parent` moves in `org-tasksync-org-write` repeat until a pass makes no progress, a bug the two-device loop test found. Review made a drawer item show a parent by its title or file. The Swift core got the same rule (`9877a55`). Verified in real terminal Emacs. Accepted by the lead after review.

## Unit 9: background sync

Goal: the user never runs a command or waits for a sync. A sync starts by itself after a save, every few minutes, and when Emacs gets focus, and its network part runs in the background. The design is checked by `model/autosync/` (DESIGN section 6.1).

### Shape chosen

A sync runs in three steps, and only the middle one reaches the network:

```text
read (main thread)   org files ──read──▶ events, snapshot          store-known, store-at: local only
send (child Emacs)   events file ──▶ store-add, or store-list     the only step on the network
write (main thread)  store-known ──▶ picked view ──▶ org files      if the snapshot is unchanged
```

The send step runs `emacs --batch` as an asynchronous process. It loads only `org-tasksync-store.el` and `org-tasksync-event.el`, so it starts in a fraction of a second. It runs the store functions that exist now, unchanged. While it runs, Emacs stays usable. The child gets its input as an events file and command-line arguments and answers with its exit status; the main thread then reads the result from the clone with `store-known`.

The rejected shape made the store itself asynchronous: each `git` call a `make-process` with a sentinel, and `store-add` and `store-list` taking callbacks. It needs no second Emacs, but it turns the fetch, growth check, rebase, commit, push and retry into a chain of callbacks, changes the store interface for every caller, and is harder to test. Emacs threads were rejected too: `process-file` would still block every thread.

Only one sync runs at a time. A sync asked for while one runs sets a flag, and one more sync starts when the running one ends. The clone has one user at a time: the main thread touches it only between syncs and in the read and write steps, the child only during the send step.

### Base rule

DESIGN section 6.1, "Building on this device's own edits". `org-tasksync-base` takes this device's events from `store-known` as a further argument. For each `(TASK . FIELD)`, while one of those events replaces exactly the base's candidate IDs, as a set, the base entry becomes that event's value with that event's ID alone, and the field loses its conflict mark. A task without base entries has the empty set of IDs, so its own creation events count. When several own events qualify, the one picked first by DESIGN section 4 counts.

### Modules

`org-tasksync-store.el`:

- `(org-tasksync-store-open SPEC DEVICE &optional LOCAL)`: with LOCAL non-nil, it never reaches the remote and returns nil when the store needs the remote to open, for git when the clone is missing.
- `(cl-defgeneric org-tasksync-store-known (STORE))` → `(EVENTS . VERSION)` as of the last `list` or `add`, without reaching the remote. For git, the commit `origin/<branch>` points at and its events.
- `(org-tasksync-store-batch-send)`: the child's entry point. It reads `org-tasksync-store`, `org-tasksync-device-name` and `org-tasksync-cache-directory` from its command line, opens the store, cloning if needed, and calls `store-add` with the events in the events file, or `store-list` when the file is empty. Exit status 0 is success, 3 is `org-tasksync-store-rewritten`, and 1 is any other failure, with the message on stderr. After a successful `add`, no second fetch runs: the push left the clone at the remote's state.

`org-tasksync.el`:

- The job: `cl-defstruct org-tasksync--job` with the files read, the snapshot, the imported events, the homes, the child process, and whether the user ran the command. `org-tasksync--job` holds the running job or nil; `org-tasksync--again` is the flag.
- `org-tasksync-sync`: the command starts a sync, or sets the flag when one runs, and returns at once. Started from the command, its outcome is reported in the echo area; started by a trigger, it is shown only in the status.
- Read: as now, `store-open` with LOCAL. When the clone is missing, the job only runs the child, which clones, writes nothing, and then starts one more sync.
- Write, in the child's sentinel: on exit status 0, `store-known`, the archive copies, `org-tasksync-before-export-hook`, the snapshot check, `org-tasksync-org-write`. On any other status, nothing is written.
- `org-tasksync-wait`: waits until no sync runs. Tests, the verify skill and batch scripts use it.
- `org-tasksync-status`: one value for the last outcome, `(syncing)`, `(synced TIME CONFLICTS)`, `(unsent TIME COUNT MESSAGE)` when the child failed, or `(stopped MESSAGE)` when the read or write step failed or the store lost content. `TIME` is the last successful sync. `(org-tasksync-status-string)` renders it.
- Saves made by the sync itself, after adding IDs and when writing, bind `org-tasksync--saving`, so they do not trigger another sync.
- `org-tasksync-setup` stays synchronous and refuses while a sync runs.

`org-tasksync-auto.el`, new:

- `org-tasksync-auto-sync-mode`, a global minor mode. Turning it on starts a sync; turning it off cancels its timers and hooks.
- `after-save-hook`: when the saved buffer visits a synced file and `org-tasksync--saving` is nil, start a sync `org-tasksync-auto-sync-delay` seconds later, 3 by default. Each further save restarts the wait, so a burst of saves makes one sync.
- A repeating timer every `org-tasksync-auto-sync-interval` seconds, 300 by default, and `after-focus-change-function` when a frame gains focus, both through the same delayed start.
- The status in `global-mode-string`: `TS↻` while a sync runs, `TS✓` when synced, `TS⚠N` with N conflicting fields, `TS↑N` when the store could not be reached and N edits wait, `TS!` when stopped. Its help text gives the time of the last sync and the message; clicking it runs `org-tasksync-sync`.

### Writing into visible buffers

Write changes a visiting buffer that has no unsaved changes, also when it is on screen, as it does now. Point stays where it was relative to the text around it, and the change enters the buffer's undo list.

### Tests and checks

- `org-tasksync-test--sync` calls `org-tasksync-sync` and then `org-tasksync-wait`, so the two-device tests run the real background path.
- New ERT tests: the base rule as pure tests in `org-tasksync-diff-test.el`, one per broken variant of `model/autosync`: an edit made before a refused write and then edited again does not conflict, and the same edit after a sync stopped between send and write is not sent twice; a save during a sync makes exactly one more sync; the sync's own saves start no sync; typing during the send leaves the buffer untouched; a failed send shows `unsent` with the count and writes nothing.
- The verify skill waits with `org-tasksync-wait` instead of relying on Emacs being idle, and gains a feature file for auto-sync: save in one device, see the other device's buffer change without a command.

## Unit 9: changes accepted

Unit 9 (commits `ab30990` to `02f98e2`): the deviations below, accepted by the lead after review, except the test time, which is not accepted and is the next unit of work. The lead's own drive in real terminal Emacs, with a fake network that adds 2 s to every git call, showed typed text on screen 34 ms after the keystroke while a sync was sending, and showed that a title edited again during a refused write makes one event replacing the device's first edit, with no conflict (evidence of that run, not committed: `verify-lead/evidence`).

- `org-tasksync--job` has three slots beyond the design: `events-file` (the file the child reads), `cloning` (the clone was missing, so nothing was read and one more sync follows the child), and `time` (the last successful sync when the job began, since `(syncing)` carries no time and `(unsent TIME ...)` needs one). After `(stopped MESSAGE)`, the time is lost until the next success.
- `org-tasksync--again` is a plain flag. A command run while a sync is running sets `command-p` on the running job instead, so that job reports its outcome in the echo area.
- `org-tasksync-base` takes this device's events as its optional fourth argument `OWN`; the caller filters `store-known` by device name.
- `org-tasksync-store-batch-send` takes four positional arguments after `-f`: the store spec as printed Lisp, the device name, the cache directory and the events file. The work is in `org-tasksync-store--send`, which returns the exit status.
- `org-tasksync-sync` still signals a `user-error` to its caller when the store is not set or an archive location is the file itself, as before, and also sets `(stopped MESSAGE)`. A trigger only sets the status.
- The mode line shows `TS↑` without a number when the send failed with no edit waiting, for example a failed fetch.
- `org-tasksync-wait` takes an optional TIMEOUT in seconds (default 120) and signals an error after it.
- `org-tasksync--saving` is bound around the read, the archive copies, the write and setup's write, not inside `org-tasksync-org--save`, because `org-archive-subtree` saves buffers too.
- A task with no version and an own creation event now builds on that event, as the base rule says. The test `org-tasksync-sync-after-deleting-the-version-line-makes-no-spurious-conflict` therefore expects a conflict only when another device also edited the field.
- Tests: the shared two-device helpers moved to `emacs/test/org-tasksync-world.el`; the failed-push test makes the remote refuse pushes with a `pre-receive` hook, since a mock inside the test process cannot reach the child Emacs. `scripts/test.sh` takes about 110 s instead of 60 s: the suite starts 274 child Emacs, each about 0.2 s (Emacs start 0.06 s, loading the uncompiled store library, then a git clone or fetch, add, commit and push). The next unit made the run parallel, as described at the top of this file.
- The verify skill gained `scripts/wait.sh` and `OTS_AUTO_INTERVAL` for `launch.sh`, so a device can be given a short timer.
- Restoring an old backup of an org file, with its old `#+TASKSYNC:` line, makes the restored values replace this device's own later edits, because the base rule moves the base along them. Other devices' later edits show as conflicts against the restored value. Before, export rewrote the current values. The test `org-tasksync-auto-restoring-a-backup-replaces-own-later-edits-and-conflicts-with-others` pins this.
- The child Emacs is not started with `:noquery`, so quitting Emacs during a send asks first, and does not kill a running `git commit` or `push` silently. A stale `.git/index.lock` in the clone makes every send fail; git's message ("Unable to create '.../index.lock': File exists") is the text of `unsent`, and the test `org-tasksync-auto-a-stale-index-lock-shows-in-the-unsent-message` pins it. The package does not remove the lock.
