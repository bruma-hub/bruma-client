#!/bin/sh
# SPDX-FileCopyrightText: 2027 Bruma project
# SPDX-License-Identifier: GPL-3.0-or-later
# Writes the source of a released version: the public copy of the commit and the sources of every pinned dependency,
# taken from the checkouts of its build: source-archive.sh <commit> <folder>. CHECKOUTS names another checkouts folder.
set -eu

die() {
    echo "error: $*" >&2
    exit 1
}
[ $# -eq 2 ] || die 'source-archive.sh <commit> <folder>'
app_dir=$(cd "$(dirname "$0")/.." && pwd)
repo=$(cd "$app_dir/.." && pwd)
checkouts=${CHECKOUTS:-$app_dir/build/SourcePackages/checkouts}
[ -d "$checkouts" ] || die "no checkouts in $checkouts; build the app first"
checkouts=$(cd "$checkouts" && pwd)
commit=$(git -C "$repo" rev-parse --verify "$1^{commit}") || die "$1 names no commit"
mkdir -p "$2"
folder=$(cd "$2" && pwd)

version=$(git -C "$repo" show "$commit:app/project.yml" | sed -n 's/^ *MARKETING_VERSION: *"\([^"]*\)".*/\1/p')
[ -n "$version" ] || die "project.yml of $commit gives no MARKETING_VERSION"
root=Bruma-$version-source
archive=$folder/$root.tar.gz
[ ! -e "$archive" ] || die "$archive exists already"

work=$(mktemp -d) || die 'mktemp failed'
trap 'rm -rf "${work:?}"' EXIT
sh "$repo/ci/make-public-copy.sh" "$commit" "$work/$root" || die "ci/make-public-copy.sh refuses $commit"

# The pins are those of the commit, not of the working tree.
git -C "$repo" show "$commit:app/Package.resolved" >"$work/resolved" 2>/dev/null ||
    git -C "$repo" show "$commit:Packages/NextcloudFileProviderKit/Package.resolved" >"$work/resolved" ||
    die "$commit has no Package.resolved"
/usr/bin/python3 -I -c 'import json, sys
for pin in json.load(open(sys.argv[1]))["pins"]:
    name = pin["location"].rstrip("/").rsplit("/", 1)[-1]
    print(name[:-4] if name.endswith(".git") else name, pin["state"]["revision"])' "$work/resolved" >"$work/pins" ||
    die 'Package.resolved could not be read'
[ -s "$work/pins" ] || die 'Package.resolved names no dependency'

export_tree() { # <repository> <empty or new folder>
    mkdir -p "$2"
    git -C "$1" archive --output="$work/tree.tar" HEAD || die "git archive failed in $1"
    tar -x -f "$work/tree.tar" -C "$2" || die "tar failed on the files of $1"
}
while read -r name revision; do
    checkout=$checkouts/$name
    [ -e "$checkout/.git" ] || die "no checkout of $name in $checkouts"
    [ "$(git -C "$checkout" rev-parse HEAD)" = "$revision" ] || die "$name is not at its pinned revision"
    changes=$(git -C "$checkout" status --porcelain --untracked-files=all) || die "git status failed in $checkout"
    [ -z "$changes" ] || die "the checkout of $name holds changed or added files"
    export_tree "$checkout" "$work/$root/dependencies/$name"
    # Submodules are part of what is compiled, and git archive leaves them out.
    git -C "$checkout" submodule status --recursive >"$work/submodules" || die "git submodule failed in $checkout"
    if grep -q '^[-+U]' "$work/submodules"; then die "a submodule of $name is missing or not at its commit"; fi
    while read -r _ path _; do
        export_tree "$checkout/$path" "$work/$root/dependencies/$name/$path"
    done <"$work/submodules"
done <"$work/pins"

COPYFILE_DISABLE=1 tar -c -z -f "$work/source.tar.gz" -C "$work" "$root" || die 'tar could not write the archive'
mv "$work/source.tar.gz" "$archive"
echo "Source of $commit: $archive"
