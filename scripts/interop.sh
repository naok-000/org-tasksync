#!/usr/bin/env bash
# End-to-end test: the Emacs package and the iPhone code (TaskSyncCore) take turns
# on one log directory. Set INTEROP_KEY to a Base64 key to also test encryption
# (needs CryptoKit, i.e. macOS).
set -euo pipefail
cd "$(dirname "$0")/.."
export INTEROP_DIR="${INTEROP_DIR:-$(mktemp -d)}"
echo "interop directory: $INTEROP_DIR"
emacs_step() {
  INTEROP_STEP=$1 emacs --batch -Q -L emacs -L emacs/test -l emacs/test/org-tasksync-interop.el \
    -f ert-run-tests-batch-and-exit
}
swift_step() {
  INTEROP_STEP=$1 swift test --package-path ios/TaskSyncCore --skip-build --filter "InteropTests/testStep${1}Phone"
}
swift build --build-tests --package-path ios/TaskSyncCore
emacs_step 0
swift_step 1
emacs_step 2
swift_step 3
emacs_step 4
echo "interop: OK"
