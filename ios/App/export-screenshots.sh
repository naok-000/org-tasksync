#!/usr/bin/env bash
# Export the screenshots a UI test run attached, one PNG per attachment named
# after it (`agenda-light.png`). Usage: export-screenshots.sh RESULT.xcresult OUT_DIR
set -euo pipefail
result=$1
out=$2
raw=$(mktemp -d)
mkdir -p "$out"
xcrun xcresulttool export attachments --path "$result" --output-path "$raw"
python3 - "$raw" "$out" <<'PY'
import json, re, shutil, sys
raw, out = sys.argv[1], sys.argv[2]
for test in json.load(open(f"{raw}/manifest.json")):
    for a in test["attachments"]:
        # Xcode names the attachment `<name>_<index>_<UUID>.<ext>`.
        name = re.sub(r"_\d+_[0-9A-Fa-f-]{36}(?=\.\w+$)", "", a["suggestedHumanReadableName"])
        shutil.copy(f"{raw}/{a['exportedFileName']}", f"{out}/{name}")
PY
ls "$out"
