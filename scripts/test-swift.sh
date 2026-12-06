#!/usr/bin/env bash
# Build and test ios/TaskSyncCore.
#   scripts/test-swift.sh         on this Linux machine, in seconds
#   scripts/test-swift.sh --mac   on the Mac mini over ssh, against Apple's
#                                 Foundation, as the app uses it
# Everything comes from the flake's dev shell; no Xcode is needed.
set -euo pipefail
cd "$(dirname "$0")/.."

# Build progress, compiler notices and passing test lines are noise; failures
# and the XCTest summary stay.
quiet() {
  grep -v -E '^\[[0-9]+/[0-9]+\]|nix-wrapped compiler|overriding .-mmacos|evaluation warning|^Test Case .* (started|passed)|^Test Suite .* (started|passed)|^Building|^Compiling|^Write|^Build complete' | cut -c1-300 || true
}

status=0
if [ "${1:-}" = --mac ]; then
  host=${TASKSYNC_MAC_HOST:-naotaro-lab-macmini}
  dir=org-tasksync-build
  ssh "$host" "mkdir -p ~/$dir"
  rsync -a --delete --exclude .git --exclude .build ./ "$host:$dir/"
  out=$(ssh "$host" "cd ~/$dir && nix develop -c bash -c 'cd ios/TaskSyncCore && swift run -Xlinker -L\$LIBGIT2_LIB TaskSyncCoreTests' 2>&1") || status=$?
else
  out=$(nix develop .#swift -c bash -c 'cd ios/TaskSyncCore && swift run -Xcc -I"$LIBGIT2_INCLUDE" -Xlinker -L"$LIBGIT2_LIB" TaskSyncCoreTests' 2>&1) || status=$?
fi
printf '%s\n' "$out" | quiet
exit "$status"
