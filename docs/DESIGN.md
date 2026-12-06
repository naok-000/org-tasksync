# DESIGN: events, the event store, and sync

This document defines the events that record every edit, how a device picks the value to show from them, and the interface to the store that shares events between devices. The interface deals in events, not files, so the store can be a git repository, a database, or a web service without changing the code that reads and writes events. The first store is a git repository.

Part of this design is checked by the TLA+ model in `model/sync/`. Section 10 lists what the model does not check and what is not decided yet.

---

## 1. Parts

| Part      | What it does                                                                           | Implementations                                   |
| --------- | -------------------------------------------------------------------------------------- | ------------------------------------------------- |
| Front end | Shows tasks and takes the user's edits                                                 | The org files in Emacs; the app screens on iPhone |
| Core      | Turns edits into events, keeps a local copy of all events, and picks the value to show | One in Emacs Lisp, one in Swift                   |
| Store     | Holds every event and shares it between devices                                        | A git repository, for now                         |

The core talks to the store only through the interface in section 5.

---

## 2. Events

An event records one edit to one field of one task. Events are never changed or removed once made.

<!-- prettier-ignore -->
```jsonl
{"id":"0f8e2c4a-…","task":"6c1e…","field":"todo","value":"DONE","replaces":["9b31d7e0-…"],"at":"2026-12-06T01:15:00.123Z","device":"mac"}
```

| Key        | Meaning                                                                                                                    |
| ---------- | -------------------------------------------------------------------------------------------------------------------------- |
| `id`       | A random UUID that names the event.                                                                                        |
| `task`     | The task's ID. In org files, the UUID in the heading's `:ID:` property.                                                    |
| `field`    | One of the fields in section 3.                                                                                            |
| `value`    | The new value, in the form section 3 gives for the field.                                                                  |
| `replaces` | The `id`s of the events whose values this edit replaces: the field's values before the edit. Empty if the field had none.  |
| `at`       | When the edit was made, in UTC as `YYYY-MM-DDTHH:MM:SS.sssZ`, so that comparing two of them as strings compares the times. |
| `device`   | Name of the device that made the event. For people only, for example to say where a conflict came from.                    |

`replaces` lists the values that were on screen when the user started editing. It does not list the newest events the device has. In the model's `base-latest` variant, which uses the newest event, an edit silently replaces another device's edit that the user never saw, instead of keeping both as a conflict.

A reader ignores keys it does not know, so a later version can add keys without breaking older devices.

`replaces` describes the history of one field, not the outline of tasks. The outline is the `parent` field in section 3.

---

## 3. Tasks and fields

Every heading in the synced org files is a task, whether or not it has a TODO keyword. A heading's child headings are tasks of their own, linked to it by `parent`.

```org
** parent item 1              <- a task with todo = null
*** TODO child todo 1         <- a task whose parent is "parent item 1"
```

| `field`     | Form of `value`                                                                                        | Example                    |
| ----------- | ------------------------------------------------------------------------------------------------------ | -------------------------- |
| `title`     | String                                                                                                 | `"Buy milk"`               |
| `body`      | String: the org text after the heading's metadata, up to the next heading                              | `"Two bottles\n"`          |
| `todo`      | TODO keyword, or `null` for a heading without one                                                      | `"TODO"`, `"DONE"`, `null` |
| `priority`  | `"A"`, `"B"`, `"C"`, or `null`                                                                         | `"A"`                      |
| `tags`      | Array of strings, sorted                                                                               | `["errand","home"]`        |
| `scheduled` | Org timestamp string, or `null`                                                                        | `"<2026-12-07 Mon 09:00>"` |
| `deadline`  | Org timestamp string, or `null`                                                                        | `null`                     |
| `parent`    | The parent's task ID, or `"file:<path>"` for a top-level heading, the path relative to `org-directory` | `"file:inbox.org"`         |
| `archived`  | Boolean                                                                                                | `true`                     |

Creating a task means making one event for each of its fields under a new `task` ID. There is no separate "create" event. Tasks are never deleted; archiving takes the place of deletion.

