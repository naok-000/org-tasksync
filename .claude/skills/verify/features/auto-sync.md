# Auto sync

With `M-x org-tasksync-auto-sync-mode` on, org TODOs sync by themselves: a few seconds after a synced file is saved, every `org-tasksync-auto-sync-interval` seconds, and when a frame gains focus. The send runs in a background Emacs, so the user keeps typing. The mode line shows `TS↻` while syncing, `TS✓` when synced, `TS⚠N` with N conflicting fields, `TS↑N` when N edits wait for the store, and `TS!` when stopped.

## Sub-features

- `auto-save` a save on one device reaches the store about 3 seconds later, with no command.
- `auto-pull` the other device's buffer changes with no command, on its next timer run.
- `auto-offline` with the store unreachable the mode line shows `TS↑N`, and the buffer stays as the user left it.
- `auto-typing` text typed while a sync runs is never overwritten.

## How to get to it (user POV)

- `M-x org-tasksync-auto-sync-mode` once per Emacs, or in the init file. After that, only save.

## Driving it with tmux

Preconditions: the baseline of `README.md`, but launched with a short timer so the other device does not wait 5 minutes: `OTS_AUTO_INTERVAL=10 launch.sh "$RUN" mac linux`. `inbox.org` is open on both, and `M-x org-tasksync-auto-sync-mode` has been run on both. Press `M-<` then `C-n` on mac, so point is on the first heading and not on the `#+TASKSYNC:` line.

- **auto-save.** On mac: `C-e`, `-l " and eggs"`, `C-x C-s`. Run `wait.sh "$RUN" mac 6` (3 seconds of delay, then the sync). mac's screen shows `TS✓` in the mode line and a new `#+TASKSYNC:` hash; `git -C "$RUN/store.git" log --oneline` gains exactly one `Add 1 event(s) from mac`.
- **auto-pull.** Type nothing on linux. Run `wait.sh "$RUN" linux 14`. linux's screen shows `* TODO Buy milk and eggs` and `TS✓`, and `head -2 "$RUN/devices/linux/org/inbox.org"` shows mac's new `#+TASKSYNC:` hash.
- **auto-offline.** `mv "$RUN/store.git" "$RUN/store.away"`, edit and save on mac, `wait.sh "$RUN" mac 6`. The mode line shows `TS↑1`; the buffer and file keep the edit. `mv "$RUN/store.away" "$RUN/store.git"`, `wait.sh "$RUN" mac 40`: the mode line is back to `TS✓` after the next timer run.
- **auto-typing.** Cannot be timed through the keyboard; the ERT test `org-tasksync-auto-typing-during-the-send-leaves-the-buffer-untouched` covers it.

## Gotchas

- `wait.sh` waits for a sync that is running, not for one that a timer has not started yet; give it the seconds to sleep first.
- A sync a trigger starts says nothing in the echo area; look at the mode line, or `look.sh "$RUN" mac 'org-tasksync-status'`.
- `launch.sh` sets `org-tasksync-auto-sync-interval` from `OTS_AUTO_INTERVAL` (default 300). Keep it above the time one sync takes.
- Driven at unit 9 with a 10 second timer: `auto-save`, `auto-pull` and `auto-offline` matched what Emacs showed, with `wait.sh` seconds 6, 14 and 6 then 40. `auto-typing` is covered by ERT only.
- With the store moved away, a timer run on the offline device keeps `TS↑1` and does not touch the buffer; the mode line returns to `TS✓` on the first timer run after the store is back.
- The baseline needs the setup steps of `setup.md`, then `M-x org-tasksync-auto-sync-mode` on each device; enabling the mode starts one sync at once.
