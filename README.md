# DewPoint

A Mac menu bar app that copies your iCloud Photos and iCloud Drive to a NAS, so you hold your own archive.

Requires macOS 15.

## Test

    swift test

## Build

    Scripts/build-app.sh

builds the sandboxed menu bar app at `build/DewPoint.app` (needs Xcode and `brew install xcodegen`).
Add `release` for a release build; debug builds have Run Now and Open Log buttons in the menu.

`swift Scripts/make-icon.swift` draws the icon. `Scripts/make-screenshots.sh` renders the App Store
screenshots into `AppStore/Screenshots` from a Debug build in demo mode: launched with `-demo`, a Debug
build shows made-up destinations and counts, and reads or writes none of the real settings, ledger or
destinations.

`swift build` compiles everything without the sandbox. The app's code is in `Sources/ArchiveApp`;
the rules (paths, ledger, verified copies, status words, schedule) live in `ArchiveCore` and are tested.

The app writes a log of every status change, copy, check and audit to
`~/Library/Containers/app.gvdb.DewPoint/Data/Documents/dewpoint.log`.

## Licence

AGPL-3.0, see LICENSE.
