# Cloud storage: originals in the cloud, previews on the Mac

## Intent

Free space on the Mac by keeping originals only in the cloud, while Loupe still shows every photo. The owner runs
Nextcloud on a NAS; friends who try Loupe use whatever cloud they already have (iCloud Drive, Proton Drive, Google
Drive, Dropbox, Nextcloud). No provider is special.

Today Loupe has **Cloud Upload** (`Sources/LoupeIndex/CloudUploader.swift`, `Sources/LoupeUI/CloudUpload.swift`):
a one-way, verified copy of the library into a folder a sync app uploads. Nothing is ever deleted there and every
photo stays a full local file. This design extends it so a photo can become **cloud-only**: its original lives only
in the cloud, the Mac keeps a preview, and opening it downloads the original back.

## Owner's decisions, 2026-12-15 (these win over the text below)

- **Nextcloud** holds the originals. Its provider check passed, also for the folder on the big disk.
- **What always stays on the Mac:** favorites, edited photos, photos from the last month, and Keep on This Mac.
  - *Edited*: any photo with an edited version or LightCraft edits, however old the edit.
  - *Last month*: taken **or** added within the last 30 days. Replaces the 3 weeks after upload; still a
    setting. A photo must also be confirmed in the cloud, whatever its age.
- **Everything is copied to the cloud right away**, these photos too. Only removing the local original waits.
- A photo that stops being a favorite, or isn't edited any more, follows the normal rule from then on.
- Since the backup was rebuilt (2026-12-15-backup-batches-design.md), `upload_state` already has the cloud path,
  `confirmedAt` and the folder. Build on that.
- The Nextcloud disk isn't backed up yet (2026-12-16); the owner will set that up. Don't turn removal on for the real
  library before they confirm it: the disk would hold the only copy.
- Removed originals wait in a holding folder on the Mac for 7 days before they are really deleted.

## Goals

- Works with any cloud whose Mac app syncs a folder with online-only files (macOS File Provider): iCloud Drive,
  Proton Drive, Google Drive for desktop, Dropbox, the Nextcloud desktop client.
- Every photo has one of three cloud states, shown as a badge on the grid tile and in the viewer:
  - **none** — not in the cloud yet (still uploading, or a screenshot never sent);
  - **filled cloud** (`icloud.fill`) — in the cloud, original also on the Mac;
  - **outline cloud** (`icloud`) — in the cloud only; the Mac has a preview.
- Automatic: a photo's original stays on the Mac for **3 weeks after its upload is confirmed** (setting, in weeks),
  then becomes cloud-only. The clock counts from the upload, not the capture date.
- Never cloud-only: **favorites**, and photos marked **Keep on This Mac**.
- Opening a cloud-only photo in the viewer downloads the original; when it arrives it replaces the preview on screen
  and the 3-week clock restarts. Editing (LightCraft, Edit With…) and favoriting download it the same way.
- If the cloud can't be reached, the preview stays and Loupe says so: "Nextcloud isn't available right now — showing
  the preview."
- Screenshots and screen recordings are not normal content: never uploaded automatically, only via **Send to Cloud**.

## Non-goals

- Loupe logging in to clouds itself (WebDAV, Google/Dropbox APIs). iCloud Drive and Proton Drive offer no such API,
  so it couldn't cover every provider; friends install their provider's Mac app instead.
- Several clouds at once for one library. One upload folder per library, as today.
- Deleting anything from the cloud folder. Today's rule stays: uploads are never deleted by Loupe.
- Syncing a library between Macs.

## Anti-goals (failure even if it works)

- **Losing an original.** A local original is deleted only after the cloud copy is verified byte-for-byte *and* the
  provider reports it uploaded to the server. When in doubt, keep the file.
- Downloading the whole library behind the user's back (indexing, hashing, thumbnails, duplicates, face scan must
  never read a cloud-only original).
- An outline photo that looks broken or blank in the grid or viewer.
- Silently turning on deletion for existing users.

## Approaches

1. **Library inside the cloud folder.** Originals become the provider's online-only placeholders in place; the
   provider, not Loupe, frees space. Safest, and other apps still see the files. Costs: the library has to move into
   the cloud folder, and screenshots must live outside it since everything inside syncs.
2. **Library stays in `~/Pictures`; Loupe copies into the cloud folder and removes local originals itself (chosen).**
   Builds on today's Cloud Upload; the library doesn't move; skipping screenshots is trivial. Costs: Loupe deletes
   originals itself (hence the strict checks below); cloud-only photos are gone from `~/Pictures` for Finder and
   LightCraft; the copy in the cloud folder takes space until the provider makes it online-only, so Loupe must ask it
   to.
3. **Loupe talks to each cloud's API.** Rejected: no API for iCloud Drive or Proton Drive.

The owner picked 2.

## Design

### Step 0 — provider check (before building the rest)

A small throwaway probe run against each provider folder (Proton Drive is installed on the owner's Mac; install the
Nextcloud desktop client for the NAS; iCloud Drive is always there; Google Drive / Dropbox when available). For a
test file copied into the folder, record:

