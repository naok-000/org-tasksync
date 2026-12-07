#!/usr/bin/env python3
"""Report the UI tests that failed at least once and passed on a retry, read
from `xcrun xcresulttool get test-results tests --path RESULT.xcresult` on
stdin: one GitHub warning annotation each on stdout, and a line each in
$GITHUB_STEP_SUMMARY (stdout when it is unset), which says so when no test
needed a retry. Tests that failed every attempt are left to xcodebuild's exit
status."""
import json
import os
import sys


def walk(node, suite=None):
    """Yield (suite name, test case node) for every test case under node."""
    if node.get("nodeType") == "Test Case":
        yield suite, node
        return
    if node.get("nodeType") == "Test Suite":
        suite = node["name"]
    for child in node.get("children", []):
        yield from walk(child, suite)


def descendants(node):
    for child in node.get("children", []):
        yield child
        yield from descendants(child)


def escape(text):
    return text.replace("%", "%25").replace("\r", "%0D").replace("\n", "%0A")


flaky = []
for root in json.load(sys.stdin)["testNodes"]:
    for suite, test in walk(root):
        attempts = [c for c in test.get("children", []) if c["nodeType"] == "Repetition"]
        final = attempts[-1]["result"] if attempts else test["result"]
        below = list(descendants(test))
        if final != "Passed" or not any(n.get("result") == "Failed" for n in below):
            continue
        messages = [n["name"] for n in below if n["nodeType"] == "Failure Message"]
        failed = sum(a["result"] == "Failed" for a in attempts)
        name = f"{suite}.{test['name'].removesuffix('()')}"
        flaky.append((name, messages[0] if messages else "no failure message", failed, len(attempts)))

lines = ["### UI test retries", ""]
for name, message, failed, total in flaky:
    print(f"::warning title=Flaky UI test::{escape(f'{name}: {message}')}")
    lines.append(f"- `{name}` failed {failed} of {total} attempts, first: {message}")
if not flaky:
    lines.append("No UI test needed a retry.")
summary = os.environ.get("GITHUB_STEP_SUMMARY")
with open(summary, "a") if summary else sys.stdout as out:
    out.write("\n".join(lines) + "\n")
