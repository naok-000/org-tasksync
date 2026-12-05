#!/usr/bin/env bash
# Model-check spec/OrgTaskSync.tla with TLC and print a counterexample, if
# any, as steps on devices.
#
#   spec/check.sh             # MCSmall: the configuration CI checks
#   spec/check.sh MCWide      # bigger: more than an hour on 8 cores, and
#                             # more memory than a busy desktop has free
#
# TLC comes from $TLA2TOOLS (a tla2tools.jar), else `tlc' on PATH, else nixpkgs.
# It runs at the lowest priority with a 2 GB heap and $TLC_WORKERS workers
# (default 2), so that the computer stays usable; CI sets TLC_WORKERS=auto.
set -uo pipefail
cd "$(dirname "$0")"
model=${1:-MCSmall}
if [ -n "${TLA2TOOLS:-}" ]; then
  tlc=(java -XX:+UseParallelGC -cp "$TLA2TOOLS" tlc2.TLC)
elif command -v tlc >/dev/null; then
  tlc=(tlc)
else
  tlc=(nix shell nixpkgs#tlaplus -c tlc)
fi
export JAVA_TOOL_OPTIONS="-Xmx2g ${JAVA_TOOL_OPTIONS:-}"
meta=$(mktemp -d)
trap 'rm -rf "$meta"' EXIT
nice -n 19 "${tlc[@]}" -workers "${TLC_WORKERS:-2}" -deadlock -metadir "$meta" "$model" > "$meta/out.txt" 2>&1
status=$?
grep -E "^(TLC2|Model checking completed|Error:|Finished)|states generated|depth of the complete" "$meta/out.txt"
if [ $status -ne 0 ]; then
  python3 trace.py < "$meta/out.txt" || tail -50 "$meta/out.txt"
fi
exit $status
