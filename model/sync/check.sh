#!/bin/sh
# Check the sync design model, and prove each rule can still fail.
#   ./check.sh            design must pass; every broken variant must fail its rule
#   ./check.sh design     run one config and print TLC's output
# Needs nix. TLC comes from nixpkgs#tlaplus (checked with 1.7.4).
set -eu
cd "$(dirname "$0")"
tlc() {
  meta=$(mktemp -d)
  nix shell nixpkgs#tlaplus -c tlc -workers auto -metadir "$meta" -config "$1.cfg" Sync.tla
  rm -rf "$meta"
}
if [ $# -gt 0 ]; then tlc "$1"; exit; fi

expect() { # config, text TLC must print
  if tlc "$1" 2>&1 | grep -q "$2"; then echo "ok   $1: $2"
  else echo "FAIL $1: expected \"$2\" (run ./check.sh $1)"; status=1; fi
}
status=0
expect design "Model checking completed. No error has been found."
expect materialize-unguarded "Invariant NoLostTyping is violated."
expect one-shared-file "Invariant NoLostTyping is violated."
expect base-latest "Invariant NoSilentOverwrite is violated."
expect prefer-own-on-tie "Temporal properties were violated."
exit $status
