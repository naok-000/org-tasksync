#!/bin/sh
# Type into a device's Emacs the way a user does, then wait until Emacs is idle again.
# usage: keys.sh RUN-DIR DEVICE KEY...      tmux key names: C-x C-f, M-x, Enter, Escape, ...
#        keys.sh RUN-DIR DEVICE -l TEXT     type TEXT literally
. "$(dirname "$0")/lib.sh" "$@"
shift
d=$1
shift
if [ "${1:-}" = -l ]; then
  shift
  tmux send-keys -t "$(session "$d")" -l -- "$*"
else
  tmux send-keys -t "$(session "$d")" "$@"
fi
sleep 0.3
wait_idle "$d" 120
