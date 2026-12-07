# DESIGN: events, the event store, and sync

This document defines the events that record every edit, how a device picks the value to show from them, and the interface to the store that shares events between devices. The interface deals in events, not files, so the store can be a git repository, a database, or a web service without changing the code that reads and writes events. The first store is a git repository.

Part of this design is checked by the TLA+ model in `model/sync/`. Section 11 lists what the model does not check and what is not decided yet.

---

## 1. Parts

| Part      | What it does                                                                 | Implementations                                   |
| --------- | ---------------------------------------------------------------------------- | ------------------------------------------------- |
| Front end | Shows tasks and takes the user's edits                                       | The org files in Emacs; the app screens on iPhone |
| Core      | Turns edits into events, and picks the value to show from the store's events | One in Emacs Lisp, one in Swift                   |
| Store     | Holds every event and shares it between devices                              | A git repository, for now                         |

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

Every core writes an event in one canonical form: keys in the order above, no spaces, non-ASCII text as raw UTF-8, `/` unescaped, the short escapes `\b \t \n \f \r \" \\`, and other control characters as `\u` with four upper-case hex digits. `spec/lines/events.jsonl` holds lines in that form, and both cores must read and rewrite every one of them byte for byte.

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

### Loops

Two devices can move tasks so that their picked parents form a loop: A moved under B on one device while B is moved under A on another. Each move is an edit of a different task's `parent`, so neither replaces the other. An outline cannot show a loop, so picking also breaks loops, from the events alone, the same way on every device:

1. Pick each task's parent as above.
2. While the parents form a loop, set aside the newest `parent` event in the loop (latest `at`, then greater `id`) that replaces something, and give its task the value that event replaced instead, picked the same way among the replaced events.

A `parent` event counts as a move only when at least one event it replaces is present; a device never makes a move without them, since a move's replaced events reach the store with it. If a loop has no such move, which only a malformed log can cause, it is left as picked, the same way on every device, instead of inventing a place for the task. A creation replaces nothing, so it is never set aside. Every loop contains at least one move, because a task can only be created under a task that already exists. No event is ever made to break a loop, so devices cannot race to fix it.

The set-aside event stays a candidate of its task's `parent`, so it shows as a conflict: the user sees that the move did not take effect. In Emacs the drawer names the parent by its title, as `under: <title>`, or as `top level of <file>`. When the rule repeats on one task, only the real candidates show, not the values in between. Moving the task again resolves it like any edit. The rule runs over all events at every sync, so a later move that removes the loop lets every edit apply again.

`model/tree/` checks this rule: no device's outline ever has a loop, breaking a loop never undoes a creation, and devices with the same events show the same outline.

### Showing a conflict

A conflict must be visible where the user works, so that "nothing is lost" is something the user can see.

In Emacs, export writes a `:CONFLICT:` drawer under the heading of a task with a conflict, after its property drawer. Each other candidate is one item: the field, the device and local time of the edit, and the value. A value of several lines continues on lines that start with two spaces and `| `, so no line of a value can end the drawer or read as a heading.

```org
* TODO Buy soy milk
:CONFLICT:
- title (iphone, 2026-12-06 10:00) :: Buy oat milk
:END:
```

- The drawer is written by sync and never imported as part of `body`, like `:LOGBOOK:`. Export rewrites it to match the current candidates and removes it when there is no conflict left.
- To resolve by editing, the user changes the field. Both sides were on screen, so the edit lists every candidate in `replaces`, and the conflict ends on every device.
- To resolve by keeping the shown value, the user deletes the item, or the whole drawer. Import reads an item missing from a drawer that the file's version showed as the user's choice of the shown value, and makes an event with that value replacing every candidate.
- An item the user did not touch changes nothing.
- When one field has more than one other candidate, it is resolved only when all of its items are gone; deleting some of them changes nothing, and export writes them back.

The iPhone shows a conflict in its own way, with the same two ways to resolve it.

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

The store holds a set of events that only grows. Each state of the store has a version: an opaque name for the set of events the store held at that moment.

| Operation     | What it does                                                                                                                                                      |
| ------------- | ----------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `list()`      | Returns every event the store has, and the current version.                                                                                                       |
| `add(events)` | Keeps the given events and returns a version that includes them, or fails having kept none of them. Adding an event the store already has, by `id`, does nothing. |
| `at(version)` | Returns the events the store had at that version.                                                                                                                 |

Every store keeps three rules:

- It never changes or removes an event.
- An event it has accepted is eventually returned by `list()` to every device.
- A later version holds every event of an earlier one.

The model's `replace-not-add` variant, where the store and the devices replace each other's events instead of adding to them, loses the user's edits. That is what happens when every device overwrites one shared file, as with the current iCloud setup.

The user gives only the store's address, such as the URL of an empty git repository, and makes sure each device can reach it. Everything the device needs locally to talk to the store is managed by the package, out of the user's sight.

### 5.1 Git

