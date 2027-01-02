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
for words in 'no warranty' 'Source code' 'marks of the owner' 'all rights reserved'; do
    case $header in *"$words"*) ;; *) fail "the head of Credits.rtf does not say \"$words\"" ;; esac
done

# The app and its two extensions.
[ "$(grep -c '^ *NSHumanReadableCopyright: © .*Bruma project$' project.yml)" -eq 3 ] || fail 'project.yml does not give all three targets a copyright'

grep -q 'All rights are reserved' ../MARKS.md 2>/dev/null || fail 'MARKS.md does not reserve the rights to the icon'

# The artwork can be left out, and everything else must still pass without it.
grep -qx 'CLIENT_APP_ICON = PlaceholderIcon' Config/Identity.xcconfig || fail 'the icon is not the placeholder without the artwork'
if [ -d Artwork ]; then
    grep -q 'All rights reserved' Artwork/NOTICE.md || fail 'Artwork/NOTICE.md does not reserve the rights'
    grep -qx 'CLIENT_APP_ICON = AppIcon' Artwork/Icon.xcconfig || fail "the icon is not Bruma's beside the artwork"
    # The icon is the owner's artwork, unchanged. Only a checkout beside the artwork can compare the two.
    assets=${BRUMA_ASSETS:-../../bruma-assets}
    icons=Artwork/Assets.xcassets/AppIcon.appiconset
    for size in 16 32 64 128 256 512 1024; do
        file=bruma-icon-$size.png
        [ -f "$icons/$file" ] && grep -q "\"$file\"" "$icons/Contents.json" || fail "the app icon lacks $file"
        [ ! -d "$assets" ] || cmp -s "$icons/$file" "$assets/png/$file" || fail "$file is not the owner's file"
    done
fi

