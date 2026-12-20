# DewPoint: App Store listing

Everything to paste into App Store Connect, field by field. Limits in brackets; each
field below is within its limit (counted when written, 17 Dec 2026).

## App information

| Field | Value |
|---|---|
| Name [30] | DewPoint: Photos to NAS |
| Subtitle [30] | Every copy read back, checked |
| Bundle ID | app.gvdb.DewPoint |
| SKU | dewpoint-mac |
| Primary category | Utilities |
| Secondary category | Photo & Video |
| Price | Free, with DewPoint Pro as an in-app purchase |
| Content rights | Uses no third-party content |
| Age rating | 4+ (answer "None" to every question) |
| Copyright | © 2026 gvdb |

Other subtitles, if that one reads badly: "Photos and files to your NAS" (28), "Your photos, checked on a NAS"
(29). "iCloud" stays out of the name and subtitle (Apple's trademark).

## URLs

| Field | Value |
|---|---|
| Support URL | https://gvdb.dev/apps/dewpoint/support/ |
| Marketing URL | https://gvdb.dev/apps/dewpoint/ |
| Privacy Policy URL | https://gvdb.dev/apps/dewpoint/privacy/ |

## Promotional text [170]

Keep your own copy of your iCloud photos and files on a NAS you own. Every copy is read back and checked, and nothing on the NAS is ever deleted.

## Keywords [100]

icloud backup,Synology,QNAP,archive,checksum,SHA256,verify,originals,external drive,export,DSM

## Description [4000]

DewPoint is for anyone whose only full copy of their photos is in iCloud. It sits in your Mac menu bar and quietly copies your iCloud Photos and iCloud Drive to a NAS or drive you own, then keeps that copy up to date.

EVERY COPY CHECKED
• Each file is read back from the NAS and its SHA-256 matched before it counts as copied
• Every copy is checked again every 30 days, and one that no longer matches is named and copied again
• Each destination gets a SHA256SUMS file, so you can check the whole copy yourself, without DewPoint
• Anything that couldn't be copied is listed by name, with the reason, until it's fixed

NO APPLE ID PASSWORD ON YOUR NAS
DewPoint reads your library through Apple's own Photos and Finder on your Mac, so nothing else has to sign in to iCloud, and there are no two-factor codes to renew.

MADE FOR A NAS YOU SWITCH ON AND OFF
• DewPoint waits quietly while the NAS is off, catches up when it's back, and tells you when it's safe to switch off
• If a destination hasn't been seen for a week and something is waiting for it, you get a reminder
• One file at a time, newest first, so this week's photos are safe before last year's

EVERYTHING, AT FULL QUALITY
• Your originals, plus the edited version of every edited photo
• Live Photos with their video, RAW, bursts and videos
• Shared Albums too, at the reduced size Apple keeps them in, in a folder of their own
• Your iCloud Drive, folder for folder

PLAIN FILES, NEVER DELETED
• Photos in ordinary folders by year and month, which any computer can open, with or without DewPoint
• DewPoint never deletes anything on the NAS. Delete a photo in iCloud and its copy stays. A file that changes keeps its earlier version in a .versions folder.
• It never changes or deletes anything in your library either
• Your Mac doesn't need room for the whole library: files are fetched one at a time, and copying pauses if the Mac runs low on space

DEWPOINT PRO, ONE PAYMENT
DewPoint is free for your Photos and iCloud Drive to one destination. DewPoint Pro, a single in-app purchase with no subscription, adds more destinations (a second NAS, or a disk you keep elsewhere) and other folders on your Mac.

PRIVATE
No account, no tracking, no ads. Nothing leaves your Mac except to the folders you choose. The code of the free app is open on GitHub.

## What's New (1.0.2) [4000]

DewPoint now bothers you only when there is something to look at.

• A file that fails is tried again by itself, so it no longer turns DewPoint orange. You see "3 files to try again" in grey, with nothing to do or dismiss.
• DewPoint says "Needs a look" once a file has kept failing for a day, or at once when the NAS is full, a copy there is missing or damaged, or a file left your library before it was copied.
• The Problems window says why each group needs a look, and what to do about it.
• Deleting a photo, or undoing an edit, no longer leaves a problem behind when a good copy is already on the NAS.
• DewPoint now pauses below 10 GB free instead of 20, so macOS gets the chance to clear space and copying can carry on. If you chose another limit in Settings, it stays as it is.

## What's New (1.0.1) [4000]

This update makes copying faster, and DewPoint clearer and more careful about what is safe.

SAFER
• Each run looks for a few of your copies on the NAS. If one has gone missing, every copy is checked and the missing ones are copied again.
• A copy that can't be read back no longer counts as safe.
• A few files that keep failing no longer hold up the rest.
• If the NAS or iCloud stops answering partway through a file, DewPoint gives up on that file and tries it again later.
• Copying now pauses on the space that is really free on your Mac.

FASTER
• Less waiting between files in a large library.
• Big photo imports and folders with thousands of files are handled much faster.
• Changing a setting no longer restarts copying at every click.

CLEARER
• "Needs a look" now opens the place to fix the problem, when there is something you can do.
• Problems are grouped by reason. Each group says what happens next and whether it's safe to dismiss, and you can dismiss a whole group at once.
• Settings can show you the activity log, useful when you ask for help.

## What's New (1.0)

First release.

## In-app purchase: DewPoint Pro

| Field | Value |
|---|---|
| Type | Non-consumable |
| Reference name | DewPoint Pro |
| Product ID | app.gvdb.DewPoint.pro |
| Price | USD 4.99 |
| Family Sharing | Off |
| Display name [35] | DewPoint Pro |
| Description [55] | More destinations, and other folders on your Mac |
| Review screenshot | `AppStore/Review/pro.png` (retaken 18 Dec after the redesign, 1280 x 800) |

The review screenshot shows where Pro is bought. It is not made by `Scripts/make-screenshots.sh`,
because only the App Store build sells Pro. Take it from that build run from Xcode (its scheme uses
`Products.storekit`, so no real purchase happens): open Settings, General, and capture the window
with the DewPoint Pro section showing "Buy DewPoint Pro, US$4.99…" and Restore Purchases
(Cmd-Shift-4, then Space, then click the window). Save it as `AppStore/Review/pro.png`.

## App Privacy

Data Not Collected. (No account, analytics, ads or server. Files go only to the folders the user
picks. Crash reports come through Apple and are not declared.)

## Review notes [4000]

DewPoint is a menu bar app: after launch it has no Dock icon. On first launch the Set Up DewPoint window opens; after that, click its icon in the menu bar (a drop until it is set up, then a tick, arrows, a clock or a warning triangle) for status, and Settings… for everything else.

No NAS is needed to review it. Any folder works as a destination: a folder on an external disk, or a new folder on the Mac itself (for example one made with New Folder in the window that opens). It must not overlap a folder already chosen to copy from (be it, hold it or sit inside it); DewPoint refuses that and says why.

To try it: in Set Up, click Allow Access to Photos (the app reads the library to copy it, and never changes it), optionally click Choose iCloud Drive (iCloud Drive is already open in the window: click Choose), then Choose a Destination and pick the test folder, then Finish. Copying starts by itself; Back Up Now in the menu starts it at once. The destination fills with Photos/<year>/<month>/ folders and a SHA256SUMS file. Taking the disk away (or renaming the folder) shows "Waiting" or asks for the folder to be chosen again; nothing is deleted at the destination.

Notifications are asked for when setup finishes, for reminders, problems and "caught up" only. No sign-in, no account, and no server: the app talks to nothing but the folders the user picks.

DewPoint Pro is one non-consumable in-app purchase (app.gvdb.DewPoint.pro). The free app works fully without it. Buy DewPoint Pro and Restore Purchases are in Settings, General; Add a Destination (a second one) and Add a Folder in Settings offer it too.

## Screenshots (2880 x 1800)

`AppStore/Screenshots`, in order, made by `Scripts/make-screenshots.sh` from the app's own views in
demo mode (made-up destinations, counts and file names):

1. `1-every-copy-checked.png`: the menu, with Synology copying, a backup disk waiting, one problem.
2. `2-no-password.png`: Settings, Sources.
3. `3-waits.png`: Settings, Schedule.
4. `4-problems.png`: the Problems window, one copy that failed its check.

The demo shows Pro (two destinations and the Scans folder); the description says what is Pro.

## Notes, not for pasting

- Keywords: 94 of 100. "NAS" and "photo" are left out: words in the name are already searched. "icloud
backup" names Apple's service only to say what the app backs up, as the description does; if
App Review objects to the trademark, use "cloud photos" there instead. "Time Machine" is left
out (Apple's product name). Synology and QNAP are the NAS makers people search by; the app
works with any NAS, so naming them describes compatibility. "DSM" (Synology's system) replaces "copy", which the subtitle already has.
- The description's last sentence ("The code of the free app is open on GitHub.") stays only if the repo is public before submitting (internal/docs/before-public.md done, owner's go-ahead); otherwise remove it. See docs/submit-1.0.md step 5.
