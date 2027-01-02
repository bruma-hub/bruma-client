#!/bin/sh
# SPDX-FileCopyrightText: 2027 Bruma project
# SPDX-License-Identifier: GPL-3.0-or-later
# Writes the licences shown in the About panel from the checkouts of a build: credits.sh [checkouts]. Run it when a dependency changes.
set -eu
app_dir=$(cd "$(dirname "$0")/.." && pwd)
checkouts=$(cd "${1:-$app_dir/build/SourcePackages/checkouts}" && pwd)
resolved=$app_dir/../Packages/NextcloudFileProviderKit/Package.resolved
engine=$app_dir/../Packages/NextcloudFileProviderKit/LICENSES

# The version pinned for a package, after checking that its checkout is that one.
component() {
    pin=$(/usr/bin/python3 -I -c 'import json,sys
for p in json.load(open(sys.argv[1]))["pins"]:
    if p["identity"] == sys.argv[2].lower(): print(p["state"]["version"], p["state"]["revision"])' "$resolved" "$1")
    [ "$(git -C "$checkouts/$1" rev-parse HEAD 2>/dev/null)" = "${pin#* }" ] || { echo "$1 is not at its pinned revision" >&2; exit 1; }
    printf '\n\n==== %s %s: %s\n\n' "$1" "${pin% *}" "$2"
}

file() {
    printf '\n---- %s\n\n' "$1"
    cat "$2"
}

credits() {
    cat <<'HEAD'
Bruma is free software under the GNU General Public License, version 3 or later.
Bruma comes with no warranty.
Source code: https://github.com/bruma-hub/bruma-client

It includes a modified copy of Nextcloud's NextcloudFileProviderKit (GPL-2.0-or-later and LGPL-3.0-or-later) and the libraries below. Their license texts follow.
HEAD
    component NextcloudKit 'GPL-3.0-or-later'
    file 'GNU General Public License 3' "$checkouts/NextcloudKit/LICENSES/GPL-3.0-or-later.txt"
    component NextcloudCapabilitiesKit 'LGPL-3.0-or-later'
    file 'GNU Lesser General Public License 3' "$checkouts/NextcloudCapabilitiesKit/LICENSES/LGPL-3.0-or-later.txt"
    printf '\n\n==== NextcloudFileProviderKit, modified\n'
    file 'GNU General Public License 2' "$engine/GPL-2.0-or-later.txt"
    for name in GRDB.swift Alamofire SwiftyJSON SwiftyXMLParser; do
        component "$name" MIT
        cat "$checkouts/$name/LICENSE"
    done
    # An updater, once the app has one, is listed here with the libraries it includes.
    component realm-swift Apache-2.0
    cat "$checkouts/realm-swift/LICENSE"
    component realm-core 'Apache-2.0, and the libraries it includes'
    cat "$checkouts/realm-core/LICENSE"
    file 'Third-party notices' "$checkouts/realm-core/THIRD-PARTY-NOTICES"
    external=$checkouts/realm-core/src/external
    file 'IntelRDFPMathLib' "$external/IntelRDFPMathLib20U2/eula.txt"
    file 'JSON for Modern C++' "$external/json/LICENSE.MIT"
    file 'jsonsl' "$external/jsonsl/LICENSE"
    file 'mpark variant' "$external/mpark/LICENSE.md"
    file 's2geometry' "$external/s2/LICENSE-2.0.txt"
}

text=$(credits)
printf '%s\n' "$text" | textutil -stdin -format txt -inputencoding UTF-8 -convert rtf -output "$app_dir/App/Resources/Credits.rtf"
