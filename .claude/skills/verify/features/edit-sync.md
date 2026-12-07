# Edit sync

An edit saved in an org file on one device appears on the other devices after each runs `M-x org-tasksync-sync`.

## Sub-features

- `edit-title` changes a heading's title.
- `edit-todo` changes the TODO keyword (for example `TODO` to `DONE` by typing over it).
- `edit-new-heading` adds a heading, which appears under the same parent on the other device.
- `edit-planning` adds or removes `SCHEDULED:` / `DEADLINE:`.
- `edit-stray-drawer` text typed between a heading and its `:PROPERTIES:` drawer, or inside the drawer, stops the sync until the user takes it out.

## How to get to it (user POV)

- Edit the org file in Emacs, save with `C-x C-s`, run `M-x org-tasksync-sync`. On the other device, run `M-x org-tasksync-sync`.

## Driving it with tmux

Preconditions: the baseline of `README.md` (mac and linux set up, `inbox.org` open on both).

- **edit-title.** On mac: `M-<`, `C-e`, `-l " and eggs"`, `C-x C-s`, `M-x`, `-l org-tasksync-sync`, `Enter`. On linux: `M-x`, `-l org-tasksync-sync`, `Enter`. linux's screen shows `* TODO Buy milk and eggs`, and `head -1 "$RUN/devices/linux/org/inbox.org"` shows the same. The store log gains `Add 1 event(s) from mac`.
- **edit-todo.** On linux: `M-<`, `C-f` twice to the keyword, delete `TODO` with `M-d`, type `-l DONE`, `C-x C-s`, sync; then sync on mac. mac shows `* DONE Buy milk...`. No `CLOSED:` line or LOGBOOK entry appears, since sync writes text without running Org's state-change hooks.
- **edit-new-heading.** On linux: `M->`, type `-l "** TODO Soy milk"`, `Enter`, `C-x C-s`, sync; then sync on mac. mac shows `** TODO Soy milk` under `* TODO Buy milk`, with its own `:ID:`.
- **edit-planning.** On mac: on the `Oat milk` heading run `C-c C-s` and enter a date, `C-x C-s`, sync; then sync on linux. linux shows the same `SCHEDULED:` timestamp.

- **edit-stray-drawer.** On mac with `M-x org-tasksync-auto-sync-mode` on: `'M-<'`, `C-s`, `-l ":END:"`, `Enter`, `-l " x"` twice, `C-x C-s`, `wait.sh "$RUN" mac 6`. The screen shows `:END: x` and the mode line shows `TS!`. `look.sh "$RUN" mac 'org-tasksync-status'` names the file, line 4 and `"Buy milk"`. The file on disk is as saved and the store log gains nothing. Then `BSpace` twice, `C-x C-s`, `wait.sh "$RUN" mac 6`. The mode line shows `TS✓`, the `:ID:` is unchanged, no `inbox.org_archive` appears and the store log gains nothing. Text typed between the heading and the drawer, or on a line between `:PROPERTIES:` and `:ID:`, stops the sync the same way.

## Gotchas

- An unsaved buffer sits out the whole sync; save before syncing.
- `C-s` searches forward from point. After setup the cursor is at the end of the buffer, so press `M-<` first, or the search fails and the typed text lands in the last heading's body.
- Quote `'M-<'` in a shell, or `<` is read as a redirection.
- A drawer is folded after setup. The first text typed into it only unfolds it and inserts nothing, so `edit-stray-drawer` types `" x"` twice.
- `M-x` may print a hint such as `You can run the command ... with M-x o-t-sy`; it is harmless.