# Nothing outside the artwork's folder needs it.
plain=$(mktemp -d)
mkdir "$plain/app"
tar -c --exclude ./build --exclude ./Artwork --exclude './*.xcodeproj' --exclude ./Generated --exclude .build . | tar -x -C "$plain/app"
ln -s "$PWD/../Packages" "$plain/Packages"
if (cd "$plain/app" && xcodegen generate --quiet) >/dev/null 2>&1; then
    ! grep -q 'Artwork/\|AppIcon\.appiconset' "$plain"/app/*.xcodeproj/project.pbxproj || fail 'the project without the artwork still names it'
else
    fail 'the project cannot be generated without the artwork'
fi
rm -rf "${plain:?}"

# Only the update key may let an update in: the updater's fallback to the certificate stays off.
grep -qx ' *SUSignedFeedFailureExpirationInterval: 0' project.yml && grep -qx ' *SURequireSignedFeed: true' project.yml &&
    grep -qx ' *SUVerifyUpdateBeforeExtraction: true' project.yml || fail 'project.yml lets an update in without the signature of the update key'

# The app's pins are the engine's and the updater's.
/usr/bin/python3 -I -c 'import json, re, sys
app, engine = ({p["identity"]: p["state"] for p in json.load(open(f))["pins"]} for f in sys.argv[1:3])
updater = app.pop("sparkle", {})
exact = re.search(r"^  Sparkle: .*exactVersion: \"([0-9.]+)\"", open("project.yml").read(), re.M).group(1)
sys.exit(not (app == engine and updater.get("version") == exact))' Package.resolved ../Packages/NextcloudFileProviderKit/Package.resolved ||
    fail 'app/Package.resolved is not the engine'\''s pins and the updater that project.yml names'

# Everything below runs the release and check scripts with stubs first on PATH: nothing is built, signed or sent.
scripts=$PWD/scripts
scratch=$(mktemp -d)
trap 'rm -rf "${scratch:?}"' EXIT
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 GIT_AUTHOR_NAME=test GIT_AUTHOR_EMAIL=test@example.invalid
export GIT_COMMITTER_NAME=test GIT_COMMITTER_EMAIL=test@example.invalid
real_git=$(command -v git)
export real_git
calls=$scratch/calls
export calls
stub() { # <folder> <name>, with the body on standard input
    mkdir -p "$1"
    { printf '#!/bin/sh\n'; cat; } >"$1/$2"
    chmod +x "$1/$2"
}
expect() { # <description> <command...>
    what=$1
    shift
    "$@" >/dev/null 2>&1 || fail "$what"
}
says() { grep -qF -- "$1" "$scratch/output"; }
silent_on() { ! grep -qE -- "$1" "$calls"; }

# ---- release.sh

bin=$scratch/release-bin
stub "$bin" git <<'STUB'
echo "git $*" >>"$calls"
exec "$real_git" "$@"
STUB
for tool in xcodegen codesign spctl gh curl; do
    stub "$bin" "$tool" <<STUB
echo "$tool \$*" >>"\$calls"
STUB
done
stub "$bin" security <<'STUB'
echo "security $*" >>"$calls"
echo '  1) 0123456789ABCDEF "Developer ID Application: Test (TESTTEAM00)"'
STUB
stub "$bin" hdiutil <<'STUB'
echo "hdiutil $*" >>"$calls"
[ "$1" = create ] || exit 0
for last; do :; done
: >"$last"
STUB
stub "$bin" ditto <<'STUB'
echo "ditto $*" >>"$calls"
for last; do :; done
case $1 in -c) : >"$last" ;; *) mkdir -p "$last" ;; esac
STUB
stub "$bin" xcodebuild <<'STUB'
echo "xcodebuild $*" >>"$calls"
if [ "$1" = archive ]; then
    ls "$PWD" >"$calls.built"
    while [ "$1" != -derivedDataPath ]; do shift; done
    mkdir -p "$2/SourcePackages/artifacts/sparkle/Sparkle"
    cp -R "$updater_tools" "$2/SourcePackages/artifacts/sparkle/Sparkle/bin"
    exit 0
fi
while [ $# -gt 0 ]; do
    if [ "$1" = -exportPath ]; then
        mkdir -p "$2/Bruma.app/Contents"
        printf '<plist version="1.0"><dict><key>CFBundleShortVersionString</key><string>%s</string><key>CFBundleVersion</key><string>7</string><key>SUFeedURL</key><string>%s</string><key>SUPublicEDKey</key><string>%s</string><key>CFBundleIconName</key><string>%s</string></dict></plist>\n' \
            "${BUILT_VERSION:-9.9}" https://github.com/example/client/releases/latest/download/appcast.xml \
            "${BUILT_KEY:-$TEST_KEY}" "${BUILT_ICON:-AppIcon}" >"$2/Bruma.app/Contents/Info.plist"
    fi
    shift
done
STUB
stub "$bin" xcrun <<'STUB'
echo "xcrun $*" >>"$calls"
[ "$1 $2" != 'notarytool submit' ] || echo "{\"id\": \"request-1\", \"status\": \"${NOTARY_STATUS:-Accepted}\"}"
STUB

TEST_KEY=AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=
export TEST_KEY
updater_tools=$scratch/updater-tools
export updater_tools
stub "$updater_tools" generate_keys <<'STUB'
echo "generate_keys $*" >>"$calls"
echo "${HELD_KEY-$TEST_KEY}"
STUB
stub "$updater_tools" sign_update <<'STUB'
echo "sign_update $*" >>"$calls"
STUB
stub "$updater_tools" generate_appcast <<'STUB'
echo "generate_appcast $*" >>"$calls"
while [ $# -gt 1 ]; do
    case $1 in --download-url-prefix) prefix=$2 ;; -o) out=$2 ;; esac
    shift
done
ls "$1" >"$calls.feed"
printf '<enclosure url="%s%s" sparkle:edSignature="%s" />\n' "$prefix" "$(ls "$1")" "${SIGNATURE-c2ln}" >"$out"
STUB

# A project with the release script and stand-ins for what it calls.
project=$scratch/project
mkdir -p "$project/app/scripts" "$project/app/Config" "$project/ci" "$project/Packages/NextcloudFileProviderKit"
cp "$scripts/release.sh" "$project/app/scripts/"
cp Config/ExportOptions.plist "$project/app/Config/"
cat >"$project/app/Config/Identity.xcconfig" <<'XCCONFIG'
CLIENT_NAME = Bruma
DEVELOPMENT_TEAM = TESTTEAM00
CLIENT_UPDATE_FEED = https:/$()/github.com/example/client/releases/latest/download/appcast.xml
CLIENT_UPDATE_KEY = AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=
CLIENT_UPDATE_KEY_ACCOUNT = bruma
XCCONFIG
printf '    MARKETING_VERSION: "9.9"\n    CURRENT_PROJECT_VERSION: "7"\n' >"$project/app/project.yml"
echo '{}' >"$project/app/Package.resolved"
printf 'build/\n*.xcodeproj/\nLocal.swift\n' >"$project/.gitignore"
echo 'echo "check-bundle $1" >>"$calls"' >"$project/app/scripts/check-bundle.sh"
echo 'echo "source-archive $1 ${CHECKOUTS#*/build/}" >>"$calls"; : >"$2/Bruma-9.9-source.tar.gz"' >"$project/app/scripts/source-archive.sh"
echo 'mkdir -p "$2"' >"$project/ci/make-public-copy.sh"
"$real_git" -C "$project" init --quiet
"$real_git" -C "$project" add --all
"$real_git" -C "$project" commit --quiet -m project

