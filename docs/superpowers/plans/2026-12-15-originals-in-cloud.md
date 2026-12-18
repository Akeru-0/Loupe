# Originals in the Cloud Implementation Plan

> **For agentic workers:** implement task by task, test first. **Never commit**: the owner approves every commit.

**Goal:** A photo's original can live only in the cloud while Loupe still shows, edits and organises the photo.

**Spec:** docs/superpowers/specs/2026-11-24-cloud-storage-design.md ("Owner's decisions, 2026-12-15" win), on top of
2026-12-15-backup-batches-design.md.

**Stage 1 (this round)** builds everything that copes with a missing original, and a dry run. **No code in stage 1
deletes, trashes or evicts an original in the library, not even disabled.** Tests make the cloud-only state by removing
files from their own temp library. **Stage 2** is the removal, described below.

**Not wanted now:** screenshot detection and Send to Cloud from the old spec. The backup includes screenshots, and they
follow the same rules as every photo. Also left out of stage 1: Free up space (the switch) and Keep Only in Cloud.

## Global constraints

- Nothing in indexing, hashing, duplicates, face scans or thumbnails reads an online-only file. Only a download does,
  and it makes the file online-only again.
- Never replace a file in the library or in the cloud. The only copy of an original is never a target of an upload.
- When something is unknown, missing or damaged, the photo stays (on the Mac, and in the library).
- Tests: temp folders, in-memory preferences, a fake provider. Never the real cloud, defaults, Keychain or index.

## Model

- **Version, not photo:** `version.isCloudOnly` says one file is missing here and recorded in the cloud. A photo is "only in
  the cloud" while any of its files is. So a run cut off between two files of a photo is an ordinary state.
- **`.loupe/cloud/manifest.json`** (`version: 1`, `photos: […]`): per photo an id, the upload folder, the preview's name, dates,
  camera, lens, the file's own orientation, the metadata (for a photo without a sidecar), and per file its library path,
  kind, size, times, SHA-256, cloud path and how the copy looked. Bad entries are skipped one by one.
- **Three copies of the list:** the manifest, `manifest.previous.json` (the one before the last change) and the index
  (`cloud_only`). A damaged manifest is set aside as `manifest-damaged-….json` and rewritten from the others. A newer format is
  read but never written.
- **Order of writes:** adding: manifest, then index. Removing: index, then manifest. A crash in between leaves an entry too many, never
  one too few; an entry whose files are back is dropped after their SHA-256 was compared.
- **`.loupe/cloud/previews/<id>.heic`**: 2,560 px, the display version with its own orientation; the photo's rotation is applied
  when shown, so Rotate keeps working. It carries the EXIF data for Info.

## Review focus

1. A new file named like a cloud-only photo: never uploaded over the only copy, never hides the photo (Tasks 3, 4).
2. A damaged, missing or newer manifest: no photo leaves the library (Task 3).
3. A downloaded file has no Finder tags: they must not be read as "the user removed all tags" (Task 4).
4. A moved photo is downloaded to its new place and not uploaded again (Task 5).
5. The cloud hangs or goes away: a note, the preview stays, nothing half-written (Task 5).

## Stage 1 tasks

1. **Keep rule.** `KeepRule.reason(_:days:now:)` in LoupeCore, pure: why a photo stays, or nil. `loupe:keepLocal` in the sidecar,
   `MetadataChange.setKeepLocal`, index v13. A sidecar that can't be read makes the facts unknown.
2. **Cloud state.** `CloudState` (none, inCloud, onlyInCloud) from `upload_state` per version and `isCloudOnly`; badges in grid and
   viewer, only while an upload folder is set.
3. **Records.** `CloudOriginal`, `CloudRecords`; durable atomic writes; previews (`CloudPreview`), and `CloudPreviewSource` (Quick Look
   gives a picture of an online-only file without downloading it) for a missing or damaged preview. The protocol is meant to be
   reused for photos that exist only in a connected cloud folder.
4. **Missing originals.** The scanner adds the recorded files that aren't on disk to each folder before grouping, and never opens them.
   Move, rename, delete and restore carry the record along. Duplicates skip these files; import knows their SHA-256; faces use the preview.
