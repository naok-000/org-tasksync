#!/bin/sh
# Wait SECONDS (default 0), then until no sync runs on the device. Use it after an action that
# starts a sync later by itself, such as a save with `org-tasksync-auto-sync-mode` on.
# usage: wait.sh RUN-DIR DEVICE [SECONDS]
. "$(dirname "$0")/lib.sh" "$@"
shift
d=$1
sleep "${2:-0}"
wait_idle "$d" 120