release() { # <arguments of release.sh>; the status is in $status
    : >"$calls"
    status=0
    PATH="$bin:$PATH" sh "$project/app/scripts/release.sh" "$@" >"$scratch/output" 2>&1 || status=$?
}
refuses() { # <what is wrong> <message> <arguments>
    case_name=$1
    message=$2
    shift 2
    release "$@"
    [ "$status" -eq 1 ] && says "$message" && silent_on '^(xcodebuild|xcrun|security) ' ||
        fail "release.sh does not stop before building: $case_name"
}

echo new >"$project/untracked"
refuses 'an untracked file' 'uncommitted changes' 9.9
refuses 'a dry run of a dirty tree' 'uncommitted changes' --dry-run 9.9
rm "${project:?}/untracked"
echo '# edited' >>"$project/app/project.yml"
refuses 'an edited file' 'uncommitted changes' 9.9
"$real_git" -C "$project" checkout --quiet app/project.yml
refuses 'another version' 'MARKETING_VERSION' 9.8
refuses 'no version number' 'not a version number' ../9.9
"$real_git" -C "$project" tag v9.9
refuses 'a version that has a tag' 'tag v9.9 exists' 9.9
"$real_git" -C "$project" tag -d v9.9 >/dev/null

"$real_git" -C "$project" tag v1.0
refuses 'a build number that did not grow' 'already had 7' 9.9
"$real_git" -C "$project" tag -d v1.0 >/dev/null

# The settings of the updates, each committed for one run.
with_setting() { # <sed expression> <what is wrong> <message>
    sed -i.bak "$1" "$project/app/Config/Identity.xcconfig"
    rm "$project/app/Config/Identity.xcconfig.bak"
    "$real_git" -C "$project" commit --quiet -am setting
    refuses "$2" "$3" 9.9
    "$real_git" -C "$project" reset --quiet --hard HEAD~1
}
with_setting 's/^CLIENT_UPDATE_KEY =.*/CLIENT_UPDATE_KEY =/' 'no update key' 'gives no CLIENT_UPDATE_KEY'
with_setting 's/^CLIENT_UPDATE_KEY =.*/CLIENT_UPDATE_KEY = AAAA/' 'a key of the wrong length' 'is not a public key'
with_setting 's/^CLIENT_UPDATE_FEED = https/CLIENT_UPDATE_FEED = http/' 'a feed without https' 'not the appcast.xml'

