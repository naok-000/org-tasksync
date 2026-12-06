# Delete and scope

Deleting a heading in a synced file archives that task. A file a device does not sync is left alone there: its tasks are neither archived nor written (DESIGN section 7, "Which files sync").

## Sub-features

- `delete-archives` a heading deleted on one device does not come back on it after sync, and an `archived` event reaches the store.
- `scope-unsynced` a file removed from `org-agenda-files` on one device keeps its tasks on the other devices and is not recreated.

## How to get to it (user POV)

- Delete a heading's subtree in Emacs and save, then sync.
- Change `org-agenda-files` so a file is no longer listed, then sync.

## Driving it with tmux

Preconditions: the baseline of `README.md`, plus on mac a second file `$RUN/devices/mac/org/work.org` with `* TODO Write report`, saved and synced on mac then linux.

- **delete-archives.** On mac in `inbox.org`: move to `** TODO Oat milk`, run `C-c C-x C-w` (cut subtree), `C-x C-s`, sync. mac's file no longer has `Oat milk` after the sync. `grep '"field":"archived","value":true' <(git -C "$RUN/store.git" show main:mac.jsonl)` finds one line.
- **scope-unsynced.** On mac, the agenda list is a user setting: `M-x customize-variable` is heavy in a terminal, so set it with `M-:` and `-l "(setq org-agenda-files (list \"$RUN/devices/mac/org/inbox.org\"))"`, `Enter`. Move `work.org` away with a shell `mv` to `$RUN/work.org.away`. Sync mac, then sync linux. linux still shows `* TODO Write report` in its `work.org`, mac has no new `work.org`, and no `archived` line appears for that task in the store.

## Gotchas

- After `delete-archives`, mac's `inbox.org_archive` holds a rebuilt copy of `Oat milk` with `:ARCHIVE_TIME:`, and after linux syncs, linux's `inbox.org_archive` holds the moved heading. `C-c C-x C-a` on mac gives the same result on linux, with exactly one copy in mac's archive file.
- `M-:` sets the variable the way a user's init file would; it is a user action, unlike calling sync functions through `look.sh`.
