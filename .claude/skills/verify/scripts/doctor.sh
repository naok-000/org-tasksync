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
              (equal org-tasksync-store '(git \"$RUN/store.git\"))
              (equal (file-name-as-directory org-tasksync-cache-directory) \"$(devdir "$d")/cache/\"))
         'ok
       (format \"%s %s %S %s\" org-tasksync-device-name (locate-library \"org-tasksync\")
               org-tasksync-store org-tasksync-cache-directory))" 2>/dev/null); then
    [ "$out" = ok ] || problems="$problems wrong-package-or-device:$out"
  else
    problems="$problems emacs-not-answering"
  fi
  if [ -z "$problems" ]; then echo "ok   $d"; else echo "BAD  $d:$problems"; status=1; fi
done
exit $status
