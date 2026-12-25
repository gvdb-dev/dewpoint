# DewPoint

If your only full copy of your photos is in iCloud, a deleted photo is gone from everywhere. DewPoint is a Mac menu bar app that copies your iCloud Photos and iCloud Drive to a NAS or drive you own, checks every copy, and never deletes one.

![DewPoint's menu bar panel, copying to a NAS with every copy checked](AppStore/Screenshots/1-every-copy-checked.png)

- **Originals, in plain folders.** Live Photos with their video, RAW, and both versions of an edited photo, by year and month.
- **One file at a time.** Your Mac does not need room for the whole library.
- **Waits for your NAS.** It stops when the NAS is off and catches up when it is back.
- **Private.** No account and no tracking.

It needs macOS 15 or later. The App Store version is waiting for Apple's review: [DewPoint's page](https://gvdb.dev/apps/dewpoint/) has more, and the link once it is out. Until then you can build it from this source.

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

## Related

- [What to check when an app says "privacy first"](https://gvdb.dev/writing/what-privacy-first-should-mean/)
- More open source from gvdb: [gvdb.dev/open-source](https://gvdb.dev/open-source/)

## Licence

AGPL-3.0, see LICENSE.
