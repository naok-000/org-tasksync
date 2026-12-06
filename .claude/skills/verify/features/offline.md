# Offline

`M-x org-tasksync-sync` with the store unreachable reports the error, leaves the edit in the org file, and delivers it once the store is back.

## Sub-features

- `offline-report` the echo area reports the store failure; Emacs keeps working.
- `offline-keep` the edit is still in the org file, and the file is unchanged.
- `offline-deliver` a later sync with the store reachable delivers the edit to the other device.

## How to get to it (user POV)

- Sync while the network or the git host is down, then sync again later.

## Driving it with tmux

Preconditions: the baseline of `README.md`.

- **Go offline.** `mv "$RUN/store.git" "$RUN/store.away"`.
- **offline-report.** On mac: edit the title, `C-x C-s`, `M-x`, `-l org-tasksync-sync`, `Enter`. The echo area shows `org-tasksync: store failed: ...`.
- **offline-keep.** `cat` of mac's org file shows the edit and the same `#+TASKSYNC:` line as before the sync.
- **Come back.** `mv "$RUN/store.away" "$RUN/store.git"`.
- **offline-deliver.** Sync mac, then sync linux. linux shows the edited title.

## Gotchas

- Moving the repository away stands in for a network failure; it does not exercise timeouts. A real outage can make git wait; that path is unverified.
- Move the repository back before cleanup so `doctor.sh` passes on a later look.
