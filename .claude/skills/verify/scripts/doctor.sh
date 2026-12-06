#!/bin/sh
# Read-only: is each device's Emacs worth driving?
# usage: doctor.sh RUN-DIR DEVICE...
. "$(dirname "$0")/lib.sh" "$@"
shift
status=0
for d in "$@"; do
  problems=""
  tmux has-session -t "$(session "$d")" 2>/dev/null || problems="$problems no-tmux-session"
  if out=$(emacsclient --socket-name="$SOCKETS/$d" --eval \
    "(if (and (featurep 'org-tasksync)
              (equal org-tasksync-device-name \"$d\")
              (equal (file-name-directory (locate-library \"org-tasksync\")) \"$REPO/emacs/\")
              (equal (file-name-as-directory org-tasksync-store-directory) \"$(devdir "$d")/store/\"))
         'ok
       (format \"%s %s %s\" org-tasksync-device-name (locate-library \"org-tasksync\")
               org-tasksync-store-directory))" 2>/dev/null); then
    [ "$out" = ok ] || problems="$problems wrong-package-or-device:$out"
  else
    problems="$problems emacs-not-answering"
  fi
  origin=$(git -C "$(devdir "$d")/store" remote get-url origin 2>/dev/null || true)
  [ "$origin" = "$RUN/store.git" ] || problems="$problems store-origin:$origin"
  if [ -z "$problems" ]; then echo "ok   $d"; else echo "BAD  $d:$problems"; status=1; fi
done
exit $status
