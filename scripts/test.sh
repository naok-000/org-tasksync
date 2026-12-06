#!/usr/bin/env bash
# Byte-compile the package with warnings as errors, then run every ERT test.
set -euo pipefail
cd "$(dirname "$0")/.."

if [ -z "${IN_NIX_SHELL:-}" ]; then
  exec nix develop --command "$0" "$@"
fi

emacs -Q --batch -L emacs \
  --eval '(setq byte-compile-error-on-warn t
                byte-compile-dest-file-function
                (lambda (f) (expand-file-name (concat (file-name-nondirectory f) "c") temporary-file-directory)))' \
  -f batch-byte-compile emacs/org-tasksync-*.el

args=(-Q --batch -L emacs -L emacs/test)
for f in emacs/test/*-test.el; do args+=(-l "$f"); done
emacs "${args[@]}" -f ert-run-tests-batch-and-exit
