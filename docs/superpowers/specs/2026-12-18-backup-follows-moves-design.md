# The backup follows moves

Approved by the owner on 2026-12-18.

## Why

Putting the library in order (moving photos between albums, renaming folders, in Loupe or in Finder) should leave the
backup in the cloud in the same order. Today a moved file is uploaded again under its new path and the old copy stays,
so the cloud fills with duplicates in the old layout. Photos that are only previews on this Mac (their original is only
in the cloud) can be moved in Loupe already, but their cloud file stays where it was. A later feature (sorting by a
prompt, e.g. "Iceland trip: from date 1 to date 2") will move many photos at once, including preview-only ones, so this
must work for them too.

## Goals

- A file the backup copied (`upload_state.isOurs`) whose library file now has another path, with the same content
  (SHA-256), is moved in the upload folder to the path the new one would get, instead of being uploaded again. The
  cloud's app turns that into a move on the server: nothing is uploaded twice. Works for moves made in Loupe and in
  Finder, for folder renames and for sidecars (the rating file follows its photo).
- A photo whose originals are only in the cloud, moved in Loupe (one photo or a folder rename), has its cloud files
  moved the same way, and its records (`CloudOriginal.File.cloudPath`, `upload_state`) follow.
- A folder in the upload folder that a move left empty is removed (only if it holds nothing at all).

## Non-goals

- Deleting a photo in Loupe still leaves its cloud copy.
- Nothing changes in connected folders (the phone's).
- Duplicates left by earlier moves stay where they are.

## Anti-goals (a failure even if it works)

- A file Loupe didn't put there is moved, replaced or deleted.
- A copy is moved when the content doesn't match exactly, or when it's unclear which library file it belongs to (two
  library files with the same content: the copy goes to at most one; the other is uploaded as today).
- An online-only file is read or downloaded to compare it (use the recorded SHA-256 in `upload_state`, never the
  cloud file's bytes).
- Free up space on this Mac removes an original whose moved copy the cloud hasn't confirmed: after a move the record
  counts as confirmed only once the provider confirms the file at its new path, as for an upload.
- An existing file at the new path is replaced: the moved copy gets the next free numbered name, as uploads do.

## Approach

Chosen: by content, in the backup pass. Before uploading a new library file, the pass looks for Loupe's own record whose
library path is no longer in the library (not in `current`) with the same size and SHA-256, whose cloud copy is still as
Loupe left it (`isAsLeft`), and renames that cloud file (`rename(2)`, no replacing) to the planned slot. Considered and
rejected: recording each move as it happens in Library (misses Finder moves and crashes between the two steps).
Preview-only photos are moved by Library when it moves their records (`moveGroupLocked`, `renameFolderLocked`),
since the backup pass never sees them as files.

## Left to the builder

Exact code structure, how the pass finds candidates cheaply (hash only files whose size matches an orphaned record),
how empty folders are found, and the tests (Tests/LoupeIndexTests/CloudUploaderTests.swift style, a fake provider).
