#!/bin/sh
# SPDX-FileCopyrightText: 2027 Bruma project
# SPDX-License-Identifier: GPL-3.0-or-later
# A build phase of the app. The updater's helpers come signed by nobody, and Xcode signs only the framework around them,
# so they are signed here, the innermost first. The service for downloading is left out: the app may use the network itself.
set -eu
framework=$CODESIGNING_FOLDER_PATH/Contents/Frameworks/Sparkle.framework
[ -d "$framework/Versions/B" ] || { echo "error: $framework is not in the app" >&2; exit 1; }
rm -rf "$framework/Versions/B/XPCServices/Downloader.xpc"
[ "${CODE_SIGNING_ALLOWED:-YES}" = YES ] && [ -n "${EXPANDED_CODE_SIGN_IDENTITY:-}" ] || exit 0
for part in Versions/B/XPCServices/Installer.xpc Versions/B/Autoupdate Versions/B/Updater.app .; do
    codesign --force --options runtime --sign "$EXPANDED_CODE_SIGN_IDENTITY" "$framework/$part"
done
