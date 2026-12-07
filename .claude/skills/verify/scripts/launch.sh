#!/bin/sh
# Start one real terminal Emacs per device, all sharing one bare git repository as the store.
# usage: [OTS_AUTO_INTERVAL=SECONDS] launch.sh RUN-DIR DEVICE...
# OTS_AUTO_INTERVAL sets how often `org-tasksync-auto-sync-mode' syncs by timer (default 300).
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
  mkdir -p "$dir/org" "$dir/cache"
  cat >"$dir/init.el" <<EOF
;;; init.el -*- lexical-binding: t -*-
(setq inhibit-startup-screen t make-backup-files nil auto-save-default nil
      create-lockfiles nil)
(add-to-list 'load-path "$REPO/emacs")
(require 'org)
(require 'org-tasksync)
(require 'org-tasksync-auto)
(setq org-directory "$dir/org/"
      org-agenda-files (list "$dir/org/")
      org-tasksync-device-name "$d"
      org-tasksync-store '(git "$RUN/store.git")
      org-tasksync-cache-directory "$dir/cache/"
      org-tasksync-auto-sync-interval ${OTS_AUTO_INTERVAL:-300})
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
