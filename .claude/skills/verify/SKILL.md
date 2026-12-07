---
name: verify
description: Drive org-tasksync the way a user does, with one real terminal Emacs per device in tmux sharing a throwaway bare git repository, and capture proof that org TODOs stay in step. Use to prove any change to the Emacs package (setup, sync, import, export, store) works in real Emacs, not only in ERT.
---

# Verify org-tasksync in real Emacs

Each device is a real `emacs -nw -Q` in its own tmux session, with its own org directory and cache directory, all under one run directory. The store is a bare repository in the same run directory. Nothing touches the user's own Emacs, org files or git config.

Pick a run directory in your scratchpad, for example `<scratchpad>/verify-<short-name>`, and pass it as the first argument to every script. Scripts live in `.claude/skills/verify/scripts/` and re-run themselves inside the repository's `nix develop` shell, which pins Emacs, git and tmux.

## Launch

```sh
S=.claude/skills/verify/scripts
$S/launch.sh "$RUN" mac linux
```

It creates `$RUN/store.git`, and for each device `$RUN/devices/<device>/{org,cache,init.el}`, then starts Emacs in tmux session `ots-<tag>-<device>`. The device's `init.el` loads the package from this checkout's `emacs/` and sets `org-directory`, `org-agenda-files` (the device's `org/` directory), `org-tasksync-device-name`, `org-tasksync-store` (`(git "$RUN/store.git")`) and `org-tasksync-cache-directory` (`$RUN/devices/<device>/cache/`). Ready means the device's Emacs server answers; `launch.sh` waits for it and prints `device <name> ready`. Devices start with empty org directories; seed them through Emacs, as below. More devices can be launched into the same run later.

## Doctor

```sh
$S/doctor.sh "$RUN" mac linux
```

Read-only. For each device it checks that the tmux session exists, that Emacs answers, that `org-tasksync` was loaded from this checkout with the right device name, store spec and cache directory. Prints `ok <device>` or `BAD <device>: <problems>`. Run it first whenever anything looks off.

## Drive

Act only through keystrokes, as a user would:

```sh
$S/keys.sh "$RUN" mac C-x C-f              # tmux key names
$S/keys.sh "$RUN" mac -l "$RUN/devices/mac/org/inbox.org"   # literal text
$S/keys.sh "$RUN" mac Enter
$S/keys.sh "$RUN" mac M-x
$S/keys.sh "$RUN" mac -l org-tasksync-sync
$S/keys.sh "$RUN" mac Enter
```

`keys.sh` returns once Emacs answers and `org-tasksync-wait` reports that no sync runs, so a sync the keys started has finished when it returns. A sync that a trigger will start later, such as the one 3 seconds after a save, has not started yet: wait for it with `wait.sh`. The user-facing commands are `M-x org-tasksync-setup`, `M-x org-tasksync-sync` and `M-x org-tasksync-auto-sync-mode`. Edit org text with ordinary keys (`M-<`, `C-e`, `C-s`, typing) and save with `C-x C-s`.

`look.sh "$RUN" <device> '<elisp>'` prints a value from a device's Emacs. Use it only to observe, never to perform an action the user would perform.

## Evidence

```sh
$S/snap.sh "$RUN" linux after-sync     # saves $RUN/evidence/NN-after-sync-linux.txt and prints it
```

Proof standards:

- Drive the real user path: keystrokes and `M-x` commands. Never call `org-tasksync-*` functions through `look.sh` to make something happen.
- Capture the action and the resulting state on every device involved: a screen before and after, not only the final one.
- Check side effects next to the screen: the org file on disk (`$RUN/devices/<d>/org/`), the store's history (`git -C "$RUN/store.git" log --oneline`), the events in the store (`git -C "$RUN/store.git" show main:<device>.jsonl`). Save their output into `$RUN/evidence/` too.
- The store is a real git repository; nothing is mocked. To simulate being offline, point a clone's `origin` at a missing path and restore it afterwards (see `features/offline.md`).

## Cleanup

```sh
$S/cleanup.sh "$RUN"
```

Kills only the tmux sessions this run started (recorded in `$RUN/sessions`), and removes `$RUN/devices`, `$RUN/store.git` and the run's socket directory. `$RUN/evidence` survives. Run it after every run, failed ones included.

## Features

Read `features/README.md`, then the feature file for what you changed. A change is verified when every sub-feature its file lists that the change could affect has been driven.

## Helpers

| Script                                  | Use                                    |
| --------------------------------------- | -------------------------------------- |
| `launch.sh RUN DEVICE...`               | start devices                          |
| `doctor.sh RUN DEVICE...`               | read-only health check                 |
| `keys.sh RUN DEVICE KEY...` / `-l TEXT` | type into a device, wait for syncs     |
| `wait.sh RUN DEVICE [SECONDS]`          | wait SECONDS, then for any sync to end |
| `snap.sh RUN DEVICE NAME`               | save and print the screen              |
| `look.sh RUN DEVICE EXPR`               | read-only Elisp value                  |
| `cleanup.sh RUN`                        | stop and remove the run, keep evidence |