- does `URLResourceValues.ubiquitousItemIsUploaded` (and `ubiquitousItemIsUploading`, `ubiquitousItemUploadingError`)
  report correctly, and how long until it turns true;
- does `FileManager.evictUbiquitousItem(at:)` make it online-only (check `ubiquitousItemDownloadingStatus` and disk
  usage), or is it refused;
- does a coordinated read (`NSFileCoordinator`) / `startDownloadingUbiquitousItem(at:)` bring it back, and what
  error/behaviour do we get with the provider app quit or the network off (to choose the "unavailable" timeout).

Write the results into this document.

**Results (2026-11-24, 5 MB random file, macOS 27.3):**

| Provider | `isUploaded` turns true | Evict | Space after evict | Coordinated read back | SHA-256 after read |
|---|---|---|---|---|---|
| iCloud Drive | ~6 s | OK | 0 bytes allocated, status NotDownloaded | 1.1 s | matches |
| Proton Drive | ~6 s | OK | 0 bytes allocated, status NotDownloaded | 1.8 s | matches |
| Nextcloud (2026-12-15) | ~2 s | OK | 0 bytes allocated, status NotDownloaded | 1.2 s | matches |

- iCloud reported `ubiquitousItemUploadingError` 4355 (`NSUbiquitousFileUbiquityServerNotAvailable`) for the first
  instant before the upload started. An upload error is therefore not a failure: keep polling, and only `isUploaded`
  counts as confirmation.
- Not tested yet: behaviour with the provider app quit or the network off. The unavailable timeout stays at 30 s.

**Rule from the results:** a provider that can't confirm uploads gets Cloud
Upload only (backup, no cloud-only); one that can confirm but can't evict gets a warning in Settings that space won't
be freed. Detection is per upload folder at run time (the same check, on a small marker file), not a hard-coded list.

### Settings ▸ Cloud

- **Upload to:** as today, plus quick picks for folders found in `~/Library/CloudStorage/*` and iCloud Drive.
- **Free up space on this Mac** — off by default, for new and existing users. Turning it on shows one confirmation
  explaining that originals older than the period will be removed from `~/Pictures` and kept only in the cloud.
- **Keep originals on this Mac for [3] weeks after upload** (1–52 weeks).
- Status line as today, plus "N photos only in the cloud · X GB freed".
- The provider warnings from step 0, and **Download All Originals** (brings every cloud-only photo back; used before
  turning the feature off or changing the upload folder — while there are cloud-only photos, changing the folder or
  Turn Off is refused with that explanation).

### What gets uploaded

As today (every version and sidecar outside Recently Deleted, verified by SHA-256), except screenshots that haven't
been sent. A photo is **uploaded** when every one of its versions has a verified copy whose
`ubiquitousItemIsUploaded` is true. Record per file in `upload_state`: cloud path, SHA-256, and `confirmedAt` (when
the provider first reported it uploaded). A pass re-checks files copied but not yet confirmed. Once a copy is
confirmed, Loupe asks the provider to evict it (when "Free up space" is on), so the cloud folder doesn't double the
library's size during the 3 weeks. *(Builder-check call.)*

**A cloud-only original is never overwritten.** Today a pass replaces the upload at the same root-relative path when
the local file changes. That stays for files that are on the Mac, but a cloud path listed in the manifest is
protected: if a different local file maps to it (a photo was moved away and a new one with the same name arrived), the
new file is uploaded under a free name next to it (`IMG_1 (2).jpg`) and `upload_state` records that cloud path.
*(Builder-check call.)*

### Becoming cloud-only

A sweep runs after each upload pass and daily. A photo goes cloud-only when "Free up space" is on, it is uploaded,
`confirmedAt` is older than the period, its original hasn't been downloaded/changed within the period, and it is not
a favorite, not Keep on This Mac, not in Recently Deleted (hidden photos follow the same rule as the rest). For each photo, as one unit (all versions — RAW, JPEG, edits, Live Photo movie):

1. Make the preview (below) and save it.
2. Re-verify each version without downloading anything: the local file's size/mtime still match `upload_state` (so
   the SHA-256 recorded when the verified copy was made still describes it), the cloud copy's size and mtime are
   unchanged since that copy, and the provider still reports it uploaded. Any mismatch → skip the photo this time.
   The cloud copy is never re-hashed in a sweep: it may be online-only, and hashing it would download it.
   *(Builder-check call.)*
3. Delete the local original versions (not to Recently Deleted). **The XMP sidecar stays in `~/Pictures`**, so
   rating, tags, favorite, hidden and rotation keep working and keep living where they always have.
4. Ask the provider to evict the cloud copies (`evictUbiquitousItem`). Failure here doesn't undo anything; it's
   retried next sweep.
5. Record the photo as cloud-only.

