#!/bin/sh
# Stop the Emacs sessions this run started and remove its devices and store. Keeps RUN-DIR/evidence.
# usage: cleanup.sh RUN-DIR
. "$(dirname "$0")/lib.sh" "$@"
shift
if [ -f "$RUN/sessions" ]; then
  while read -r s; do tmux kill-session -t "$s" 2>/dev/null || true; done <"$RUN/sessions"
  rm -f "$RUN/sessions"
fi
rm -rf "$RUN/devices" "$RUN/store.git" "$SOCKETS"
echo "cleaned $RUN; evidence kept in $RUN/evidence"
