#!/bin/sh
# SPDX-FileCopyrightText: 2026 Bruma project
# SPDX-License-Identifier: GPL-3.0-or-later
# Prints the XCTest total and the slowest tests of an xcodebuild log, and fails if the tests did not run to the end: summarize-tests.sh <log>
awk '{ for (i = 1; i < NF; i++) if ($i == "Executed" && $(i + 1) + 0 > most) { most = $(i + 1) + 0; total = $0 } } END { print total }' "$1"
grep 'Test run with' "$1"
sed -nE 's/^.*(Test .*) passed after ([0-9]+)\.[0-9]+ seconds.*$/\2 s  \1/p' "$1" | sort -rn | head -8
# A process which ends early is started again, and its summary then counts only what ran after that.
awk '
  /^Restarting after unexpected exit/ { restarted = 1 }
  /^◇ Test .* started\.$/ && !/^◇ Test (run|case) / { if (!seen[$0]++) started++ }
  match($0, /Test run with [0-9]+ tests/) { split(substr($0, RSTART), word, " "); ran += word[4] }
  END {
    if (!restarted && ran >= started) exit 0
    printf "The tests did not run to the end: %d started, %d summed up%s.\n", started, ran, restarted ? ", and a process was started again" : ""
    exit 1
  }
' "$1"
