#!/bin/sh
# SPDX-FileCopyrightText: 2027 Bruma project
# SPDX-License-Identifier: GPL-3.0-or-later
# Builds the notarized disk image of a version and its source archive: release.sh [--dry-run] <version>
# NOTARY_PROFILE names a notarytool keychain profile (default bruma-notary). Nothing is uploaded and no tag is made.
set -eu

die() {
    echo "error: $*" >&2
    exit 1
}
usage='release.sh [--dry-run] <version>'
dry_run=
if [ "${1:-}" = --dry-run ]; then dry_run=1; shift; fi
[ $# -eq 1 ] || die "one version expected: $usage"
version=$1
case $version in '' | *[!0-9.]* | .* | *.) die "$version is not a version number: $usage" ;; esac

app_dir=$(cd "$(dirname "$0")/.." && pwd)
repo=$(cd "$app_dir/.." && pwd)
profile=${NOTARY_PROFILE:-bruma-notary}
out=$app_dir/build/release/$version

setting() { sed -n "s/^$1 *= *//p" "$app_dir/Config/Identity.xcconfig"; }
name=$(setting CLIENT_NAME)
team=$(setting DEVELOPMENT_TEAM)
[ -n "$name" ] || die 'Config/Identity.xcconfig gives no CLIENT_NAME'
[ -n "$team" ] || die 'Config/Identity.xcconfig gives no DEVELOPMENT_TEAM'
app=$out/export/$name.app
image=$out/$name-$version.dmg

commit=$(git -C "$repo" rev-parse --verify 'HEAD^{commit}') || die "$repo has no commit"
check_tree() {
    changes=$(git -C "$repo" status --porcelain) || die 'git status failed'
    [ -z "$changes" ] || die "the tree has uncommitted changes:
$changes"
    [ "$(git -C "$repo" rev-parse HEAD)" = "$commit" ] || die 'HEAD moved while the release was built'
}
check_tree
marketing=$(sed -n 's/^ *MARKETING_VERSION: *"\([^"]*\)".*/\1/p' "$app_dir/project.yml")
[ "$marketing" = "$version" ] || die "MARKETING_VERSION in project.yml is \"$marketing\", not \"$version\""
if git -C "$repo" rev-parse --quiet --verify "refs/tags/v$version" >/dev/null; then die "the tag v$version exists already"; fi
# An update is only offered if this number grows.
build_of() { sed -n 's/^ *CURRENT_PROJECT_VERSION: *"\([0-9]*\)".*/\1/p'; }
build=$(build_of <"$app_dir/project.yml")
[ -n "$build" ] || die 'CURRENT_PROJECT_VERSION in project.yml is not a number'
for tag in $(git -C "$repo" tag --list 'v*'); do
    earlier=$(git -C "$repo" show "$tag:app/project.yml" | build_of) || die "project.yml of $tag cannot be read"
    [ -z "$earlier" ] || [ "$build" -gt "$earlier" ] || die "CURRENT_PROJECT_VERSION is $build, and $tag already had $earlier"
done
[ ! -e "$out" ] || die "$out exists already; remove it to build $version again"

# The source that goes with the image must be publishable, so this is known before anything is built.
[ -f "$repo/ci/make-public-copy.sh" ] || die 'ci/make-public-copy.sh is missing: the source archive cannot be made from this tree'
work=$(mktemp -d) || die 'mktemp failed'
mounted=
finish() {
    [ -z "$mounted" ] || hdiutil detach "$mounted" >/dev/null || echo "Still mounted: $mounted" >&2
    rm -rf "${work:?}"
}
trap finish EXIT
sh "$repo/ci/make-public-copy.sh" "$commit" "$work/copy" >"$work/public-copy.log" 2>&1 || {
    tail -n 20 "$work/public-copy.log" >&2
    die "ci/make-public-copy.sh refuses $commit (its last lines are above); to read the copy: sh ci/make-public-copy.sh $commit <empty folder>"
}

if [ -n "$dry_run" ]; then
    cat <<PLAN
Dry run of $name $version at $commit. A release would, in this order:
 1. find the "Developer ID Application" identity of the team in the keychain, and try the notary profile "$profile"
 2. archive the Release configuration of the commit alone, for arm64 and x86_64
 3. export it with Config/ExportOptions.plist
 4. check the app: scripts/check-bundle.sh --release
 5. write the source archive of the commit: scripts/source-archive.sh
 6. notarize and staple the app
 7. make the disk image, sign, notarize and staple it
 8. assess the image, and check the app inside it
Output: $out
Nothing was built, signed or sent.
PLAN
    exit 0
fi

for tool in xcodegen xcodebuild xcrun hdiutil codesign spctl ditto security; do
    command -v "$tool" >/dev/null || die "$tool is not installed"
