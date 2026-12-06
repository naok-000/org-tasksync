# Offline

`M-x org-tasksync-sync` with the store unreachable reports the error, still records the local edit, and delivers it once the store is back.

## Sub-features

- `offline-report` the echo area reports the store failure; Emacs keeps working.
- `offline-keep` the edit is in the device's local events.
- `offline-deliver` a later sync with the store reachable delivers the edit to the other device.

## How to get to it (user POV)

- Sync while the network or the git host is down, then sync again later.

## Driving it with tmux

Preconditions: the baseline of `README.md`.

- **Go offline.** `git -C "$RUN/devices/mac/store" remote set-url origin "$RUN/missing.git"`.
- **offline-report.** On mac: edit the title, `C-x C-s`, `M-x`, `-l org-tasksync-sync`, `Enter`. The echo area shows `org-tasksync: store failed: ...`.
- **offline-keep.** `grep -c '"field":"title"' "$RUN/devices/mac/state/events.jsonl"` grew by one, and the store log did not change.
- **Come back.** `git -C "$RUN/devices/mac/store" remote set-url origin "$RUN/store.git"`.
- **offline-deliver.** Sync mac, then sync linux. linux shows the edited title.

## Gotchas

- Changing `origin` stands in for a network failure; it does not exercise timeouts. A real outage can make git wait; that path is unverified.
- Restore `origin` before cleanup so `doctor.sh` passes on a later look.
