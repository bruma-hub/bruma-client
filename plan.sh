#!/bin/sh
# SPDX-FileCopyrightText: 2026 Bruma project
# SPDX-License-Identifier: GPL-3.0-or-later
# Writes the cache keys under which a passing run of each job is recorded: plan.sh >> "$GITHUB_OUTPUT"
# A key names everything in the repository that the job can read, so all but the files listed here counts. It also names the week, because GitHub updates its runner images under an unchanged workflow.
set -eu
key() {
  git ls-tree -r HEAD | grep -vE "$(printf '\t')($2)" | sha256sum | cut -c1-32 | sed "s/^/passed-$1-$(date -u +%G-%V)-/"
}
echo "engine_key=$(key engine 'app/|README\.md$|LICENSE$')"
# The app is built with the engine but not with the engine's tests.
echo "app_key=$(key app 'Packages/NextcloudFileProviderKit/Tests/|README\.md$|LICENSE$')"