done
identity=$(security find-identity -v -p codesigning | grep "\"Developer ID Application: .*($team)\"" | awk 'NR == 1 { print $2 }') || true
[ -n "$identity" ] || die "the keychain holds no valid \"Developer ID Application\" identity of the team $team"
xcrun notarytool history --keychain-profile "$profile" >/dev/null 2>&1 ||
    die "the notary profile \"$profile\" does not work; store it with: xcrun notarytool store-credentials $profile"

mkdir -p "$out/tree"
# Built from the commit alone: a file that git ignores would be compiled and be missing from the source.
git -C "$repo" archive --output="$work/tree.tar" "$commit" || die 'git archive failed'
tar -x -f "$work/tree.tar" -C "$out/tree" || die 'the files of the commit could not be written'
cd "$out/tree/app"
logged() { # <log name> <command...>
    log=$out/$1.log
    step=$1
    shift
    "$@" >"$log" 2>&1 || {
        grep -E 'error:|\*\* ' "$log" | tail -n 20 >&2 || true
        die "$step failed; see $log"
    }
}

echo "Archiving $name $version ($commit)"
logged generate xcodegen generate --quiet
resolved_dir=Client.xcodeproj/project.xcworkspace/xcshareddata/swiftpm
resolved=Package.resolved
[ -f "$resolved" ] || resolved=../Packages/NextcloudFileProviderKit/Package.resolved
mkdir -p "$resolved_dir"
cp "$resolved" "$resolved_dir/Package.resolved"
# Its own derived data: the sources archived below are then the ones this build fetched and compiled.
logged archive xcodebuild archive -project Client.xcodeproj -scheme App -configuration Release \
    -destination 'generic/platform=macOS' -archivePath "$out/$name.xcarchive" -derivedDataPath "$out/derived" \
    -onlyUsePackageVersionsFromResolvedFile 'ARCHS=arm64 x86_64' ONLY_ACTIVE_ARCH=NO
logged export xcodebuild -exportArchive -archivePath "$out/$name.xcarchive" -exportPath "$out/export" \
    -exportOptionsPlist Config/ExportOptions.plist
[ -d "$app" ] || die "the export made no $app; see $out/export.log"
built=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' -c 'Print :CFBundleVersion' "$app/Contents/Info.plist") ||
    die "$app does not say its version"
[ "$built" = "$version
$build" ] || die "$app says it is $(echo "$built" | tr '\n' ' '), not $version $build"
sh scripts/check-bundle.sh --release "$app" || die "check-bundle.sh refuses $app"
check_tree
CHECKOUTS=$out/derived/SourcePackages/checkouts sh "$app_dir/scripts/source-archive.sh" "$commit" "$out" || die 'the source archive could not be made'

notarize() { # <file> <name of its logs>
    result=$out/notary-$2.json
    xcrun notarytool submit "$1" --keychain-profile "$profile" --wait --output-format json >"$result" ||
        die "notarytool could not submit $1; see $result"
    status=$(plutil -extract status raw -o - "$result") || die "notarytool gave no status; see $result"
    [ "$status" = Accepted ] && return
    id=$(plutil -extract id raw -o - "$result") || die "Apple answered \"$status\" for $1; see $result"
    xcrun notarytool log "$id" --keychain-profile "$profile" "$out/notary-$2-log.json" >/dev/null ||
        die "Apple answered \"$status\" for $1, and its log (id $id) could not be fetched"
    die "Apple answered \"$status\" for $1; see $out/notary-$2-log.json"
}
staple() { xcrun stapler staple "$1" >"$out/staple.log" 2>&1 || die "stapling $1 failed; see $out/staple.log"; }

echo 'Notarizing the app'
ditto -c -k --keepParent "$app" "$work/$name.zip" || die 'ditto could not zip the app'
notarize "$work/$name.zip" app
staple "$app"

echo 'Making the disk image'
mkdir "$work/image"
ditto "$app" "$work/image/$name.app" || die 'ditto could not copy the app'
ln -s /Applications "$work/image/Applications"
logged image hdiutil create -volname "$name" -srcfolder "$work/image" -format UDZO "$image"
codesign --sign "$identity" --timestamp "$image" || die "codesign could not sign $image"
notarize "$image" image
staple "$image"

spctl --assess --type open --context context:primary-signature "$image" || die "Gatekeeper refuses $image"
# What people get is the app inside the image.
mkdir "$work/mounted"
hdiutil attach -nobrowse -readonly -mountpoint "$work/mounted" "$image" >/dev/null || die "$image cannot be opened"
mounted=$work/mounted
sh scripts/check-bundle.sh --release "$mounted/$name.app" || die "check-bundle.sh refuses the app inside $image"
spctl --assess --type execute "$mounted/$name.app" || die "Gatekeeper refuses the app inside $image"

# An update feed for this image belongs here, once the app has an updater.
echo "Done. Nothing was uploaded or tagged. In $out:"
for file in "$image" "$out/Bruma-$version-source.tar.gz"; do
    (cd "$out" && shasum -a 256 "${file##*/}") || die "$file is missing"
done
