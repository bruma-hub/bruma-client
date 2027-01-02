#!/bin/bash
# SPDX-FileCopyrightText: 2026 Bruma project
# SPDX-License-Identifier: GPL-3.0-or-later
# Runs the built tests of the package: the parallel suites first, then the serialized ones (BlockSyncTests) in two processes at once, and checks that every test ran once.
set -uo pipefail
cd "$GITHUB_WORKSPACE/Packages/NextcloudFileProviderKit"
xctestrun=$(ls "$GITHUB_WORKSPACE"/build/engine/Build/Products/*.xctestrun)
# The Thread Performance Checker writes a symbolicated report for each priority inversion, which takes up to a fifth of the time of the serialized suites. No test reads them.
# A value which was only this library goes with its key.
rpac='\/usr\/lib\/libRPAC\.dylib'
sed -i '' -e "/<key>DYLD_INSERT_LIBRARIES<\/key>/{N;/<string>$rpac<\/string>/d;}" -e "s/:$rpac//g" -e "s/>$rpac:/>/g" "$xctestrun"
out=$RUNNER_TEMP/tests
mkdir -p "$out"
serialized=NextcloudFileProviderKitTests/BlockSyncTests
# The second process takes everything else in the suite, so no test can be left out of both. The suites named here upload nothing in chunks: processes share the temporary folder where chunks are written.
apart="-only-testing:$serialized/KeptEditTests -only-testing:$serialized/DeletedOnServerTests -only-testing:$serialized/NeverUploadedTests"

run() {
  local part=$1
  shift
  # Ends a run in which a test hangs while its log can still be kept.
  perl -e 'alarm 1500; exec @ARGV' xcodebuild test-without-building -xctestrun "$xctestrun" -destination 'platform=macOS' \
    -resultBundlePath "$out/$part.xcresult" "$@" > "$out/$part.log" 2>&1
}

report() {
  local part=$1 status=$2 log=$out/$1.log
  echo "=== $part (exit $status)"
  grep -E '✘|error:|Test Case .* failed|Test run with|Executed [0-9]+ tests' "$log" | cut -c1-500 | tail -80
  [ "$status" != 142 ] || { echo 'Out of time. The last lines about tests:'; grep -aE '^(◇|✔|✘) |^Test Case' "$log" | cut -c1-200 | tail -15; }
  local complete=0
  sh "$GITHUB_WORKSPACE/summarize-tests.sh" "$log" || complete=1
  # Last and by themselves, because what the tests log can push them out of the lines above.
  grep -aE '✘ (Test|Suite) .*(recorded an issue|failed after)|Test Case .* failed' "$log" | cut -c1-500 | tail -40
  # xcodebuild also succeeds when a filter matches no test.
  grep -qE 'Test run with [1-9][0-9]* tests' "$log" || { echo 'No test ran.'; return 1; }
  [ "$complete" = 0 ] || return 1
  return "$status"
}

failed=0
run rest "-skip-testing:$serialized"; report rest $? || failed=1
run blocking-1 $apart & first=$!
run blocking-2 "-only-testing:$serialized" ${apart//-only-testing/-skip-testing} & second=$!
wait $first; report blocking-1 $? || failed=1
wait $second; report blocking-2 $? || failed=1

sh "$GITHUB_WORKSPACE/check-tests.sh" "$xctestrun" "$out" || failed=1
exit $failed
