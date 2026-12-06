# EMACS: shape of the Emacs package

This is the implementation sketch for the Emacs side of `docs/DESIGN.md`: its modules, data shapes, and function boundaries. Workers build against it. A change to the shape is recorded here, with who accepted it, before or with the code that makes it.

Target: Emacs 29 or later, with the Org it ships. Package prefix `org-tasksync-`. The package lives in `emacs/`, its ERT tests in `emacs/test/`, and the test data shared with the Swift core in `spec/vectors/`. `scripts/test.sh` byte-compiles the package with warnings as errors and runs every test.

## Shape chosen

The core is pure functions over plain data. Org files and the store are adapters at the edges, and they are the only code that does I/O.

```text
org files ──read──▶ org view ─┐
                               ├─ import (diff) ──▶ new events ──▶ local events
recorded  ─────────────────────┘                                      │
                                                                       ▼
store ◀── add / list ──▶ local events ──▶ pick ──▶ picked view ──export──▶ org files, recorded
```

The rejected shape walked the org buffer once and made events and wrote values in the same pass. It needs fewer intermediate tables, but it mixes I/O with the rules, cannot be tested from `spec/vectors/` without org buffers, and still needs a separate path to insert tasks that arrive from other devices.

## Data shapes

| Shape       | Elisp type                                                                                              | Owner                     |
| ----------- | ------------------------------------------------------------------------------------------------------- | ------------------------- |
| Event       | `cl-defstruct org-tasksync-event`: `id task field value replaces at device`                             | `org-tasksync-event.el`   |
| Field       | Symbol: `title body todo priority tags scheduled deadline parent archived`                              | `org-tasksync-field.el`   |
| Field value | String, `nil`, list of strings (`tags`), or `t`/`nil` (`archived`)                                      | `org-tasksync-field.el`   |
| View        | Hash table, `equal` test: task ID → alist of `(FIELD . VALUE)`                                          | the module that builds it |
| Candidates  | Hash table, `equal` test: `(TASK . FIELD)` → list of events                                             | `org-tasksync-pick.el`    |
| Recorded    | Hash table: `(TASK . FIELD)` → `(VALUE . IDS)`, IDS being the events the org file showed for that value | `org-tasksync-local.el`   |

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

### `org-tasksync-local.el`

What a device keeps, under `org-tasksync-state-directory`:

- `events.jsonl`: the local copy of events. `(org-tasksync-local-events)`, `(org-tasksync-local-add EVENTS)`, which ignores events already present by `id`.
- `recorded.json`: the recorded table. `(org-tasksync-local-recorded)`, `(org-tasksync-local-set-recorded TABLE)`.

### `org-tasksync-org.el`

The only module that knows Org.

- `(org-tasksync-org-read FILES)` → org view. Gives every heading without `:ID:` a new one first, and saves the buffer if it had no unsaved changes before.
- `(org-tasksync-org-write FILES VIEW)` → updates fields of headings whose `:ID:` is in VIEW and inserts tasks that are not in any file yet, under their parent, only into files in FILES. Writes nothing to a file whose buffer has unsaved changes; returns those files and reports them with `message`. Fields whose value already matches are left untouched, so writing back what was read changes nothing.
- A registry `reader` is a function of no arguments, run at a heading. A `writer` takes the new value, run at a heading. A nil writer means the field is not written yet (`parent` for existing headings, and `archived`).
- `body` is the text after the planning line and the property drawer, up to the next heading, without the `:LOGBOOK:` drawer. The LOGBOOK drawer stays local, so a state change logged by Org is not an edit of `body`.

### `org-tasksync-store.el`

DESIGN section 5.

- `(cl-defgeneric org-tasksync-store-list (STORE))` → list of events.
- `(cl-defgeneric org-tasksync-store-add (STORE EVENTS))`.
- `org-tasksync-git-store`: struct with the clone's directory and the device name. Implements DESIGN section 5.1, including the check that every file only grew, which signals `org-tasksync-store-rewritten`. `add` runs the same fetch and rebase as `list` first, so it can signal that too. A push rejected because another device pushed first is retried up to 5 times; any other git failure signals an error with git's message. The remote is `origin`, and the branch is the one checked out.