---

## 4. Picking the value to show

Each field of each task picks its value on its own:

1. Collect the field's events that no other event lists in its `replaces`, that is, the edits nobody has replaced yet. These are the candidates.
2. If there is one candidate, or all candidates have the same `value`, show that value. Candidates with the same value are not a conflict.
3. Otherwise they are edits made without seeing each other: a conflict. Show the candidate with the latest `at`, or on equal `at` the greater `id`, comparing UTF-8 bytes. Keep the other candidates as the conflict.

A new edit lists in `replaces` every candidate the user was shown. So when the user sees both sides of a conflict and edits the field, the edit replaces both and the conflict is gone.

The result depends only on which events a device has, not on the order they arrived in. So two devices that have the same events always show the same values. In the model's `prefer-own` variant, where each device shows its own edit first, devices never agree.

### Example

```text
e1 "Buy milk"                    replaces: []
├─ e2 "Buy oat milk"             replaces: [e1]       Mac, 10:00
├─ e3 "Buy soy milk"             replaces: [e1]       iPhone offline, 10:05
└─ e4 "Buy oat and soy milk"     replaces: [e2, e3]   after the user saw both
```

Before e4, the candidates are e2 and e3: a conflict, showing e3 because it was typed later. After e4, the only candidate is e4.

### Why this approach

Well-known ways to sync data between devices, and why this design takes the one it does:

| Approach                                        | Why not, or why                                                                                                                      |
| ----------------------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------ |
| Last write wins, by time or by a logical clock  | A concurrent edit is lost without a trace.                                                                                           |
| Version vectors, as in Amazon Dynamo and Riak   | Detect conflicts exactly, but each value carries a counter per device. `replaces` gives the same answer with one field.              |
| Three-way merge, as in git merge                | Needs the history to find the common ancestor, which in practice ties the store to git.                                              |
| CRDTs, such as Automerge                        | Merge even concurrent text, but need large libraries, and none exists for Emacs Lisp. Conflicts are rare enough to show to the user. |
| Operational transformation, or a central server | Need a server that is always reachable.                                                                                              |
| Edits that list what they replaced, as here     | Detects conflicts exactly, keeps both sides, and works with any store.                                                               |

When devices have the wrong time, the conflict may show the wrong side first. Nothing is lost, because the other side stays as part of the conflict.

---

## 5. The store interface

The store holds a set of events. It has two operations:

| Operation     | What it does                                                                          |
| ------------- | ------------------------------------------------------------------------------------- |
| `add(events)` | Keeps the given events. Adding an event the store already has, by `id`, does nothing. |
| `list()`      | Returns every event the store has.                                                    |

Every store keeps two rules:

- It never changes or removes an event.
- An event it has accepted is eventually returned by `list()` to every device.

A sync is two steps:

1. Push: `add()` the local events the store does not have.
2. Pull: `list()`, and add the events this device does not have to its local copy.

Both steps only add events, so a sync that stops part way is finished by the next one. The model's `replace-not-add` variant, where the store and the devices replace each other's events instead of adding to them, loses the user's edits. That is what happens when every device overwrites one shared file, as with the current iCloud setup.

Later, `list()` can take a marker that an earlier call returned, so that it returns only newer events. A device that loses the marker calls `list()` without it and gets everything again.

### 5.1 Git

- The repository holds one file per device, named `<device>.jsonl`, one event per line. Only that device writes to its file, and it only appends.
- `add()` appends the events to this device's file, commits, and pushes. If the push is rejected because another device pushed first, it fetches, rebases, and pushes again. Each device changes only its own file, so the rebase never conflicts.
- `list()` fetches, rebases, and reads every file. Before accepting the fetched commit, it checks that each file in it still starts with that file's content in the previously fetched commit, and that no file disappeared. If not, it reports the failure and keeps the previously fetched commit, so a rewritten history can never remove events. The device's own unpushed commits play no part in the check.
- `add()` pushes whenever the device has commits the repository lacks, even when it has nothing new to add, so events committed before a failed push still reach the other devices.

