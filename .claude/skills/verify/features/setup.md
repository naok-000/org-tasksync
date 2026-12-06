# Setup

`M-x org-tasksync-setup` adds a device. The first device adopts its org files; a device that joins later moves its own org files to a backup folder and gets fresh files from the store (DESIGN section 7).

## Sub-features

- `setup-first` adopts existing org files: every heading gets an `:ID:` and its events reach the store.
- `setup-join` backs up the joining device's own org files and writes the store's tasks into fresh files with the same `:ID:`s.
- `setup-refuse` refuses when the store already has events from a device with this name.

## How to get to it (user POV)

- `M-x org-tasksync-setup` in Emacs, once per device.

## Driving it with tmux

- **setup-first.** On mac: `C-x C-f`, `-l "$RUN/devices/mac/org/inbox.org"`, `Enter`, type `-l "* TODO Buy milk"`, `Enter`, `-l "** TODO Oat milk"`, `Enter`, `C-x C-s`, then `M-x`, `-l org-tasksync-setup`, `Enter`. The screen shows both headings with a folded `:PROPERTIES:...` drawer, and the echo area says it wrote `mac.jsonl`. `git -C "$RUN/store.git" log --oneline` shows `Add 18 event(s) from mac` (2 tasks × 9 fields).
- **setup-join.** On linux, first create an unrelated `$RUN/devices/linux/org/notes.org` with one heading and save it. Then `M-x`, `-l org-tasksync-setup`, `Enter`. Open `$RUN/devices/linux/org/inbox.org`: it shows `* TODO Buy milk` and `** TODO Oat milk`. `notes.org` is gone from `org/` and present under `$RUN/devices/linux/org/org-tasksync-backup-*/`. The `:ID:` values match mac's file.
- **setup-refuse.** On linux after joining, run `M-x org-tasksync-setup` again after linux has synced at least one edit (so `linux.jsonl` exists in the store). The echo area shows `The store already has events from a device named ‘linux’` and no file changes.

## Gotchas

- Heading order in a joining device's fresh files may differ from the first device's; DESIGN allows it. Compare headings, not order.
- `setup-refuse` needs `linux.jsonl` in the store; a device that joined but never made an edit has no file yet, so setup is not refused then.
