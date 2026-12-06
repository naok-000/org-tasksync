#!/usr/bin/env bash
# Run every check of the Linux CI job (.github/workflows/check.yml,
# emacs-and-models) before a push, so that job never fails on something
# a local run would have caught.
set -euo pipefail
cd "$(dirname "$0")/.."

scripts/test.sh
model/sync/check.sh
model/tree/check.sh
nix develop -c prettier --check '**/*.md'