release --dry-run 9.9
[ "$status" -eq 0 ] && says 'Nothing was built' && silent_on '^(xcodegen|xcodebuild|xcrun|security|codesign|spctl|hdiutil|ditto|curl) ' ||
    fail 'the dry run fails, or needs a certificate or the network'

NOTARY_STATUS=Invalid
export NOTARY_STATUS
release 9.9
[ "$status" -eq 1 ] && says 'notary-app-log.json' && silent_on 'stapler|^hdiutil ' ||
    fail 'release.sh does not stop at a refused notarization, naming its log'
unset NOTARY_STATUS
rm -rf "${project:?}/app/build"

BUILT_VERSION=9.8
export BUILT_VERSION
release 9.9
[ "$status" -eq 1 ] && says 'says it is 9.8' && silent_on 'notarytool submit' || fail 'release.sh does not read back the version of the app'
unset BUILT_VERSION
rm -rf "${project:?}/app/build"

: >"$project/app/Local.swift"
release 9.9
! grep -q Local.swift "$calls.built" && grep -q scripts "$calls.built" || fail 'release.sh builds a file that is not in the commit'
[ "$status" -eq 0 ] || fail "release.sh fails with every tool succeeding: $(tail -n 3 "$scratch/output")"
order=$(sed -nE 's/^(security) find-identity.*/identity/p; s/^xcrun notarytool (history|submit).*/\1/p; s/^xcrun stapler.*/staple/p
    s/^xcodebuild (archive) .*/\1/p; s/^xcodebuild -exportArchive.*/export/p; s/^(check-bundle|source-archive|spctl) .*/\1/p; s/^hdiutil create.*/hdiutil/p
    s/^codesign --sign.*/sign/p; s/^hdiutil (attach|detach).*/\1/p; s/^(generate_keys|generate_appcast|sign_update) .*/\1/p' "$calls" | tr '\n' ' ')
[ "$order" = 'identity history archive export generate_keys check-bundle source-archive submit staple hdiutil sign submit staple spctl attach check-bundle spctl detach generate_appcast sign_update sign_update ' ] ||
    fail "release.sh does its steps in this order: $order"
grep -q '^source-archive .* release/9.9/derived/SourcePackages/checkouts$' "$calls" &&
    grep -q '^xcodebuild archive .*-derivedDataPath [^ ]*/release/9.9/derived ' "$calls" ||
    fail 'release.sh does not archive the sources of its own build'
grep -q '^check-bundle --release$' "$calls" || fail 'release.sh does not check the bundle with --release'
silent_on '^gh |^curl |^git .*( push| tag [^-])|upload' || fail 'release.sh tags, pushes or uploads'
[ "$(cat "$calls.feed")" = Bruma-9.9.dmg ] || fail 'the update feed is made from more than the image'
grep -q '^generate_appcast --account bruma --download-url-prefix https://github.com/example/client/releases/download/v9.9/ ' "$calls" ||
    fail 'the update feed is not signed with the named account for the files of this release'
publish=$project/app/build/release/9.9/publish.sh
expect 'publish.sh is not a valid script' sh -n "$publish"
for words in 'gh release create v9.9 --repo example/client' 'Bruma-9.9.dmg Bruma-9.9-source.tar.gz appcast.xml' "Code of "; do
    expect "publish.sh lacks: $words" grep -qF -- "$words" "$publish"
done
release 9.9
[ "$status" -eq 1 ] && says 'exists already' || fail 'release.sh overwrites an earlier release'

# publish.sh, with GitHub stood in for: it must not make an older build the newest release.
stub "$scratch/publish-bin" gh <<'STUB'
echo "gh $*" >>"$calls"
[ "$2" != "${FAILING:-}" ] || exit 1
case "$1 $2" in
'api '*) echo "Code of $HEAD_SHORT" ;;
'release list') echo 'v9.8' ;;
'release download') echo "<sparkle:version>$NEWEST</sparkle:version>" ;;
esac
STUB
HEAD_SHORT=$("$real_git" -C "$project" rev-parse --short HEAD)
export HEAD_SHORT
for newest in 7 8 6; do
    : >"$calls"
    NEWEST=$newest PATH="$scratch/publish-bin:$PATH" sh "$publish" >"$scratch/output" 2>&1 || :
    if [ "$newest" -lt 7 ]; then
        grep -q '^gh release create ' "$calls" || fail 'publish.sh does not publish a newer build'
    else
        silent_on '^gh release create ' || fail "publish.sh publishes build 7 over build $newest"
    fi
