# Bruma

A native macOS client for Nextcloud, in development and not ready for use. It is not affiliated with Nextcloud GmbH.

This repository is a copy of the code that runs the tests. Development happens elsewhere, so pull requests are not merged here.

- `app/`: the app and its File Provider extension.
- `Packages/NextcloudFileProviderKit/`: our modified copy of Nextcloud's package. `SOURCE.md` names its origin.

## Building it

A release comes with `Bruma-<version>-source.tar.gz`: this code at the released commit, and in `dependencies/` the sources of every library it uses, at the versions in `Package.resolved`. The build fetches those versions itself; the folder is there so that the source does not depend on other servers.

Needs macOS 26, Xcode and [XcodeGen](https://github.com/yonaskolb/XcodeGen).

1. In `app/Config/Identity.xcconfig`, set `DEVELOPMENT_TEAM` to your own team, and `CLIENT_BUNDLE_IDENTIFIER` to an identifier of your own.
2. Run `sh app/scripts/build.sh Release`. The app is in `app/build/Build/Products/Release/`.

An Apple Development certificate is enough to run what you build on your own Mac. `app/scripts/release.sh` is the project's own packaging step and needs a Developer ID.

## Tests

A job is skipped when an earlier run of the same week passed it completely with the same input; the run's summary names that run. To run everything anyway, start the workflow by hand with `force`.

License: GPL-3.0-or-later, see `LICENSE`. The files in `Packages/NextcloudFileProviderKit/` keep the licenses named in them and in its `LICENSES/`.
