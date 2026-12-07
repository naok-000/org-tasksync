#!/bin/sh
# Check the outline model, and prove each rule can still fail.
#   ./check.sh            design must pass; every broken variant must fail its rule
#   ./check.sh design     run one config and print TLC's output
# Needs nix. TLC comes from the repository flake's dev shell.
set -eu
cd "$(dirname "$0")"
tlc() {
  meta=$(mktemp -d)
  nix develop ../.. -c tlc -workers auto -metadir "$meta" -config "$1.cfg" Tree.tla
  rm -rf "$meta"
}
if [ $# -gt 0 ]; then tlc "$1"; exit; fi

expect() { # config, text TLC must print
  if tlc "$1" 2>&1 | grep -q "$2"; then echo "ok   $1: $2"
  else echo "FAIL $1: expected \"$2\" (run ./check.sh $1)"; status=1; fi
}
status=0
expect design "Model checking completed. No error has been found."
expect no-resolve "Invariant NoLoop is violated."
expect oldest "Invariant NoLoop is violated."
expect prefer-own "Invariant SameEventsSameOutline is violated."
expect prefer-own-agree "Temporal properties were violated."
expect move-replaces-nothing "Invariant OnlyMovesSetAside is violated."
exit $status
