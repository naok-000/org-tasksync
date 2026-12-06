#!/usr/bin/env bash
# Build and test ios/TaskSyncCore on the Mac mini, from any machine with ssh.
# There is no Xcode there, so everything comes from the flake's Swift shell.
set -euo pipefail
cd "$(dirname "$0")/.."

host=${TASKSYNC_MAC_HOST:-naotaro-lab-macmini}
dir=org-tasksync-build

ssh "$host" "mkdir -p ~/$dir"
rsync -a --delete --exclude .git --exclude .build ./ "$host:$dir/"

# Build progress, compiler notices and passing test lines are noise; failures
# and the XCTest summary stay. A failing run makes ssh, and so this script,
# exit non-zero.
status=0
out=$(ssh "$host" "cd ~/$dir && nix develop -c bash -c 'cd ios/TaskSyncCore && swift run -Xlinker -L\$LIBGIT2_LIB TaskSyncCoreTests' 2>&1") || status=$?
printf '%s\n' "$out" | grep -v -E '^\[[0-9]+/[0-9]+\]|nix-wrapped compiler|overriding .-mmacos|evaluation warning|^Test Case .* (started|passed)|^Test Suite .* (started|passed)' | cut -c1-300 || true
exit "$status"
