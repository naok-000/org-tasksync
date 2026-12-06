#!/usr/bin/env python3
"""Print the UDID of the iPhone simulator to test on, read from
`xcrun simctl list -j devices available` on stdin: the newest iOS runtime,
26 or later, preferring the iPhone 16e, which has the iPhone 14's screen
(390 x 844 points, with a notch), then a numbered iPhone, then any iPhone."""
import json
import re
import sys

best = None
for runtime, devices in json.load(sys.stdin)["devices"].items():
    m = re.search(r"iOS-(\d+)-(\d+)", runtime)
    if not m or int(m.group(1)) < 26:
        continue
    version = (int(m.group(1)), int(m.group(2)))
    for d in devices:
        name = d["name"]
        if name == "iPhone 16e":
            rank = 0
        elif re.fullmatch(r"iPhone \d+", name):
            rank = 1
        elif name.startswith("iPhone"):
            rank = 2
        else:
            continue
        key = (version, -rank)
        if best is None or key > best[0]:
            best = (key, d["udid"], f"{name}, iOS {version[0]}.{version[1]}")
if best is None:
    sys.exit("No iPhone simulator with iOS 26 or later")
print(f"Simulator: {best[2]}", file=sys.stderr)
print(best[1])
