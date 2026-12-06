#!/bin/sh
# Save what a device's screen shows now, and print it.
# usage: snap.sh RUN-DIR DEVICE NAME     writes RUN-DIR/evidence/NN-NAME-DEVICE.txt
. "$(dirname "$0")/lib.sh" "$@"
shift
d=$1
n=$(find "$RUN/evidence" -name '*.txt' | wc -l)
out=$(printf '%s/evidence/%02d-%s-%s.txt' "$RUN" "$n" "$2" "$d")
tmux capture-pane -p -t "$(session "$d")" >"$out"
echo "== $out"
cat "$out"
