# Connected cloud folders: photos that are only in the cloud

Status: behaviour decided by the owner 2026-12-15; design completed 2026-12-16. Comes after stage 1 of originals in the cloud
(2026-11-24-cloud-storage-design.md), whose previews, download on demand and cloud badges it reuses.

## Intent

The owner's phone uploads its photos to a Nextcloud folder by itself. They want to see them in Loupe next to the
library's, without storing them on the Mac.

## Decided

- **One timeline:** a connected folder's photos are in Library with everything else, sorted by capture date.
- **Own sidebar item:** "iPhone", with only that folder's photos.
- Per folder, remembered: its name, and whether its photos are in Library (on for this one). The settings are the
  starting point for the next folder, and come back when the same folder is connected again.
- **Phone icon** on photos that didn't get to the cloud from this Mac.
- A preview at once; the original is downloaded on click, and made online-only again later.
- A photo that is also in the library (same content) is shown once.

## Measured 2026-12-15

- Nextcloud gives previews of online-only files through `QLThumbnailGenerator`: up to 2048 px, 0.3-0.6 s, and the file
  stays online-only. Three files tried (JPG, PNG). HEIC, RAW and videos still to be tried.
- The phone names files by date and time, so names never match the library's. Dates in the file system are not always
  the capture dates.

## Design

**The rule.** Nothing in a connected folder is written, renamed, moved or deleted. Only `ConnectedFolderAccess` knows
URLs in there: it lists, asks for pictures, downloads to a place outside, and makes a file online-only again if Loupe's
own read downloaded it. All other code sees the place of the cached copy: a connected photo's `version.path` is
`.loupe/connected/<folder id>/originals/<path>`, so `version.url(in: root)` can't point into the folder.

**Index.** Connected photos are ordinary `photo` and `version` rows with `photo.connectedFolder` set and a `locationId`
of their own, so the library's scanner never touches them. `isCloudOnly` is true until the original is in the cache.

**Kept in the library**, in `.loupe/connected`, each file written as the manifest of stage 1 (versioned, whole or not at
all, the one before it kept, a copy in the index, a damaged one set aside, a newer Loupe's one only read):

- `folders.json`: every folder ever connected, with its settings. Removing one only marks it as disconnected.
- `<id>/photos.json`: ratings, favorites, tags, albums, hidden, rotation, and what a download taught (SHA-256, EXIF date,
  camera, lens, sizes; valid for one size and date of the file). By path without extension, so they survive the photo
  going away. Only for photos that have any of it.
- `<id>/previews` and `<id>/originals`: caches, left out of Time Machine.

**Following the folder.** Listed at start, when macOS reports changes, and every 15 minutes; no file is opened. What can't
be listed stays as it was: a folder that is missing, gives an error, is still a placeholder after listing, or isn't a
cloud folder any more although it was. An empty listing, or one without more than half of the photos (at least 20), is
doubted: nothing goes away until the folder has looked like that for 24 hours. Settings says so quietly.

**Dates.** Capture date: from EXIF once downloaded, else the name (`YY-MM-DD HH-MM-SS`, also with four-digit years, this
Mac's time zone), else the file's date. Date added: the capture date for what is there when a folder is connected, so
old photos aren't "recent"; the time they were noticed for later ones.

**Where they show**

| View | Connected photos |
|---|---|
| Library, Recently Added, Media Types, Edited, smart albums, People | with "Show in Library", unless the photo is in the library too |
| Favorites, Tags, albums by keyword, Hidden | always, as the user put them there; not if it is in the library too |
| The folder's own item | always |
| Albums (folders), Duplicates, Imports, Unable to Upload, Recently Deleted | never: they are about files in the library |

People only looks at photos that have a preview already; nothing is fetched for it. Search finds names, tags, cameras
and the connected folder's name. RAW, video and duration are known from the name or after a download; panoramas only then.

**Shown once.** A photo counts as being in the library if each of its files has the size and the SHA-256 of a file there
(Recently Deleted doesn't count). The SHA-256 is known only after a download. Looked at again after every scan,
download and copy.

**Previews.** 2048 px, three at a time, the tile asked for last first, tiles no longer visible dropped. A failed one waits 1, 5,
then 30 minutes; five failures in a row pause the folder. If a picture made the cloud download the original, the file is
made online-only again and that kind of file gets no more previews in that folder. At most 2 GB, oldest first.

**Originals.** 5 GB, least recently used first. Never removed: one that is open, downloading, or was handed to another app
since Loupe started, and one that isn't as Loupe left it (an editor changed it).

**Copy to Library** downloads what is missing, copies into the top of the library under a free name, checks the bytes, and
writes the rating and the rest into a sidecar there. A photo already in the library is skipped.

**Not possible**, and refused in `Library` as well as disabled in menus: moving to an album, duplicating, deleting.

**Others leave them alone:** backup, dry run, favorites folder, duplicates, Finder tags, card imports. Places Loupe writes
to (backup, cloud folders, favorites folder, Nextcloud shares) may not overlap a connected folder.

## What Nextcloud's server knows

Read in its public source, 2026-12-16. Not used yet, as every name carries its date.

- `nc:metadata-photos-original_date_time` (seconds since 1970), `-photos-size`, `-photos-exif`, `-photos-ifd0`,
  `-photos-gps`: from the Photos app since Nextcloud 28. The date falls back to the name, then to the modification time,
  without saying so. Nextcloud 25 to 27 had only `nc:file-metadata-size`.
- `oc:checksums`: only what the uploading app sent, so possibly nothing, and not always SHA-256.