- The repository holds one file per device, named `<device>.jsonl`, one event per line. Only that device writes to its file, and it only appends.
- The store uses the remote's default branch. If the remote has no commits yet, it uses `main`, whatever the device's own git settings say, so every device writes to the same branch. A version is the commit that branch points at.
- Each device works in its own clone, which the package creates on setup in a cache folder named after the device and the repository URL. Deleting the clone is harmless; the next sync clones again.
- `list()` fetches and reads every file at the fetched commit. Before accepting that commit, it checks that each file in it still starts with that file's content in the previously fetched commit, and that no file disappeared. If not, it reports the failure and keeps the previously fetched commit, so a rewritten history can never remove events.
- `add()` appends the events to this device's file, commits, and pushes. If the push is rejected because another device pushed first, it fetches, rebases, and pushes again. Each device changes only its own file, so the rebase never conflicts. If the push fails for any other reason, it drops the local commit and fails, so the clone never holds events the remote lacks.
- `at(version)` reads every file at that commit.

On the iPhone the git store follows the same rules through libgit2, which speaks plain git over HTTPS to any git server, so the app depends on no host's API. The clone lives in the app's cache folder; the access token lives in the iOS Keychain. A host's HTTP API, such as GitHub's, was rejected because it would tie the app to that host, against VISION's wish not to treat a platform as a free database.

### 5.2 Other stores

Any store that keeps the three rules works. For example, a relational database with one table, whose primary key is the event `id`, where inserting an existing `id` is ignored and a version is the highest row number. A web service or CloudKit works the same way.

---

## 6. Sources of truth

Only two things are authoritative: the store, and what the user sees and edits on a device, which in Emacs is the org files. The user knows both exist. Everything else a device keeps is a cache that can be deleted at any time without losing anything, so two devices that share a cache, or a device that loses one, cannot damage the data.

- Events the store has not accepted are not kept anywhere. An edit waits in the org file until a sync gets it into the store.
- What an org file showed after the last sync is not kept either. Each synced org file names the store version it was last written from, in one line at its top:

  ```org
  #+TASKSYNC: 9ad97af
  ```

  The values the file showed are the values picked from `at(version)`.

### 6.1 Emacs: one sync

1. Import. For each task in the synced files, find the values it showed after the last sync: the picked values at the version named by the file it sits in, or, if that version does not have the task, at the version of another synced file that has it. Each field whose value in the org file differs makes an event. Its `replaces` lists the candidates behind the value shown. A task no version has is new: each field makes an event replacing nothing. A task some file's version placed in that file, but that no synced file has now, was deleted by the user and gets an `archived` event.
2. Push. `add()` the new events. If it fails, for example offline, the sync stops here and changes nothing. The edits are still in the org files, and the next sync finds them again.
3. Pull. `list()` returns every event and the current version.
4. Export. Write the values picked from those events into the org files, insert tasks that are not in any file yet, and set each file's `#+TASKSYNC:` line to the current version.

A file whose buffer has unsaved changes when the sync starts sits out the whole sync: it is neither imported nor written, and its version does not move.

Import stops the sync before it changes any file when Org reads no `:ID:` for a heading but an `:ID:` line with a value sits between the heading and the next heading. The user hides the ID this way by typing text between the heading and its `:PROPERTIES:` drawer, or inside the drawer, such as after `:END:` on the same line. Org reads only a drawer that sits right under the heading and has nothing else typed in it, so a new ID would replace the task with a copy. The message names the file, the line of the `:ID:` line and the heading. After the user takes the typed text out, the next sync runs as usual and the task keeps its ID.

Export writes nothing if, since import read them, any synced file has changed or any visiting buffer has unsaved changes; the next sync starts again from import. Writing over such a file would lose what the user typed. In the model's `export-unguarded` variant, which skips this check, text the user typed is lost. Moving a file's version forward without writing the file is just as wrong: the next import would then treat values the file never showed as the ones the user saw.

A file without a `#+TASKSYNC:` line, such as one the user just added to the agenda or whose line the user deleted, has no version. Its tasks are imported as new, so a value that differs from the store's becomes a conflict instead of replacing it, and an equal value merges by the same-value rule of section 4. Nothing is lost.

When export is refused, or Emacs stops between push and export, the file keeps its old version although the store has the edits that sync pushed. Building on this device's own edits keeps the next import from sending them again, and from making a later edit of the same field conflict with them:

- Building on this device's own edits. Before comparing, import moves each field's base forward: while an event of this device replaces exactly the candidates behind the base value, the base becomes that event. Such an event was made by importing this file from that same base, so the file showed its value. A task no version has starts from no candidates, so the events that created it count. In the model `model/autosync`, the `stale-base` variant, which skips this step, shows the user's own two edits as a conflict, and sends an edit twice after Emacs stops between push and export.

Section 8 says how a heading's presence in a synced file sets `archived`.

The pulled events are kept as a cache, so that the next sync only fetches what is new.

### 6.2 iPhone

The app is what the user sees, so its own storage is a source of truth in the same way as the org files: an edit made offline waits there, shown in the app as not yet sent, until a sync gets it into the store.

