# org-tasksync verification map

This directory is the maintained source for verifying what a user of org-tasksync sees in Emacs. Read this index, then use the matching feature file as the recipe.

| Feature                                              | File                  |
| ---------------------------------------------------- | --------------------- |
| Adding the first device and a joining device         | `setup.md`            |
| An edit made on one device appears on another        | `edit-sync.md`        |
| Two devices edit the same field before syncing       | `conflicts.md`        |
| Syncing while the store is unreachable               | `offline.md`          |
| Deleting a heading, and files outside the synced set | `delete-and-scope.md` |
| Syncing by itself after a save, on a timer, on focus | `auto-sync.md`        |

## Baseline preconditions

- Launch with `launch.sh "$RUN" mac linux` into a fresh run directory and require `doctor.sh` to print `ok` for both.
- Unless a recipe says otherwise, first run the `setup-first` and `setup-join` steps of `setup.md`, so mac owns `inbox.org` with `* TODO Buy milk` and its child `** TODO Oat milk`, and linux has joined.
- Never drive an Emacs this run did not start.

## Driving conventions

- Every user action goes through `keys.sh`. Type text with `-l`; name keys the tmux way (`C-x C-s`, `M-x`, `Enter`, `M-<`).
- A device's org files are under `$RUN/devices/<device>/org/`. Open them with `C-x C-f` and the full path.
- Save with `C-x C-s` before running `M-x org-tasksync-sync`; a buffer with unsaved changes is not written by sync, on purpose.

## Proof

- A `snap.sh` screen on each device before and after the action.
- The org file on disk and `git -C "$RUN/store.git" log --oneline`, saved under `$RUN/evidence/`.
- Report an unreachable step with the keys sent and the screen that came back.

## Proven

- `setup-first`, `setup-join` (without the `notes.org` backup step), `edit-title`, `edit-new-heading` and a body edit were driven end to end at commit `0084655`, `delete-archives` plus an archive by `C-c C-x C-a` at commit `8cd167c`, and `conflict-later-wins`, `conflict-drawer` and `conflict-resolve-delete` at the merge of unit 7, with launch, doctor, snapshots and cleanup. `auto-save`, `auto-pull` and `auto-offline` were driven end to end at unit 9 with launch, doctor, snapshots and cleanup. The other recipes were written from the code and have not been driven yet; fix a recipe the first time it does not match what Emacs shows.
