# Bruma

A native macOS client for Nextcloud, in development and not ready for use. It is not affiliated with Nextcloud GmbH.

This repository is a copy of the code, which runs the tests, and the place where releases are offered. Development happens elsewhere, so pull requests are not merged here.

## Updates

A released app updates itself from the newest release here: the list of versions `appcast.xml` and the disk image, both signed. It checks by itself only after you agree, or when you ask. GitHub then sees your IP address and which version you have; the request also carries your preferred language. Nothing about your files or accounts is sent.

- `app/`: the app and its File Provider extension.
- `Packages/NextcloudFileProviderKit/`: our modified copy of Nextcloud's package. `SOURCE.md` names its origin.

NextcloudKit comes from our modified copy, [bruma-hub/NextcloudKit](https://github.com/bruma-hub/NextcloudKit), at the revision in `Package.resolved`.

## Building it

Before you build a changed version, read `MARKS.md`, delete `app/Artwork/` (the app then gets a placeholder icon), change `CLIENT_NAME`, and empty `CLIENT_UPDATE_FEED` and `CLIENT_UPDATE_KEY` in `app/Config/Identity.xcconfig` or set your own, so that your version is never replaced by this one.

A release comes with `Bruma-<version>-source.tar.gz`: this code at the released commit, and in `dependencies/` the sources of every library it uses, at the versions in `Package.resolved`. The build fetches those versions itself; the folder is there so that the source does not depend on other servers.

Needs macOS 26, Xcode and [XcodeGen](https://github.com/yonaskolb/XcodeGen).

1. In `app/Config/Identity.xcconfig`, set `DEVELOPMENT_TEAM` to your own team, and `CLIENT_BUNDLE_IDENTIFIER` to an identifier of your own.
2. Run `sh app/scripts/build.sh Release`. The app is in `app/build/Build/Products/Release/`.

An Apple Development certificate is enough to run what you build on your own Mac. `app/scripts/release.sh` is the project's own packaging step and needs a Developer ID.

## Tests

A job is skipped when an earlier run of the same week passed it completely with the same input; the run's summary names that run. To run everything anyway, start the workflow by hand with `force`.

License: GPL-3.0-or-later, see `LICENSE`. The icon's files in `app/Artwork/` are a separate work with all rights reserved, and the name "Bruma", its icon and its logos are the owner's marks: see `MARKS.md`. The files in `Packages/NextcloudFileProviderKit/` keep the licenses named in them and in its `LICENSES/`.