done
for failing in list download; do
    : >"$calls"
    FAILING=$failing NEWEST=6 PATH="$scratch/publish-bin:$PATH" sh "$publish" >"$scratch/output" 2>&1 &&
        fail "publish.sh goes on after gh release $failing fails"
    silent_on '^gh release create ' || fail "publish.sh publishes after gh release $failing fails"
done
: >"$calls"
NEWEST= PATH="$scratch/publish-bin:$PATH" sh "$publish" >"$scratch/output" 2>&1 || :
silent_on '^gh release create ' || fail 'publish.sh publishes over a feed that names no build'
"$real_git" -C "$project" tag -d v9.9 >/dev/null 2>&1 || :

for wrong in 'BUILT_KEY=OTHERKEY=|does not hold the update feed and key' "BUILT_ICON=PlaceholderIcon|does not have Bruma's icon" 'HELD_KEY=OTHERKEY=|is not the one of CLIENT_UPDATE_KEY' 'SIGNATURE=|does not offer the signed image'; do
    rm -rf "${project:?}/app/build"
    export "${wrong%%|*}"
    release 9.9
    [ "$status" -eq 1 ] && says "${wrong#*|}" && [ ! -e "$publish" ] || fail "release.sh accepts: ${wrong#*|}"
    variable=${wrong%%|*}
    unset "${variable%%=*}"
done

# ---- check-bundle.sh --release