### `org-tasksync.el`

Commands. The only module that calls the others in sequence.

- The synced files are the files `(org-agenda-files)` returns that lie under `org-directory`; others are skipped and reported once. `file:NAME` is a file's path relative to `org-directory`. The clone is the defcustom `org-tasksync-store-directory`.
- `org-tasksync-sync`: import; `store-list`; `store-add` the local events the store lacks; add the store's events to the local copy; import again; export. When the store fails, for example offline, it reports the error and still imports and exports locally.
- `org-tasksync-setup`: if the store is empty, adopt the org files (DESIGN section 7, first device). Otherwise move the org files to a backup folder, pull, and export. Refuses when the store already has a file for this device name.

## Import and export

`org-tasksync-diff.el` holds both as pure functions:

- `(org-tasksync-import-events ORG-VIEW RECORDED FILES)` → `(EVENTS . RECORDED)`: the new events and the recorded table after them. FILES are the `file:NAME` keys of the files read; a missing task is archived only when the file it was last in, found by following the recorded `parent` values, is in FILES.
- `(org-tasksync-recorded-after-export ORG-VIEW VIEW IDS RECORDED)` → the recorded table after export. ORG-VIEW is read from the org files again after writing VIEW. Where ORG-VIEW holds VIEW's value, the value is recorded with its candidate IDs from IDS; everywhere else the entry of RECORDED stays. So a skipped file or a field that is not written yet is never recorded as written.

- Import: for each `(TASK . FIELD)` where the org view's value differs from the recorded value, make an event replacing the recorded IDs. A task in the org view with no recorded fields is new: one event per field, replacing nothing. A recorded task whose heading is gone was deleted by the user, and gets an `archived` event with value `t`, because archiving takes the place of deletion. Then record the org view's values with the new event IDs.
- Export does not insert archived tasks.
- Export: write the picked view, then record each written value with its candidate IDs.

## Order of work

1. Field registry, events, pick, `spec/vectors/`, and an ERT runner. Pure, no Org.
2. Org adapter and local state, with import and export. Updating existing headings and inserting new ones. `parent` changes and `archived` come later.
3. Git store.
4. `org-tasksync-sync`, `org-tasksync-setup`, and a test with two Emacs devices sharing one bare git repository.

Units 2 and 3 touch separate files and can be built in parallel after unit 1.

## Changes accepted

- Unit 1 (commits `8c8712e` to `e36bf91`): the registry slots, strict empty forms, the `(VIEW . IDS)` return shape, sorted candidate lists, ignored unknown keys, and the local UUID function, as written above. Accepted by the lead after review.
- Unit 3 (commits `40590d7`, `9465bd6`): the growth check against the previously fetched commit, `add` running `list`'s fetch first, the push retry limit, and pushing unpushed commits even with nothing new. The last fixes a bug found in review. Accepted by the lead after review.
- Unit 2 (commits `dfef01d`, `c966b0a`): the reader and writer conventions, `org-tasksync-org-write` returning skipped files, and saving after adding IDs. Accepted by the lead after review. The lead then changed `org-tasksync-recorded-after-export` to compare with a fresh read, made a deleted heading an `archived` event, and made the synced files the `.org` files of one directory; unit 4 builds these.
- Unit 4 (commits `074b27b` to `581bce8`): the synced files are the agenda files under `org-directory`, replacing the one-directory rule; missing directories are created before a file is opened; setup's backup keeps each file's path relative to `org-directory`; sync adds pulled events to the local copy before pushing, so a failed push keeps the pull. Review found that a file leaving the synced set archived all its tasks on every device; now a missing task is archived only when its last file was read, and export inserts only into synced files, except setup on a joining device. Accepted by the lead after review.