---

## 7. Adding a device

Only the first device adopts the org files it already has: its first import turns every heading into a task, writes an `:ID:` into each heading, and makes the events.

A device that joins later starts from the store:

1. It moves any org files it already has into a visible backup folder, `org-tasksync-backup-<time>/` inside `org-directory`. It never deletes them, and the backup is never synced.
2. It pulls every event and writes fresh org files from them.

So nothing the user had is lost, and no heading turns into a duplicate task. Fresh files may list sibling headings in a different order from the first device's; VISION allows that, and the agenda sorts by date anyway. Reading a joining device's own copies as new edits would make every heading without an `:ID:` a second task, and every heading with one a conflict with itself. The same-value rule in section 4 still keeps an accidental second import of the same text from showing as a conflict.

---

### Which files sync

A device syncs its agenda files, `org-agenda-files`, that lie under `org-directory`. A heading deleted from a synced file is archived, since archiving takes the place of deletion. A file that a device does not sync is left alone there: its tasks are neither archived nor written, so removing a file from the agenda on one device never hides its tasks on the others.

---

## 8. Archiving

`archived` is an ordinary field: archiving and un-archiving are edits of it, picked like any other field, and independent of edits to the task's other fields. In an org file, a task is active while its heading sits in a synced file and archived while it does not. A task's `archived` value never comes from a heading's text.

The rule for every Emacs device: whenever a task leaves the active org files because it is archived, it ends up in that device's archive file, the one `org-archive-location` names, as if the user had pressed `C-c C-x C-a`.

| How the task leaves an Emacs device's files | What happens there                                                                                                                                                                                                                                                                                         |
| ------------------------------------------- | ---------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| The user archives it with `C-c C-x C-a`     | Org moves it to the archive file. The next import finds the heading gone and makes an `archived` event.                                                                                                                                                                                                    |
| The user deletes the heading                | The next import finds it gone and makes an `archived` event, and the same sync writes a copy into the archive file, rebuilt from the synced fields. The `:LOGBOOK:` drawer and `CLOSED`, which do not sync, are not in the copy. The copy is written right after the push, even if export is then refused. |
| Another device archived it                  | Export moves the heading to the archive file.                                                                                                                                                                                                                                                              |

So a deleted heading is archived, not deleted, everywhere. There is no way to delete a task from all devices; archiving takes its place (section 3).

- Archiving a heading archives its whole subtree. In Emacs, the moved subtree takes its child headings with it, and each child's next import finds it gone and archives it. The iPhone makes an `archived` event for the task and for each descendant.
- Un-archiving brings a task back. When the store says a task is not archived and no synced file has it, export writes it back under its parent, from the store's values. When the user moves a heading back from the archive file into a synced file, the next import finds it present while the version it was written from says archived, and makes an event setting `archived` to false. That is sound only because export moves every archived heading out and moves the file's version only when it writes, so an archived heading in a synced file can only be one the user brought back.
- An archive file is written once, when its task leaves, and is never synced or written again. Sync reads it only to see whether a task that just left is already there, because the user archived it, or needs a copy, because the user deleted it. Deleting from it deletes only that copy; the store still has the task. A device that never had a task gets no copy, so a joining device's archive file does not fill with old tasks.
- Archive files are excluded from the synced files even when they lie in a synced folder and end in `.org`, because an archived heading in a synced file would count as un-archived. For the same reason an archive location inside the file itself, such as `::* Archive`, is refused: sync and setup stop with an error before touching anything.
- An edit of another field made while the task is archived elsewhere is kept in the store like any edit. It does not reach an archive file, but it is there when the task is un-archived.

The model in `model/sync/` checks one field of one task. `archived` is that field with the org file showing presence instead of text, so the model's rules cover it: export may not move a file's version without writing what it shows, which here means moving the heading out.

---

## 9. Growth of the log

Events are kept forever for now. At tens of edits a day, the log grows by roughly 2 MB a year, an estimate from about 200 bytes per event. Revisit this when a sync takes more than a second or the log passes 10 MB.

Compacting the log is not simply deleting replaced events on one device. Suppose `x` replaced `w`, and `y` later replaced `x`. If a device deletes `w` and `x`, the store still has `w`, and the next pull brings it back. Nothing lists `w` in `replaces` any more, so it returns as a conflict. A compaction design must therefore cover the store too, or make devices remember what they deleted. Model it in `model/sync/` before building it.

---

## 10. Keeping the two cores in agreement

Shared test data checks that the Emacs Lisp and Swift cores pick the same values.

- `spec/vectors/` holds sets of events, with the values each set must show and the candidates it must keep as conflicts.
- `spec/lines/events.jsonl` holds events in the canonical form of section 2, which both cores must reproduce byte for byte.
- The tests of both cores read the same `spec/vectors/` and compare.
- A change to how values are picked starts with a change to `spec/vectors/`.

---

## 11. Open questions

These are not decided yet, and some are not covered by the model.

- Events are not encrypted. For now the repository is assumed to be private.
