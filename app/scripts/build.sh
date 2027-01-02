#!/bin/sh
# SPDX-FileCopyrightText: 2026 Bruma project
# SPDX-License-Identifier: GPL-3.0-or-later
# Generates the project and builds the app: build.sh [Debug | Release]
set -eu

configuration=${1:-Debug}
app_dir=$(cd "$(dirname "$0")/.." && pwd)
resolved_dir=$app_dir/Client.xcodeproj/project.xcworkspace/xcshareddata/swiftpm
log=$app_dir/build/build.log

cd "$app_dir"
mkdir -p build
xcodegen generate --quiet
mkdir -p "$resolved_dir"
cp ../Packages/NextcloudFileProviderKit/Package.resolved "$resolved_dir/"

status=0
xcodebuild build -project Client.xcodeproj -scheme App -configuration "$configuration" \
    -destination "platform=macOS,arch=$(uname -m)" -derivedDataPath build \
    -onlyUsePackageVersionsFromResolvedFile >"$log" 2>&1 || status=$?
grep -E 'error:|^\*\* BUILD' "$log" || true
[ "$status" -eq 0 ] || exit "$status"
sh scripts/check-bundle.sh build/Build/Products/"$configuration"/*.app
