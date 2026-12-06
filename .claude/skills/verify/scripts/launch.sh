#!/bin/sh
# Start one real terminal Emacs per device, all sharing one bare git repository as the store.
# usage: launch.sh RUN-DIR DEVICE...
. "$(dirname "$0")/lib.sh" "$@"
shift
[ $# -ge 1 ] || { echo "usage: launch.sh RUN-DIR DEVICE..." >&2; exit 2; }

mkdir -p "$RUN/evidence" "$SOCKETS"
chmod 700 "$SOCKETS"
[ -d "$RUN/store.git" ] || git init --quiet --bare --initial-branch=main "$RUN/store.git"

for d in "$@"; do
  dir=$(devdir "$d")
  if tmux has-session -t "$(session "$d")" 2>/dev/null; then
    echo "device $d is already running" >&2
    exit 1
  fi
  mkdir -p "$dir/org" "$dir/state"
  [ -d "$dir/store" ] || git clone --quiet "$RUN/store.git" "$dir/store" 2>/dev/null
  cat >"$dir/init.el" <<EOF
;;; init.el -*- lexical-binding: t -*-
(setq inhibit-startup-screen t make-backup-files nil auto-save-default nil
      create-lockfiles nil)
(add-to-list 'load-path "$REPO/emacs")
(require 'org)
(require 'org-tasksync)
(setq org-directory "$dir/org/"
      org-agenda-files (list "$dir/org/")
      org-tasksync-device-name "$d"
      org-tasksync-state-directory "$dir/state/"
      org-tasksync-store-directory "$dir/store/")
(setq server-socket-dir "$SOCKETS" server-name "$d")
(server-start)
EOF
  tmux new-session -d -s "$(session "$d")" -x 120 -y 40 \
    -e GIT_AUTHOR_NAME=verify -e GIT_AUTHOR_EMAIL=verify@example.invalid \
    -e GIT_COMMITTER_NAME=verify -e GIT_COMMITTER_EMAIL=verify@example.invalid \
    -e GIT_CONFIG_GLOBAL=/dev/null -e GIT_CONFIG_NOSYSTEM=1 \
    -c "$dir" "emacs -nw -Q -l '$dir/init.el'"
  echo "$(session "$d")" >>"$RUN/sessions"
  wait_idle "$d" 60
  echo "device $d ready: tmux session $(session "$d")"
done
