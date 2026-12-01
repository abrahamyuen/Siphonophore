# Siphonophore

Verified file transfers for your Mac. Made for video and photo data wrangling: queue copies
from camera cards and drives to several destinations at once, check every file with a
checksum, and keep a history of what was copied.

- Queue transfers, then start, pause or cancel them, all at once or one by one
- Copy one or more sources to several destinations at the same time
- Every copy is read back and checked (xxHash64), and an ASC MHL checksum list is saved
- COPY or MOVE: MOVE only deletes from the source after every copy has been verified
- Carries on where it left off if a drive is pulled out, a server drops, or the app quits
- Choose what happens when a file already exists: skip if identical, overwrite, or new folder
- Notifications when transfers finish or fail
- History of every verified, failed or cancelled transfer

## Download

Get the latest `Siphonophore-x.y.dmg` from the
[Releases page](https://github.com/abrahamyuen/Siphonophore/releases/latest).
Open it and drag Siphonophore into Applications.

Siphonophore isn't from the App Store and isn't notarised by Apple, so the first time you open it:

- **macOS 15 Sequoia or later:** double-click Siphonophore and click Done. Then open
  System Settings → Privacy & Security, click **Open Anyway** next to "Siphonophore was blocked",
  and confirm.
- **macOS 14 Sonoma:** right-click Siphonophore in Applications, choose Open, then Open again.

Needs macOS 14 Sonoma or later, on Apple silicon or Intel.

## Updates

Siphonophore checks this page once a day for a newer version, and you can check yourself
with **Siphonophore → Check for Updates…**. It only reads the public release information;
nothing about you or your files is sent. You can turn the daily check off in
Settings → General.

## Build it yourself

Open `Siphonophore.xcodeproj` in Xcode 26 or later and click Run.
To make the DMG and zip: `zsh Tools/make-release.sh` (they appear in `Release/`).

To publish a new version: raise the version number (Siphonophore target → General → Version),
run `zsh Tools/make-release.sh`, then create a GitHub release with the tag `v<version>`
(for example `v1.1`), write what's new in its description, and attach the DMG and zip.
Everyone's Siphonophore finds it within a day.

## Licence

MIT. Made by abrmy.
