#!/bin/sh
# SPDX-FileCopyrightText: 2026 Bruma project
# SPDX-License-Identifier: GPL-3.0-or-later
# Fails if a binary of the built app loads a library that is neither part of macOS nor inside the bundle, or, unless the
# build is unsigned, if a binary is not validly signed by the app's team or an executable lacks library validation:
# check-bundle.sh [--unsigned | --release] <app>. With --release it also fails unless every binary is signed with a
# Developer ID and a secure timestamp and holds both architectures, and no executable has get-task-allow.
# It also fails without the app icon, and where an app with an update feed lacks a part of the updater.
set -eu

unsigned=
release=
case ${1:-} in
--unsigned) unsigned=1; shift ;;
--release) release=1; shift ;;
esac

# A tool that fails or says something unexpected ends the check at once: nothing may pass because it was not read.
die() {
    echo "error: $*" >&2
    exit 1
}
[ $# -eq 1 ] || die "one app expected, got $#: check-bundle.sh [--unsigned | --release] <app>"
app=$(realpath "$1") || die "realpath failed on $1"
work=$(mktemp -d) || die "mktemp failed"
trap 'rm -rf "$work"' EXIT

fail() {
    echo "error: $*" >&2
    echo >>"$work/failures"
}
is_macho() {
    kind=$(file -b "$1") || die "file failed on $1"
    case $kind in
    '' | *'cannot open'* | *'no read permission'* | ERROR*) die "file could not read $1: $kind" ;;
    *Mach-O*) return 0 ;;
    esac
    return 1
}
# Writes to $3 the values of the load commands of $1, in every architecture, whose name matches $2.
commands() {
    otool -arch all -l "$1" >"$work/otool" || die "otool failed on $1"
    awk -v wanted="^($2)\$" '
        /^Load command/ { seen = 1 }
        $1 == "cmd" { found = $2 ~ wanted }
        found && ($1 == "name" || $1 == "path") { sub(/^ *(name|path) /, ""); sub(/ \(offset [0-9]+\)$/, ""); print; found = 0 }
        END { if (!seen) exit 3 }' "$work/otool" >"$3" || die "otool printed no load command for $1, or awk failed on its output"
}
# Sets executable to the main executable of the bundle $1.
find_executable() {
    name=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleExecutable' "$1/Contents/Info.plist") || die "PlistBuddy failed on $1/Contents/Info.plist"
    executable=$1/Contents/MacOS/$name
    [ -f "$executable" ] || die "PlistBuddy names an executable that does not exist: $executable"
}
expand() { # <path of a load command> <binary that declares it> <executable of the process>
    case $1 in
    @executable_path*) echo "${3%/*}${1#@executable_path}" ;;
    @loader_path*) echo "${2%/*}${1#@loader_path}" ;;
    *) echo "$1" ;;
    esac
}
in_bundle() {
    [ -e "$1" ] || return 1
    target=$(realpath "$1") || die "realpath failed on $1"
    case $target in "$app"/*) ;; *) return 1 ;; esac
    is_macho "$target" || die "file does not call the loaded library $target Mach-O"
}
is_found_by_rpath() { # <library> <binary that declares the rpaths> <executable of the process>
    commands "$2" LC_RPATH "$work/rpaths"
    while IFS= read -r rpath; do
        case $rpath in
        # The Swift libraries of macOS exist only in dyld's cache.
        /usr/lib/swift) case $1 in @rpath/libswift*) return 0 ;; esac ;;
        esac
        candidate=$(expand "$rpath" "$2" "$3")/${1#@rpath/}
        if in_bundle "$candidate"; then return 0; fi
    done <"$work/rpaths"
    return 1
}
is_found() { # <library> <loading binary> <executable of its process>
    case $1 in
    /usr/lib/* | /System/*) return 0 ;;
    @rpath/*) is_found_by_rpath "$1" "$2" "$3" || is_found_by_rpath "$1" "$3" "$3" ;;
    *) in_bundle "$(expand "$1" "$2" "$3")" ;;
    esac
}
# Sets signature to what codesign says about $1, and team to its team.
read_signature() {
    signature=$(codesign -dvv "$1" 2>&1) || die "codesign failed on $1: $signature"
    case $signature in *TeamIdentifier=*) ;; *) die "codesign named no team field for $1" ;; esac
    team=${signature##*TeamIdentifier=}
    team=${team%%
*}
}
check_hardening() { # <main executable>
    read_signature "$1"
    flags=${signature#*flags=}
    case ${flags%% *} in
    *runtime*) ;;
    *) fail "${1#"$app"/} is signed without the hardened runtime" ;;
    esac
    entitlements=$(codesign -d --entitlements - --xml "$1" 2>"$work/codesign") || die "codesign could not read the entitlements of $1"
    case $entitlements in
    *com.apple.security.cs.disable-library-validation*) fail "${1#"$app"/} turns library validation off" ;;
    esac
    if [ -n "$release" ]; then
        case $entitlements in
        *com.apple.security.get-task-allow*) fail "${1#"$app"/} has get-task-allow" ;;
        esac
    fi
}
# What notarization and both kinds of Mac need of a binary whose signature is in $signature.
check_release() { # <binary>
    case $signature in *'Authority=Developer ID Application:'*) ;; *) fail "${1#"$app"/} is not signed with a Developer ID Application certificate" ;; esac
    case $signature in *'
Timestamp='*) ;; *) fail "${1#"$app"/} is signed without a secure timestamp" ;; esac
    archs=$(lipo -archs "$1") || die "lipo failed on $1"
    for arch in arm64 x86_64; do
        case " $archs " in *" $arch "*) ;; *) fail "${1#"$app"/} does not hold $arch" ;; esac
    done
}

info() { /usr/libexec/PlistBuddy -c "Print :$1" "$app/Contents/Info.plist" 2>/dev/null; }
icon=$(info CFBundleIconName) || icon=
[ -n "$icon" ] || fail 'the app names no icon (CFBundleIconName)'
[ -f "$app/Contents/Resources/Assets.car" ] || fail 'the app has no asset catalog (Contents/Resources/Assets.car)'

find "$app" -type d \( -name '*.app' -o -name '*.appex' -o -name '*.xpc' \) >"$work/bundles" || die "find failed in $app"
find "$app" -type f >"$work/files" || die "find failed in $app"

# The app itself may be a copy under another name, which the search above would not list.
case $app in *.app) ;; *) echo "$app" >>"$work/bundles" ;; esac
while IFS= read -r bundle; do
    find_executable "$bundle"
    is_macho "$executable" || die "file does not call $executable Mach-O"
    [ -n "$unsigned" ] || check_hardening "$executable"
done <"$work/bundles"

: >"$work/binaries"
while IFS= read -r file; do
    if is_macho "$file"; then echo "$file" >>"$work/binaries"; fi
done <"$work/files"
[ -s "$work/binaries" ] || die "file found no binary in $app"

if [ -z "$unsigned" ]; then
    codesign --verify --deep --strict "$app" || fail "the signature of $app is not valid"
    read_signature "$app"
    app_team=$team
    case $app_team in '' | 'not set') die "$app is not signed by a team" ;; esac
fi

count=0
while IFS= read -r binary; do
    count=$((count + 1))
    # The process that loads a binary is that of the innermost bundle holding it.
    bundle=${binary%/*}
    while [ "$bundle" != "$app" ]; do
        case $bundle in *.app | *.appex | *.xpc) break ;; esac
        bundle=${bundle%/*}
    done
    find_executable "$bundle"
    commands "$binary" 'LC_LOAD_DYLIB|LC_LOAD_WEAK_DYLIB|LC_REEXPORT_DYLIB|LC_LAZY_LOAD_DYLIB|LC_LOAD_UPWARD_DYLIB' "$work/libraries"
    # Every binary loads at least libSystem or, as a stub, its own code.
    [ -s "$work/libraries" ] || die "otool lists no library that $binary loads"
    while IFS= read -r library; do
        is_found "$library" "$binary" "$executable" || fail "${binary#"$app"/} loads $library, which is not in the bundle"
    done <"$work/libraries"
    if [ -z "$unsigned" ]; then
        if ! codesign --verify --strict "$binary"; then
            fail "${binary#"$app"/} is not validly signed"
        else
            read_signature "$binary"
            [ "$team" = "$app_team" ] || fail "${binary#"$app"/} is not signed by the app's team"
            if [ -n "$release" ]; then
                check_release "$binary"
                # A helper that is no bundle is an executable too.
                kind=$(file -b "$binary") || die "file failed on $binary"
                case $kind in *executable*) check_hardening "$binary" ;; esac
            fi
        fi
    fi
done <"$work/binaries"

# An app with an update feed needs the updater and everything it starts outside the sandbox. A released one needs the feed.
feed=$(info SUFeedURL) && has_feed=1 || has_feed=
if [ -n "$has_feed" ] || [ -n "$release" ]; then
    case $feed in '' | https://*) ;; *) fail "the update feed is not https: $feed" ;; esac
    if [ -n "$release" ]; then
        public_key=$(info SUPublicEDKey) || public_key=
        [ -n "$has_feed" ] && [ -n "$feed" ] && [ -n "$public_key" ] || fail 'a release needs an update feed and its public key'
        # Without these an update that the key did not sign can be installed.
        for setting in SURequireSignedFeed:true SUVerifyUpdateBeforeExtraction:true SURequireFeedBundleIdentifier:true SUSignedFeedFailureExpirationInterval:0; do
            [ "$(info "${setting%:*}")" = "${setting#*:}" ] || fail "${setting%:*} is not ${setting#*:}"
        done
    fi
    [ "$(info SUEnableInstallerLauncherService)" = true ] || fail 'SUEnableInstallerLauncherService is not set'
    sparkle=$app/Contents/Frameworks/Sparkle.framework/Versions/B
    for part in Sparkle Autoupdate Updater.app/Contents/MacOS/Updater XPCServices/Installer.xpc/Contents/MacOS/Installer; do
        [ -f "$sparkle/$part" ] || fail "the updater's $part is missing"
    done
    if [ -z "$unsigned" ]; then
        [ ! -f "$sparkle/Autoupdate" ] || check_hardening "$sparkle/Autoupdate"
        identifier=$(info CFBundleIdentifier) || die "no CFBundleIdentifier in $app"
        entitlements=$(codesign -d --entitlements - --xml "$app" 2>"$work/codesign") || die "codesign could not read the entitlements of $app"
        for service in spks spki; do
            case $entitlements in
            *">$identifier-$service<"*) ;;
            *) fail "the app may not reach the updater's service $identifier-$service" ;;
            esac
        done
    fi
fi

[ ! -e "$work/failures" ] || exit 1
echo "Bundle checked${unsigned:+, signatures not}: $count binaries in ${app##*/}"