### 5.2 Other stores

Any store that keeps the two rules works. For example, a relational database with one table, whose primary key is the event `id`, where inserting an existing `id` is ignored. A web service or CloudKit works the same way.

---

## 6. What a device keeps

A device keeps only things it can lose safely:

- A local copy of the events. Without it the device cannot work offline. If it is lost, a pull rebuilds it from the store.
- In Emacs only, for each field of each task, the `id` of the event whose value sync last wrote to or read from the org files. This is how Emacs tells the user's edit apart from a change that came from another device; it is what the user's next edit replaces. If it is lost, Emacs records each difference between an org file and the picked value as an edit with an empty `replaces`. That edit replaces nothing, so both values stay as a conflict and nothing is lost.

### 6.1 Emacs: import and export

In Emacs the user edits org files directly, so sync finds edits by comparing the org files with the values it last recorded.

- Import makes an event for each field whose value in the org file differs from the recorded one. Its `replaces` holds the recorded event `id`. Import then records the org file's value.
- Export writes the picked values into the org files and records them.
- Export never writes while an org file holds an edit that has not been imported. In practice, export imports once more just before writing, and does not write while a buffer has unsaved changes. In the model's `export-unguarded` variant, which skips this check, text the user typed is lost.
- One sync runs: import, push, pull, import, export. The user can edit while push and pull run, so the second import must not be skipped.

---

## 7. Adding a device

Only the first device adopts the org files it already has: its first import turns every heading into a task, writes an `:ID:` into each heading, and makes the events.

A device that joins later starts from the store:

1. It moves any org files it already has into a backup folder. It never deletes them.
2. It pulls every event and writes fresh org files from them.

So nothing the user had is lost, and no heading turns into a duplicate task. Fresh files may list sibling headings in a different order from the first device's; VISION allows that, and the agenda sorts by date anyway. Reading a joining device's own copies as new edits would make every heading without an `:ID:` a second task, and every heading with one a conflict with itself. The same-value rule in section 4 still keeps an accidental second import of the same text from showing as a conflict.

---

### Which files sync

A device syncs its agenda files, `org-agenda-files`, that lie under `org-directory`. A heading deleted from a synced file is archived, since archiving takes the place of deletion. A file that a device does not sync is left alone there: its tasks are neither archived nor written, so removing a file from the agenda on one device never hides its tasks on the others.

---

## 8. Growth of the log

Events are kept forever for now. At tens of edits a day, the log grows by roughly 2 MB a year, an estimate from about 200 bytes per event. Revisit this when a sync takes more than a second or the log passes 10 MB.

Compacting the log is not simply deleting replaced events on one device. Suppose `x` replaced `w`, and `y` later replaced `x`. If a device deletes `w` and `x`, the store still has `w`, and the next pull brings it back. Nothing lists `w` in `replaces` any more, so it returns as a conflict. A compaction design must therefore cover the store too, or make devices remember what they deleted. Model it in `model/sync/` before building it.

---

## 9. Keeping the two cores in agreement

Shared test data checks that the Emacs Lisp and Swift cores pick the same values.

- `spec/vectors/` holds sets of events, with the values each set must show and the candidates it must keep as conflicts.
- The tests of both cores read the same `spec/vectors/` and compare.
- A change to how values are picked starts with a change to `spec/vectors/`.

---

## 10. Open questions

These are not decided yet, and some are not covered by the model.

- How a conflict is shown to the user. In org files, one option is to put the losing value under the task's heading. If Emacs shows only one side, an edit there replaces only that side, and the conflict stays until the user resolves it where both sides are shown.
- What happens when two edits to `parent` make a cycle, such as A moved under B while B is moved under A. To be added to the model before deciding.
- What happens when a task is archived on one device while it is edited on another. Also to be modelled first.
- How the iPhone reaches the git repository: libgit2, or the git host's HTTP API.
- Events are not encrypted. For now the repository is assumed to be private.
