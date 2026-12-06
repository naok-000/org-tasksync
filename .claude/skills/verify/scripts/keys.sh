#!/bin/sh
# Type into a device's Emacs the way a user does, then wait until Emacs is idle again.
# usage: keys.sh RUN-DIR DEVICE KEY...      tmux key names: C-x C-f, M-x, Enter, Escape, ...
#        keys.sh RUN-DIR DEVICE -l TEXT     type TEXT literally
. "$(dirname "$0")/lib.sh" "$@"
shift
d=$1
shift
tmux send-keys -t "$(session "$d")" "$@"
sleep 0.3
wait_idle "$d" 120
