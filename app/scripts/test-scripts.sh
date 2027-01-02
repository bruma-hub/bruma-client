#!/bin/sh
# SPDX-FileCopyrightText: 2027 Bruma project
# SPDX-License-Identifier: GPL-3.0-or-later
# Checks what the scripts and the project must keep, without building: test-scripts.sh
set -eu
cd "$(dirname "$0")/.."
failed=0
fail() {
    echo "FAIL: $1"
    failed=1
}

# What About shows before the licences of others.
header=$(sed '/====/,$d' App/Resources/Credits.rtf)
for words in 'no warranty' 'Source code'; do
    case $header in *"$words"*) ;; *) fail "the head of Credits.rtf does not say \"$words\"" ;; esac
done

# The app and its two extensions.
[ "$(grep -c '^ *NSHumanReadableCopyright: © .*Bruma project$' project.yml)" -eq 3 ] || fail 'project.yml does not give all three targets a copyright'

[ "$failed" -eq 0 ] && echo PASS
exit "$failed"
