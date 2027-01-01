#!/bin/sh
# SPDX-FileCopyrightText: 2026 Bruma project
# SPDX-License-Identifier: GPL-3.0-or-later
# Prints the XCTest total and the slowest tests of an xcodebuild log: summarize-tests.sh <log>
awk '{ for (i = 1; i < NF; i++) if ($i == "Executed" && $(i + 1) + 0 > most) { most = $(i + 1) + 0; total = $0 } } END { print total }' "$1"
grep 'Test run with' "$1"
sed -nE 's/^.*(Test .*) passed after ([0-9]+)\.[0-9]+ seconds.*$/\2 s  \1/p' "$1" | sort -rn | head -8
