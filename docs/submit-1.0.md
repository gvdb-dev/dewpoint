# Submitting 1.0 (1)

The App Store build is the open app plus Pro, made from the private repository
(`internal/Pro/project.yml`). The listing text is in `AppStore/listing.md` and the
screenshots in `AppStore/Screenshots` (`Scripts/make-screenshots.sh`).

0. **Privacy manifest: done.** `Resources/PrivacyInfo.xcprivacy` is in the app target of both
   builds: no tracking, no data collected, and the reasons for the "required reason" APIs the app
   uses: disk space E174.1 (free space, to pause before the Mac runs low), file timestamps 3B52.1
   (files in folders the user picked) and C617.1 (the app's own log in its container), user
   defaults CA92.1 (its own). If App Store Connect emails about a missing reason, add it there.
1. **Site pages live.** These must open before App Review looks:
   https://gvdb.dev/apps/dewpoint/, `/support/` and `/privacy/`.
2. **In-app purchase.** App Store Connect › DewPoint › Monetization › In-App Purchases:
   create the non-consumable from `AppStore/listing.md` (product ID `app.gvdb.DewPoint.pro`,
   US$4.99, Family Sharing off), with the review screenshot `AppStore/Review/pro.png` (how to take
   it is in the listing). Add it to the version in step 5.
3. **App information, pricing, privacy.** From `AppStore/listing.md`: subtitle, categories,
   URLs, age rating, price Free, content rights. App Privacy: "No, we do not collect data from
   this app", so the store shows **Data Not Collected**.
4. **Archive and upload,** in `internal/Pro`: `xcodegen`, then archive the scheme "DewPoint"
   (the App Store app; "Pro Tests" is the tests):
   `xcodebuild -project DewPointPro.xcodeproj -scheme DewPoint -destination 'generic/platform=macOS' -archivePath build/archive/DewPoint.xcarchive -allowProvisioningUpdates archive`,
   then `xcodebuild -exportArchive -archivePath build/archive/DewPoint.xcarchive -exportPath build/export -exportOptionsPlist export-appstore.plist -allowProvisioningUpdates`
   (`method` app-store-connect, `destination` upload). Check the archive's Info.plist says
   1.0 (1) and its icon is the drop before uploading.
5. **Required before submitting:** repo public (`internal/docs/before-public.md` done, owner's
   go-ahead), or remove the GitHub sentence ("The code of the free app is open on GitHub.") from
   the description.
6. **Version 1.0:** screenshots from `AppStore/Screenshots` in order, promotional text,
   description, keywords, review notes, build 1, the Pro purchase, manual release, submit.
7. After approval: release, tag `v1.0` in both repositories, and set the site page to
   `status: available` with `appStoreUrl`.

## Answers for App Store Connect

- **Export compliance:** no non-exempt encryption. The app only computes SHA-256 checksums
  (CryptoKit) to check copies; it encrypts nothing and talks to no server.
  `ITSAppUsesNonExemptEncryption` is already `NO` in the Info.plist, so App Store Connect asks nothing.
- **Sign-in:** none needed. No account.
- **Network:** the app has no network entitlement (`com.apple.security.network.client` was taken
  out: it makes no network calls of its own). A NAS is reached through a volume macOS has mounted,
  and in-app purchases work without it.
- **Content rights:** no third-party content.
- **Review notes:** in `AppStore/listing.md`. The key point: no NAS is needed. Any folder works as
  a destination, on an external disk or on the Mac itself, as long as it doesn't overlap a folder
  already chosen to copy from (is it, holds it or sits inside it): the app refuses that and says why. Checked in the
  code: a destination is any folder picked in the open panel, kept as a security-scoped bookmark
  and proven there by writing a small probe file; only a volume missing from `/Volumes` counts
  as "away".

## On this Mac after archiving

As Market Bell and Off Today found: delete `internal/Pro/build/archive` once uploaded, and if
macOS registered the archive's copy, unregister it (`lsregister -u` on that path) so it doesn't
compete with the DewPoint you run.
