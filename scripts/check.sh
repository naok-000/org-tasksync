#!/usr/bin/env bash
# Run every check that needs no Mac before a push: the Linux CI job
# (.github/workflows/check.yml, emacs-and-models) and the Swift core's tests,
# so CI never fails on something a local run would have caught.
set -euo pipefail
cd "$(dirname "$0")/.."

scripts/test.sh
scripts/test-swift.sh
model/sync/check.sh
model/tree/check.sh
model/autosync/check.sh
nix develop -c prettier --check '**/*.md'
