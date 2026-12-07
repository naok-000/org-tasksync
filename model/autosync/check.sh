#!/bin/sh
# Check the background sync model, and prove each rule can still fail.
#   ./check.sh            design must pass; every broken variant must fail its rule
#   ./check.sh design     run one config and print TLC's output
# Needs nix. TLC comes from the repository flake's dev shell.
set -eu
cd "$(dirname "$0")"
tlc() {
  meta=$(mktemp -d)
  nix develop ../.. -c tlc -workers auto -metadir "$meta" -config "$1.cfg" AutoSync.tla
  rm -rf "$meta"
}
if [ $# -gt 0 ]; then tlc "$1"; exit; fi

expect() { # config, text TLC must print
  if tlc "$1" 2>&1 | grep -q "$2"; then echo "ok   $1: $2"
  else echo "FAIL $1: expected \"$2\" (run ./check.sh $1)"; status=1; fi
}
status=0
expect design "Model checking completed. No error has been found."
expect write-unsaved "Invariant NoLostTyping is violated."
expect stale-base "Invariant NoSelfConflict is violated."
expect stale-base-dup "Invariant NoDuplicate is violated."
expect no-drawer "Invariant NoSilentOverwrite is violated."
expect write-after-send "Temporal properties were violated."
exit $status