5. **Download.** Coordinated read → temp file in `.loupe/cloud/downloads` → SHA-256 → exclusive rename → upload record → online-only
   again. Viewer, menus, Settings; editing, sharing, sending and scripts download first; favorites and Keep on This Mac download
   in the background and are tried again after each backup pass. While any photo is cloud-only, the upload folder can't change.
   A thin white bar on each photo that waits or downloads (grid, mosaic, viewer; there is no filmstrip): by bytes over all its files, and
   indeterminate unless macOS publishes a real fraction (`Progress.addSubscriber(forFileURL:)`, behind the provider protocol).
6. **Dry run** in Settings ▸ Cloud with the days setting.

## Stage 2: removing originals (built, see "As built")

A switch "Free up space on this Mac" (off for everyone), turned on through one confirmation that shows the dry run's numbers and says
that the cloud will hold the only copy. A run follows each finished backup pass and runs once a day; "Keep Only in Cloud" runs the
same steps for a selection, skipping only the age rule.

**Before a run**, all of these, or nothing is removed: the switch is on; the folder is the one recorded and its app tracks uploads; the
manifest is readable, writable and undamaged; the initial scan has finished; the last backup pass ended without a pause.

**Per photo, inside the library's serial section**, so no scan, edit or move comes between:

1. Read the photo's row and sidecar again from disk and ask `KeepRule`. Any reason, or an unreadable sidecar: skip. No viewer, slideshow or editor has it open.
2. For every version: the file on disk has the size and time in `upload_state`; the cloud copy has the size and time Loupe left;
   the provider says *now* that it is uploaded.
3. **Content really proven identical.** `upload_state.sha256` (since v13) is the hash both sides had when the copy was made or compared. Hash the
   local file now, uncached, and compare. A row without a hash, or a file Loupe only *found* in the cloud by size and time (`isOurs`
   false), is proven first by reading the cloud copy through (which downloads it once) and then made online-only again. Never assume.
4. Make the preview, read it back and decode it.
5. Write the manifest durably (`F_FULLFSYNC`, rename), read it back and compare the entry. Then the index.
6. **Right before each deletion** repeat step 2 for that file, also comparing the inode with the one that was hashed.
7. Remove the versions, RAW last. The sidecar stays. First releases: move them to a holding folder `.loupe/cloud/removed/<date>` for 7 days
   instead of deleting them, so a mistake can be undone.
8. Rescan the folder.

**Limits:** at most 200 photos or 5 GB per run and one run per hour. Any failed check after step 5, or a SHA mismatch at any time, turns
the switch off and says why. Three photos skipped in a row because the provider no longer confirms them end the run.

**A crash between steps:**

| Cut off after | What the next start finds |
|---|---|
| 4 preview | a preview without an entry: removed |
| 5 manifest | the entry and all files: files hashed, entry dropped, an ordinary photo |
| one of several deletions | those files recorded and missing, the rest here: shown, downloadable; the next run finishes it |
| 7 | the scan marks the files cloud-only |

**Tests:** one per check that fails it alone and expects every file still there; a crash injected after each step; a provider that
changes its answer between steps 2 and 6; a file edited between steps 3 and 6; the limits.

**Decided 2026-12-16:** the 7-day holding folder: yes. The cloud's disk isn't backed up yet; the owner will do it, and removal stays
off for the real library until they confirm.

**Decided for now, changeable:** a downloaded original stays 30 days from its download (`upload_state.downloadedAt`). Files
Loupe only found in the cloud are read through once, at most 1 GB per run.

### As built: what differs from the steps above

The code is in `Sources/LoupeIndex/CloudRemoval`. Only `OriginalRemoval` moves an original out of the library, or deletes one.

- **Reading, previews and downloads happen before the serial section**; inside it every file must still have the inode, size
  and times it had when it was read. Otherwise up to 5 GB of reading would block every edit.
- **The manifest is written once per 20 photos**, not per photo, and read back before the first move.
- **A photo whose move was cut off is put back**, not finished: a photo of which only some files are here can't be recorded.
- **The 7 days** are counted with the Mac's uptime, never its date. Time while the Mac is off isn't counted.
- **Once the index was lost** nothing knows which copies were compared, so before the final deletion they are read through again.
  Size and time alone never decide about the last original.
- **`manifest.previous.json`** leaves out entries that were dropped since; otherwise a damaged manifest brought them back as
  second photos.
- A cloud copy that changes later but keeps its size and time isn't noticed without downloading it.
