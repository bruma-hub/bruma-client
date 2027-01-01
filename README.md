# Bruma

A native macOS client for Nextcloud, in development and not ready for use. It is not affiliated with Nextcloud GmbH.

This repository is a copy of the code that runs the tests. Development happens elsewhere, so pull requests are not merged here.

- `app/`: the app and its File Provider extension.
- `Packages/NextcloudFileProviderKit/`: our modified copy of Nextcloud's package. `SOURCE.md` names its origin.

A job is skipped when an earlier run of the same week passed it completely with the same input; the run's summary names that run. To run everything anyway, start the workflow by hand with `force`.

License: GPL-3.0-or-later, see `LICENSE`. The files in `Packages/NextcloudFileProviderKit/` keep the licenses named in them and in its `LICENSES/`.
