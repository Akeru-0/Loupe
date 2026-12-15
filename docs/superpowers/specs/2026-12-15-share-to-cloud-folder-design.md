# Share to a cloud folder

Status: approved by the owner 2026-12-15. Step 1 of 3 (see Later steps).

## Intent

Put chosen photos into a cloud straight from the library. The owner has Nextcloud (the main cloud) and Proton Drive
(used when sharing with people, or whenever they want the option). Both are ordinary folders under
`~/Library/CloudStorage`, uploaded by their own apps. Cloud Upload covers only the whole library into one folder.

## Goals

- Share ▸ lists the saved cloud folders; picking one sends the selection there.
- Each folder keeps its own settings; a new one starts with the settings last chosen.
- Works with any folder, not only these two clouds.

## Non-goals

- Share links: made in Nextcloud or Proton.
- Logging in to clouds.
- Showing photos that are in the cloud, or removing originals from the Mac (later steps).

## Anti-goals

- Changing the library, or overwriting or deleting anything in a cloud folder.
- Saying photos are "uploaded" when they are only copied: the sync app does the upload.

## Approaches

1. **Saved folders in the Share menu (proposed).** Reuses Share's sizes, rotation and Remove Location. Copies only.
2. **Several Cloud Upload folders.** Always sends the whole library; doesn't fit picking photos.
3. **The macOS share sheet.** Depends on what each cloud's app offers there, and can't remember a folder or size.

## Design

**Share menu**, under the existing sizes: one item per saved folder ("Nextcloud ▸ Photos"), then **Add Folder…**.
Add Folder… asks for the folder and saves it; it sends nothing by itself.

**Settings ▸ Sharing ▸ Cloud Folders:** the list, with Add and Remove. Per folder:

| Setting | Values | First folder ever |
|---|---|---|
| Name | text | cloud and folder name, from the path |
| Size | Original, High Quality, Small | Original |
| Remove location | on / off | on, as Share today |

The list is shared by all libraries. Removing a folder only removes it from Loupe, and its settings are remembered:
adding the same folder again brings them back.

**Sending**

1. Export to a temp folder with the folder's settings, as Share does now (same choice of version, same limits on
   removing location from RAW, HEIC and videos).
2. Copy under a temp name, check by SHA-256, then move into place. Off the main thread.
3. Same name, same content: skipped. Same name, different content: saved as `IMG_1 (2).jpg`.
4. A video sent to a folder set to High Quality or Small goes as its original. *(Planning call.)*
5. The Activity Log says "12 photos copied to Nextcloud ▸ Photos". Failures show an alert with how many and why.

A folder that is missing (app not running, drive unplugged) gives an error naming it; it is never created. Folders
inside the library, or containing it, are refused, as in Cloud Upload.

## Tests

Settings kept per folder, reused for a new one, and restored on re-adding; copy verified; identical file skipped;
name clash never overwrites; missing and overlapping folders refused; one failed file doesn't stop the rest.

## Later steps (decided 2026-12-15, designed separately)

- **Step 2, originals in the cloud:** the 2026-11-24 plan, with **Nextcloud** holding the originals. The provider
  check passed for Nextcloud on 2026-12-15.
- **Step 3, photos already in the cloud:** mainly photos the owner's phone uploads to Nextcloud. Preview on the Mac,
  original downloaded on click. Per folder: in All Photos, or only as an album.
  - Photos that did not get to the cloud from this Mac carry a **phone icon**.
  - Proposed: "from this Mac" means Loupe's own upload record lists the file. A photo both imported here and uploaded
    by the phone is shown once, matched by content.
