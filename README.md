<p align="center">
  <img src="docs/icon.png" width="128" height="128" alt="Flickli app icon">
</p>

<h1 align="center">Flickli</h1>

<p align="center">
  A native macOS video player.
</p>

<p align="center">
  macOS 15+ &middot; Swift, AppKit, and AVKit
</p>

---

Flickli plays local MP4, MOV, and M4V files. Open a folder to watch and rate
clips, move them into other folders, or send them to the Trash.

For photos, see [Blickli](https://github.com/robchiral/Blickli), the companion
image browser and slideshow viewer.

## Highlights

- **Playback.** The playback bar over the video has previous and next controls,
  skipping, scrubbing, volume, playback speed, AirPlay, and full screen. Shuffle
  plays every clip in the queue once before it plays any clip again. The sidebar
  shows the playback queue or the folders in your library.
- **Star ratings.** Flickli saves ratings on each video file so they stay
  with the file when you move it.
- **Playlists.** Save a queue to reopen later. Flickli stores playlists and the
  selected move folder in a hidden `.flickli.json` file in the library.
- **Duplicate detection.** Find identical and near-identical videos (such as
  re-encodes, different containers or codecs, and downscaled copies) using
  multi-frame visual and audio verification. Review matches side-by-side or with
  an amplified diff view before moving lower-quality copies to the Trash.
- **Local files.** Flickli runs in the macOS App Sandbox and has no network
  access. The queue, playback position, and undo history clear when you quit.

## Building from source

To build, use Xcode or the Xcode Command Line Tools with Swift 6 and the
macOS 26 SDK or later. The app runs on macOS 15 or later.

```sh
git clone https://github.com/robchiral/Flickli.git
cd Flickli

./scripts/build.sh      # builds build/Flickli.app
./scripts/install.sh    # installs to /Applications
open /Applications/Flickli.app
```

The build uses ad hoc signing by default. Set `CODESIGN_IDENTITY` to use a
signing certificate. For distribution outside the Mac App Store, sign with a
Developer ID and notarize the app.

## Sorting a folder

Keep your unsorted clips and destination folders under one parent folder.
Open the parent with **File › Open Folder**, then use **File › Queue Folder**
to queue just the unsorted clips. The **Move to** menu lists the destination
folders in the library. Choose **Move to › Choose Move Folder** to use the
subfolders of a different folder within the library.

Flickli plays the next clip after you move or trash the current one. If undo
can’t restore a clip from the Trash, use **Put Back** in Finder.

Use **File › Save Playlist on Drive** to save the queue and
**File › Saved Playlists** to reopen it.

## Shortcuts

Change these defaults in **Settings › Shortcuts**.

| Action | Shortcut |
| --- | --- |
| Open videos / open a folder | `⌘O` / `⇧⌘O` |
| Play or pause / skip back or forward | `Space` / `←` or `→` |
| Volume up / volume down / mute | `⌘↑` / `⌘↓` / `⌥⌘↓` |
| Previous / next clip | `⌘[` / `⌘]` |
| Rate one to five stars / clear the rating | `1` to `5` / `0` |
| Move to one of the first nine folders in the Move to menu | `⌥1` to `⌥9` |
| Move to Trash / undo | `⌘⌫` / `⌘Z` |
| Find duplicate videos | `⇧⌘D` |
| Show the queue / library | `⌘1` / `⌘2` |

## Development

```sh
./scripts/test.sh      # queue and deduplication tests
./scripts/snapshot.sh  # opens the app and saves PNGs to .build/snapshots
```