bin=$scratch/bundle-bin
stub "$bin" file <<'STUB'
case $2 in */MacOS/*) echo 'Mach-O executable' ;; *) echo data ;; esac
STUB
stub "$bin" otool <<'STUB'
printf 'Load command 0\n cmd LC_LOAD_DYLIB\n name /usr/lib/libSystem.B.dylib (offset 24)\n'
STUB
stub "$bin" lipo <<'STUB'
echo "${ARCHS_OF:-x86_64 arm64}"
STUB
stub "$bin" codesign <<'STUB'
case $* in
*--entitlements*Helper) echo "<dict>${HELPER_ENTITLEMENT:-}</dict>" ;;
*--entitlements*) echo "<dict>${ENTITLEMENT-$REACH}</dict>" ;;
*-dvv*)
    flags='0x10000(runtime)'
    team=TEAM
    case $* in *"/${UNHARDENED:-none}") flags='0x2(adhoc)' ;; esac
    case $* in *"/${OTHER_TEAM:-none}") team='not set' ;; esac
    printf '%s\n' "flags=$flags" "Authority=${AUTHORITY:-Developer ID Application: Test}" "${SIGNED_AT:-Timestamp=now}" "TeamIdentifier=$team"
    ;;
esac
STUB
bundle=$scratch/Test.app
mkdir -p "$bundle/Contents/MacOS"
info_plist() { # <keys besides the executable>
    printf '<plist version="1.0"><dict><key>CFBundleExecutable</key><string>Test</string><key>CFBundleIdentifier</key><string>test.app</string>%s</dict></plist>\n' \
        "$1" >"$bundle/Contents/Info.plist"
}
icon='<key>CFBundleIconName</key><string>AppIcon</string>'
feed='<key>SUFeedURL</key><string>https://example.invalid/appcast.xml</string><key>SUPublicEDKey</key><string>key</string><key>SUEnableInstallerLauncherService</key><true/>'
strict='<key>SURequireSignedFeed</key><true/><key>SUVerifyUpdateBeforeExtraction</key><true/><key>SURequireFeedBundleIdentifier</key><true/><key>SUSignedFeedFailureExpirationInterval</key><integer>0</integer>'
good=$icon$feed$strict
info_plist "$good"
mkdir -p "$bundle/Contents/Resources"
: >"$bundle/Contents/Resources/Assets.car"
: >"$bundle/Contents/MacOS/Test"
sparkle=$bundle/Contents/Frameworks/Sparkle.framework/Versions/B
for part in Sparkle Autoupdate Updater.app/Contents/MacOS/Updater XPCServices/Installer.xpc/Contents/MacOS/Installer; do
    mkdir -p "$(dirname "$sparkle/$part")"
    : >"$sparkle/$part"
done
for nested in Updater.app:Updater XPCServices/Installer.xpc:Installer; do
    printf '<plist version="1.0"><dict><key>CFBundleExecutable</key><string>%s</string></dict></plist>\n' "${nested#*:}" \
        >"$sparkle/${nested%:*}/Contents/Info.plist"
done
REACH='<string>test.app-spks</string><string>test.app-spki</string>'
export REACH
bundle_check() { # <expected message or nothing> <variable=value>...
    message=$1
    shift
    status=0
    env PATH="$bin:$PATH" "$@" sh "$scripts/check-bundle.sh" --release "$bundle" >"$scratch/output" 2>&1 || status=$?
    if [ -z "$message" ]; then
        [ "$status" -eq 0 ] || fail "check-bundle.sh --release refuses a good bundle: $(cat "$scratch/output")"
    else
        [ "$status" -ne 0 ] && says "$message" || fail "check-bundle.sh --release accepts: $message"
    fi
}
bundle_check ''
bundle_check 'not signed with a Developer ID' 'AUTHORITY=Apple Development: Test'
bundle_check 'without a secure timestamp' 'SIGNED_AT=Signed Time=now'
bundle_check 'has get-task-allow' 'ENTITLEMENT=<key>com.apple.security.get-task-allow</key><true/>'
bundle_check 'does not hold arm64' ARCHS_OF=x86_64
info_plist "$feed$strict"
bundle_check 'names no icon'
info_plist "$good"
rm "${bundle:?}/Contents/Resources/Assets.car"
bundle_check 'has no asset catalog'
: >"$bundle/Contents/Resources/Assets.car"

# The updater. A helper that is a bundle is already missed as the executable it names.
for missing in "Sparkle:the updater's Sparkle is missing" "Autoupdate:the updater's Autoupdate is missing" \
    'XPCServices/Installer.xpc/Contents/MacOS/Installer:an executable that does not exist'; do
    mv "$sparkle/${missing%%:*}" "$scratch/part-aside"
    bundle_check "${missing#*:}"
    mv "$scratch/part-aside" "$sparkle/${missing%%:*}"
done
bundle_check 'may not reach' 'ENTITLEMENT=<string>test.app-spks</string>'
bundle_check 'Autoupdate is signed without the hardened runtime' UNHARDENED=Autoupdate
bundle_check 'Installer is not signed by the app' OTHER_TEAM=Installer
info_plist "$icon"
bundle_check 'a release needs an update feed and its public key'
info_plist "$(echo "$good" | sed 's/https:/http:/')"
bundle_check 'the update feed is not https'
info_plist "$(echo "$good" | sed 's|<string>key</string>|<string></string>|')"
bundle_check 'a release needs an update feed and its public key'
info_plist "$(echo "$good" | sed 's|<integer>0</integer>|<integer>1728000</integer>|')"
bundle_check 'SUSignedFeedFailureExpirationInterval is not 0'
info_plist "$(echo "$good" | sed 's|<key>SURequireSignedFeed</key><true/>||')"
bundle_check 'SURequireSignedFeed is not true'
info_plist "$good"

# A helper that is no bundle.
mkdir -p "$bundle/Contents/Helpers"
mkdir -p "$bundle/Contents/Helpers/tool.d/MacOS"
: >"$bundle/Contents/Helpers/tool.d/MacOS/Helper"
bundle_check 'Helper has get-task-allow' 'HELPER_ENTITLEMENT=<key>com.apple.security.get-task-allow</key><true/>'

# ---- source-archive.sh

sources=$scratch/sources
mkdir -p "$sources/app/scripts" "$sources/ci" "$sources/Packages/NextcloudFileProviderKit" "$sources/checkouts"
cp "$scripts/source-archive.sh" "$sources/app/scripts/"
echo '    MARKETING_VERSION: "9.9"' >"$sources/app/project.yml"
cat >"$sources/ci/make-public-copy.sh" <<'STUB'
[ -z "${REFUSE:-}" ] || exit 1
mkdir -p "$2/app/scripts"
: >"$2/LICENSE"
: >"$2/app/scripts/build.sh"
STUB
repository() { # <folder> <file>
    "$real_git" init --quiet "$1"
    : >"$1/$2"
    "$real_git" -C "$1" add --all
    "$real_git" -C "$1" commit --quiet -m "$2"
}
repository "$scratch/part" part.c
repository "$sources/checkouts/First" first.swift
repository "$sources/checkouts/second.swift" second.swift
"$real_git" -C "$sources/checkouts/second.swift" -c protocol.file.allow=always submodule --quiet add "$scratch/part" external/part >/dev/null 2>&1
"$real_git" -C "$sources/checkouts/second.swift" commit --quiet -m submodule
pin() { printf '{"location": "%s", "state": {"revision": "%s"}}' "$1" "$("$real_git" -C "$sources/checkouts/$2" rev-parse HEAD)"; }
printf '{"pins": [%s, %s]}\n' "$(pin https://example.invalid/a/First First)" "$(pin https://example.invalid/b/second.swift.git second.swift)" \
    >"$sources/Packages/NextcloudFileProviderKit/Package.resolved"
printf 'checkouts/\nout/\n' >"$sources/.gitignore"
repository "$sources" README
archive() { # [variable=value]
    rm -rf "${sources:?}/out"
    status=0
    env CHECKOUTS="$sources/checkouts" "$@" sh "$sources/app/scripts/source-archive.sh" HEAD "$sources/out" >"$scratch/output" 2>&1 || status=$?
}
archive
[ "$status" -eq 0 ] || fail "source-archive.sh fails: $(cat "$scratch/output")"
tar -tzf "$sources/out/Bruma-9.9-source.tar.gz" >"$scratch/list" 2>/dev/null || :
for path in LICENSE app/scripts/build.sh dependencies/First/first.swift dependencies/second.swift/second.swift dependencies/second.swift/external/part/part.c; do
    expect "the source archive lacks $path" grep -qx "Bruma-9.9-source/$path" "$scratch/list"
done
expect 'the source archive holds git data or private files' sh -c '! grep -qE "(^|/)\.git(/|$)|CLAUDE|CHANGELOG" "$1"' sh "$scratch/list"
archive REFUSE=1
[ "$status" -ne 0 ] && says 'refuses' || fail 'source-archive.sh ignores a public copy that refuses the commit'
echo new >"$sources/checkouts/First/added.swift"
archive
[ "$status" -ne 0 ] && says 'changed or added files' || fail 'source-archive.sh leaves out a file added to a checkout'
rm "${sources:?}/checkouts/First/added.swift"
"$real_git" -C "$sources/checkouts/First" commit --quiet --allow-empty -m moved
archive
[ "$status" -ne 0 ] && says 'not at its pinned revision' || fail 'source-archive.sh takes a checkout that is not at its pin'

# The public copy holds neither e2e.sh nor its test.
if [ -f "$scripts/test-e2e.sh" ]; then
    sh "$scripts/test-e2e.sh" || failed=1
fi

[ "$failed" -eq 0 ] && echo PASS
exit "$failed"
