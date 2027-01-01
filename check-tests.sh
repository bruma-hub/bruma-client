#!/bin/sh
# SPDX-FileCopyrightText: 2026 Bruma project
# SPDX-License-Identifier: GPL-3.0-or-later
# Fails unless the result bundles in a folder hold each test of the build exactly once: check-tests.sh <xctestrun> <folder>
set -eu
xctestrun=$1
out=$2
xcodebuild test-without-building -xctestrun "$xctestrun" -destination 'platform=macOS' \
  -enumerate-tests -test-enumeration-style flat -test-enumeration-format json -test-enumeration-output-path "$out/enumeration.json" > "$out/enumeration.log" 2>&1
# A test case class without tests of its own is listed too, as two names without parentheses.
jq -r '.values[].enabledTests[].identifier' "$out/enumeration.json" | grep -vE '^[^/]+/[^/()]+$' | sed 's/()$//' | sort > "$out/built.txt"
for bundle in "$out"/*.xcresult; do
  xcrun xcresulttool get test-results tests --path "$bundle" |
    jq -r '.. | objects | select(.nodeType == "Unit test bundle") | .name as $target | .. | objects | select(.nodeType == "Test Case") | $target + "/" + .nodeIdentifier'
done | sed 's/()$//' | sort > "$out/executed.txt"
echo "Tests in the build: $(wc -l < "$out/built.txt"), executed: $(wc -l < "$out/executed.txt")"
[ -s "$out/built.txt" ] && diff "$out/built.txt" "$out/executed.txt" > "$out/difference.txt" || { echo 'The parts did not run each test once:'; head -20 "$out/difference.txt"; exit 1; }
