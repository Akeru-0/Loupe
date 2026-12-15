# Search by photo content (Apple Vision labels)

## Intent

Typing a word like "mountains" in the sidebar search should find photos that show mountains, even when no file
name, folder, tag or album says so. Today search only matches text fields (`PhotoQueries.swift`, the
`searchText` clause), so content searches return nothing.

## Goals

- Optional (off by default) background scan that labels each photo's content on this Mac.
- Search matches those labels alongside the existing six fields, with the same box and the same behaviour.

## Non-goals

- Free-text / scene search ("sunset over a lake"), CLIP or any downloaded model.
- Non-English search words ("hory"). Labels are Apple's English vocabulary.
- Showing labels in the Info panel, smart albums by label, editing labels.

## Anti-goals

- Slowing the app down or blocking the UI while scanning.
- Search returning lots of obviously wrong photos for a common word (labels must be filtered by confidence).
- Sending any photo off the Mac.

## Approaches

- **A. Apple Vision labels (chosen).** Built-in image classifier, ~1,300 fixed English labels, no download, fast,
  fits the existing face-scan pattern. Limited to single English words from Apple's list.
- **B. CLIP embeddings via ONNX.** Free-text and multilingual, but a ~300 MB download, more code, and ranked results
  change how search behaves. Can be added later on top of A.

The user picked A.

## Design

**Storage** — migration `v12`:

- `photo_label(photoId INTEGER REFERENCES photo(id) ON DELETE CASCADE, name TEXT NOT NULL, confidence REAL NOT NULL,
  PRIMARY KEY (photoId, name))`
- `label_scan(photoId PRIMARY KEY REFERENCES photo(id) ON DELETE CASCADE, versionPath, modified, rotation, scannedAt)`
  — mirrors `face_scan`, so a photo is labelled once and again when its shown file changes or is turned.

**Labelling** — a `LabelScanner` actor next to `FaceScanner` in `LoupeFaces` (that module already has Vision, image
loading and the index; renaming the module is out of scope). For each pending photo (same selection rules as
`FaceScanner.pendingPhotos`: display version, not video, not Recently Deleted, new or changed) it loads the image at
a modest size and runs Vision's image classification. Kept labels are those Vision is confident about (use
`hasMinimumPrecision(_:forRecall:)` or a confidence floor); store name and confidence.

**Scheduling** — `scheduleLabelScan()` on `AppModel`, triggered in the same places as `scheduleFaceScan()` (library
opened, after a rescan of changes) when the setting is on; a burst of changes makes one pass; independent task from
the face scan.

**Settings** — a new "Search" section in Settings with a toggle "Search by photo content" and a line explaining it
uses macOS's built-in Vision on this Mac, English words. Shows progress ("Labelling 120 of 4,300") and a finished
line, like the Faces section. Turning it on starts a scan; turning it off cancels the scan and deletes all
`photo_label` / `label_scan` rows so search stops using them.

**Search** — one more `OR EXISTS (SELECT 1 FROM photo_label l WHERE l.photoId = p.id AND l.name LIKE ? ESCAPE '\')`
in the `searchText` clause. Vision labels are singular ("mountain"), so for the label match only, a trailing "s" /
"es" is also tried ("mountains" → "mountain"). Other fields keep their current matching.

## Calls made (correct if wrong)

- Off by default; turning off deletes the labels.
- English only, since the language question wasn't answered.
- Lives in `LoupeFaces` rather than a new module.
- The label scan decodes images on its own instead of sharing a pass with the face scan (simpler; revisit if slow).
- Plural handling is a simple trailing-s strip for labels only.

## Left to the builder

- Vision API flavour (`VNClassifyImageRequest` vs the macOS 15 `ClassifyImageRequest`).
- Exact confidence threshold — tune on a real library so "mountain" returns mostly mountains.
- Image size used for classification.

## Tests

- Search SQL: a photo with a `photo_label` row is found by its label and by the plural; not found when the setting's
  rows are cleared.
- Pending selection: unlabelled, changed and rotated photos are pending; videos and Recently Deleted are not.
- Migration applies on an existing index.
