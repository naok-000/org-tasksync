# Edit sync

An edit saved in an org file on one device appears on the other devices after each runs `M-x org-tasksync-sync`.

## Sub-features

- `edit-title` changes a heading's title.
- `edit-todo` changes the TODO keyword (for example `TODO` to `DONE` by typing over it).
- `edit-new-heading` adds a heading, which appears under the same parent on the other device.
- `edit-planning` adds or removes `SCHEDULED:` / `DEADLINE:`.

## How to get to it (user POV)

- Edit the org file in Emacs, save with `C-x C-s`, run `M-x org-tasksync-sync`. On the other device, run `M-x org-tasksync-sync`.

## Driving it with tmux

Preconditions: the baseline of `README.md` (mac and linux set up, `inbox.org` open on both).

- **edit-title.** On mac: `M-<`, `C-e`, `-l " and eggs"`, `C-x C-s`, `M-x`, `-l org-tasksync-sync`, `Enter`. On linux: `M-x`, `-l org-tasksync-sync`, `Enter`. linux's screen shows `* TODO Buy milk and eggs`, and `head -1 "$RUN/devices/linux/org/inbox.org"` shows the same. The store log gains `Add 1 event(s) from mac`.
- **edit-todo.** On linux: `M-<`, `C-f` twice to the keyword, delete `TODO` with `M-d`, type `-l DONE`, `C-x C-s`, sync; then sync on mac. mac shows `* DONE Buy milk...`. No `CLOSED:` line or LOGBOOK entry appears, since sync writes text without running Org's state-change hooks.
- **edit-new-heading.** On linux: `M->`, type `-l "** TODO Soy milk"`, `Enter`, `C-x C-s`, sync; then sync on mac. mac shows `** TODO Soy milk` under `* TODO Buy milk`, with its own `:ID:`.
- **edit-planning.** On mac: on the `Oat milk` heading run `C-c C-s` and enter a date, `C-x C-s`, sync; then sync on linux. linux shows the same `SCHEDULED:` timestamp.

## Gotchas

- An unsaved buffer sits out the whole sync; save before syncing.
- `C-s` searches forward from point. After setup the cursor is at the end of the buffer, so press `M-<` first, or the search fails and the typed text lands in the last heading's body.
- `M-x` may print a hint such as `You can run the command ... with M-x o-t-sy`; it is harmless.
