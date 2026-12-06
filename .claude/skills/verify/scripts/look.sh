#!/bin/sh
# Read-only: print an Elisp expression's value in a device's Emacs. Never use it to act for the user.
# usage: look.sh RUN-DIR DEVICE EXPR
. "$(dirname "$0")/lib.sh" "$@"
shift
emacsclient --socket-name="$SOCKETS/$1" --eval "$2"