**Manual: Keep Only in Cloud** runs the same steps now for the selection, skipping the period. Photos that aren't
uploaded yet, favorites and Keep on This Mac photos are skipped, with a short note saying how many and why.

### The cloud record (survives an index rebuild)

The index is rebuildable today; the fact that a photo exists only in the cloud must not be lost with it. Keep it in
the library: `~/Pictures/.loupe/cloud/` holds `manifest.json` (per cloud-only photo: its versions' root-relative
paths, cloud paths, sizes, SHA-256, capture date and the metadata the grid/sort/search needs) and `previews/`.
The index mirrors it (a `cloud_only` table or columns on `photo`/`version`) and is rebuilt from it.

**Scanner:** a photo whose original files are missing but which is in the manifest is kept as cloud-only, not
removed. If the original reappears in `~/Pictures` (restored by hand), it becomes filled again.

### Previews

- Made from the display version (the newest edit), long edge **2,560 px**, HEIC (JPEG if HEIC fails), rotation as
  shown. Videos: the poster frame at the same size; Live Photos: the still.
- Grid thumbnails for cloud-only photos come from the preview (the thumbnail cache may be cleared; the preview
  never is).
- The Info panel shows the original's details from the manifest, marked "Original in <cloud name>".

### Downloading an original

Triggered by: opening the photo in the viewer, editing it, favoriting it, Keep on This Mac, Download All Originals.

1. Coordinated read of each cloud copy from the upload folder, copied to a temp name next to its original path in
   `~/Pictures`, SHA-256 checked against the manifest, then moved into place.
2. Evict the cloud copy again (the provider just downloaded it to its folder; leaving it would double the space).
3. Remove the photo from the manifest, delete its preview; the photo is filled, and its period restarts from now.

The viewer shows the preview immediately with a small progress indicator and swaps to the original when it lands.
Arrow keys to the next photo don't cancel the previous download.

**Unavailable:** if the provider reports an error, or there's no progress for a timeout chosen in step 0 (start at
30 s), keep the preview and show a non-blocking note in the viewer: "<Cloud> isn't available right now — showing the
preview." Editing and favoriting show the same note and don't proceed (favorite still sets the flag in the sidecar;
the download retries on the next sweep). The cloud name comes from the upload folder (`ProtonDrive-…` → "Proton
Drive", `Nextcloud` → "Nextcloud", `com~apple~CloudDocs` → "iCloud Drive", else the folder name).

### Moves, renames and deletes of cloud-only photos

- Moving to another album or renaming moves the sidecar and the preview record; the cloud copy stays where it is
  (Loupe never changes the cloud folder except to add files). The manifest keeps the cloud path, so download still
  works; the downloaded original lands at the new location.
- Deleting puts the sidecar and the record in Recently Deleted as today; Restore works; emptying it removes the
  record and preview. The cloud copy stays (today's rule).
- Duplicates and face scan skip cloud-only photos (face scan may use the preview — builder's call).

### Screenshots and screen recordings

- Detected at index time: file name starts with "Screenshot", "Screen Shot", "Screen Recording", "Snímek obrazovky"
  or "Záznam obrazovky"; or EXIF `UserComment` is "Screenshot" (iPhone and macOS set it); or the Apple Photos import
  marked it a screenshot.
- Photos already in the library: a one-time background pass reads only the EXIF header (a few KB per file, local
  files only) of images without a camera make. The first cloud-only sweep waits for it, so no existing screenshot
  (iPhone ones are named `IMG_xxxx.PNG`) is uploaded or freed before it's recognised. *(Builder-check call.)*
- A **Screenshots** item under Media Types (shown only when there are any).
- Not uploaded, and never cloud-only, unless sent. **Send to Cloud** (menu) marks them; from then on they're ordinary
  photos. The mark lives in the sidecar (`loupe:sendToCloud`) so it survives index rebuilds.

### Menu items (right-click and action bar, for one photo or a selection)

- **Keep on This Mac** (checkmark toggle; stored in the sidecar as `loupe:keepLocal`). Turning it on for cloud-only
  photos downloads them.
- **Keep Only in Cloud.**
- **Send to Cloud** (screenshots not yet sent).
- **Download Original** (cloud-only photos).

### Badges

Top-right corner of the grid tile (the favorite heart moves to its left), small, like the existing tile overlays: none / `icloud.fill` / `icloud`. Same
symbol in the viewer's action bar area, with a tooltip ("In Nextcloud, original on this Mac" / "Only in Nextcloud —
showing a preview"). Shown only when an upload folder is set.

### Docs and version

Update `docs/FEATURES.md` (Cloud section, Media Types, menus, Settings table). This is a major feature: release as
**1.6.0** (`scripts/release.sh feature`).

## Left to the builder

- Exact schema/migration shape, manifest format details, sweep scheduling.
- Tile badge size and placement details within the existing overlay style.
- Whether face scan uses previews for cloud-only photos.
- How tests fake a provider (a temp folder where "uploaded" and "evict" are simulated behind a small protocol is
  expected, so the deletion path is testable without a real cloud).
