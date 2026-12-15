# Connected cloud folders: photos that are only in the cloud

Status: behaviour decided by the owner 2026-12-15; not built. Comes after stage 1 of originals in the cloud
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

## To solve in the design

- Capture date, camera and size without downloading: the phone's file names carry date and time; WebDAV may give more.
- "Same content" without downloading: sizes first, then a checksum from the server if it has one. Never a full download.
- Ratings, tags and favorites need a place. Sidecars in the phone's folder would be written next to its uploads: ask the
  owner before choosing that. Loupe never renames, moves or deletes the phone's files.
- The backup must not upload these photos again, and the rules for removing originals don't apply to them.
