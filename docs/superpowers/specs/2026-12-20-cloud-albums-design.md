# Cloud albums, phone photos in albums, and where an album keeps its originals

Approved by the owner in conversation on 2026-12-20 (the proposal, "move it", plus album-level keep options).

## Why

The owner sorts large trips (e.g. ~3,200 Iceland photos, of which only 200–300 stay on the Mac) and phone photos
into albums without spending Mac space. Today albums are folders on the Mac, phone photos can't go into albums, and
dragging onto an album works only for photos on the Mac.

## What

- **Cloud album:** an album whose folder exists only in the backup's upload folder in the cloud (e.g.
  `<upload folder>/Iceland`); the Mac keeps previews only. Created with **New Album…** (sidebar right-click and
  Create ▸ New Album with Selection…) and an **Only in the cloud** option. Shown in Albums with a cloud mark.
- **Album storage, either way (right-click an album):**
  - **Keep Only in Cloud:** the album becomes a cloud album; its photos are chosen to leave like Keep Only in Cloud
    on photos (same rules: backup confirmed first, 7-day holding folder, Keep favorites / Keep edited settings, the
    same greying, tooltips and dialogs).
  - **Keep on This Mac:** downloads every original of the album, marks them kept, and the folder exists on the Mac
    again.
- **Mac photos into a cloud album:** they move into the album folder (as today) and are chosen to leave once the
  cloud confirms them.
- **Phone photos into a normal album:** the original is downloaded into the album (like Keep on This Mac, but into
  the chosen album); the phone's folder stays its backup, so it isn't uploaded twice (existing covered-backup rule).
- **Phone photos into a cloud album:** the file is **moved on the server** from the phone's folder into the cloud
  album (a move inside the same cloud, no download, no extra space). It leaves the phone view and appears in the
  album as an own photo that is only in the cloud. Only when the phone folder and the upload folder are in the same
  cloud (same File Provider domain); otherwise the action is greyed out with a tooltip.
- **Drag and drop** onto any album in the sidebar does the matching action above, from the library, a phone view,
  Only in Cloud, or another album. Add to ▸ in the photo menu offers the same.

## Constraints

- Nothing is ever deleted outside the existing removal path (holding folder, confirmation, 7 days).
- A server-side move must be crash-safe like the backup's own moves (write ahead, settle on next launch).
- Never touch real clouds in tests; fakes only.

## Approaches

1. Cloud album as a folder in the upload folder, photos as cloud-only records (chosen): reuses originals-in-the-cloud,
   removal and backup-follows-moves.
2. Cloud album as a virtual list in `.loupe` pointing at files anywhere: breaks "folders are albums" and the backup
   layout; rejected.
3. Copy phone photos instead of moving: doubles server space; the owner chose move.

## Left to the builder

How a cloud album is represented in the index and sidebar when no Mac folder exists (e.g. an empty folder on the Mac
vs. index-only), as long as albums still map 1:1 to folders in the cloud and the Mac view stays consistent after a
relaunch and a rescan.

## Builder's decisions

- **A cloud album is a real folder on the Mac with a hidden marker file, `.loupe-cloud-album`.** The folder holds
  nothing else but the sidecars of its photos (as any photo whose original left keeps its sidecar). Its photos are
  ordinary entries of `.loupe/cloud/manifest.json` whose library paths are in that folder, and whose originals are at the
  same path in the upload folder (`<upload folder>/Iceland/…`), as the backup puts them. Why: albums stay folders, so
  the index, the scanner, Rename, Delete Album, smart albums (the album condition), Not in an Album, session restore
  (`folder:` ids), Nextcloud links (`.folder` scope) and the backup's path mapping work as they are. The marker is on the
  disk, so it survives a relaunch, a lost index and a rescan, travels with the folder when it is renamed (in Loupe or in
  Finder) and goes with Delete Album. Index-only was rejected: the album tree, Rename, Delete Album and sidecar writes all
  need the folder. The sidebar shows such an album with a cloud icon; Keep on This Mac removes the marker.
- **The album's folder in the cloud is made by the first original that goes there** (the backup's upload or a phone
  photo's move), not when the album is created, so an empty cloud album leaves nothing in the cloud, and Rename / Delete
  Album need nothing new: the existing moves of cloud copies follow.
- **Only in the cloud** (New Album…) and the album's **Keep Only in Cloud** need Free up space on this Mac, as Keep Only in
  Cloud on photos does, with the same greying and tooltips. Photos moved into a cloud album in Loupe, and the album's
  photos when it becomes one, are chosen as Keep Only in Cloud chooses them; photos put in its folder by Finder are not.
- **Phone photos moved into a cloud album**: `ConnectedFolderAccess.moveOut` is the one place that renames a file out of
  a connected folder, with `renamex_np(RENAME_EXCL)`, only when `CloudProvider.isSameCloud` says that both folders are in
  the same File Provider domain (the same `~/Library/CloudStorage/<domain>` or iCloud container, on the same volume).
  Written ahead in `.loupe/cloud/phone-moves.json` (durably, before any file is touched), then the files are renamed,
  then the manifest entry is saved and the phone's record dropped, then the journal entry goes. `settleReturnedOriginals`
  (after every scan, so at each launch) settles what a crash left: a file at its new place is recorded, one still at its
  old place stays the phone's. Nothing is copied or deleted.
- **The SHA-256 of a moved phone photo isn't known** unless Loupe downloaded it before: reading it would download it. Such
  a file is recorded with an empty `sha256` ("not known"). Its download is checked by size and date, as a connected
  folder's is, and the SHA-256 it then has is what the backup records. It is marked as Loupe's own copy (`isOurs`), as
  Loupe put it in the upload folder, so later moves in Loupe take it along like any other.
