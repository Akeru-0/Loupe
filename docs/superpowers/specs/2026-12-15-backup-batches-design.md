# Cloud Upload in batches

Status: approved by the owner 2026-12-15.

## Intent

Back up a library that is larger than the Mac's free space (about 70 GB, with about 51 GB free) to a Nextcloud folder.
Today Cloud Upload copies everything at once, so the disk would fill up before the sync app could free anything. It also
replaces whatever is at the target path, even a file it never uploaded.

## Goals

- Never more than one batch on the disk that the cloud hasn't confirmed; confirmed copies become online-only.
- Never replace a file Loupe didn't upload.
- Stop with a clear reason when the disk is nearly full or nothing gets confirmed, and continue later.
- Works with any folder. No provider is recognised by name.

## Non-goals

- Removing originals from the Mac (the 2026-11-24 plan).
- Syncing: nothing comes back from the cloud, and nothing is deleted there.

## Anti-goals

- Touching a local original.
- Evicting a copy before the provider confirmed it, or a file Loupe didn't put there.
- Downloading the backup again, for example after an index rebuild.

## Approaches

1. **A rolling window of unconfirmed copies (proposed).** Copy while there is room in it; otherwise wait for confirmations
   and evict. No sync app has to behave in a special way.
2. **Fixed batches, each finished before the next.** Simpler to explain, but one slow file holds up everything.
3. **Only watch the free space.** Fills the disk up to the reserve, and needs the evictions anyway.

## Design

**Limits:** 1 GB or 200 files copied but not confirmed (one larger file may go alone), 10 GB kept free, 10 minutes without
progress. A large file gets longer, counted at 250 KB/s, so a long video isn't taken for a stopped sync app. *(Planning
call.)*

**Provider:** a small protocol (does this folder track uploads, is this file uploaded, evict, free space), so tests use a
fake one. The real one asks whether the folder is a ubiquitous item. If not (NAS, plain folder), files are copied as today
with only the low-space check.

**Confirming:** only `ubiquitousItemIsUploaded` counts. A copy is first asked about one poll (2 s) after it was made. Before
evicting, its size and time must still be what Loupe left. A refused eviction isn't a failure; it is tried again every
5 s while the pass waits, up to three times at its end, at the start of every later pass, and when space runs low. After 20
refusals in a row a round stops. (The first run against a real Nextcloud had 5 of 63 refused.) The first refusal's error
goes to the Activity Log, without a path. Every pass starts with the copies still unconfirmed, so a relaunch copies nothing twice.

**Where a file goes**, the first that applies:

| At the target path | Loupe |
|---|---|
| nothing | uploads there |
| same size and time as the original | counts it as uploaded, unread |
| what Loupe left there (record, size and time agree) | replaces it |
| same size, other time | compares by SHA-256 (may download that file); the same: counts it as uploaded |
| anything else | leaves it, and tries `IMG_1 (2).jpg`, `IMG_1 (3).jpg`… |

- Names are compared ignoring case. Times also match when one of them is the other cut or rounded to a whole second, as
  servers may keep only seconds. *(Planning call.)*
- All files of a photo get the same number where possible. If the photo moves to a new number later, its sidecar is
  uploaded again under that number.
- A file that was only found there is recorded as not Loupe's: never evicted, never replaced.

**Record:** `upload_state` is kept per upload folder and gains the cloud path, the copy's size and time, whether Loupe made
it, `confirmedAt` (as the 2026-11-24 plan needs) and whether it was evicted. Today it isn't tied to a folder, so after
choosing another one, everything already uploaded would be skipped. Rows from older versions have no folder: the first pass
takes over those whose copy is in its folder with the recorded size and time, and forgets the rest.

**Pausing** ends the pass with a reason, not with failed photos. The next pass continues. If none starts
earlier (a change, a relaunch, Upload Now), Loupe starts one after 15 minutes, so a backup goes on overnight. The same goes
for a folder that isn't available, but not for one inside the library. There is one timer at most; Turn Off and another
folder or library cancel it.

**Speed limit** (No limit, 10, 5, 2 or 1 MB/s; 5 at first; for all libraries): the sync app does the uploading, so Loupe
can only space out its copies. The next copy starts once the last one's size has had its time at the limit, counted from
when that copy began, so time lost earlier is never made up for with a burst. Only ten seconds' worth may be unconfirmed,
or one file. A single large file goes as fast as the sync app sends it, and the wait comes after it. A plain folder is
paced the same way; files that are there already cost nothing. This wait doesn't count towards "no confirmation", and a
change applies to a running pass.

**Staying awake:** on mains power, a pass holds an assertion against idle system sleep. So does the wait for a retry after
"no confirmation" or an unavailable folder, until 2 hours after the last copy or confirmation (or the first try, if there
was none). Low disk space doesn't fix itself, so that wait lets the Mac sleep. Nothing is held on battery or while idle.

**Cancelling** is safe at any point: a file gets its name only once it is complete and checked. Temp files older than a day
are removed at the start of a pass, only in folders Loupe uploads to.

**Settings ▸ Cloud:** "Backing up… 1,240 of 18,300 files · waiting for Nextcloud to confirm", and the paused reasons.

## Tests

One or more for each rule above, with temp folders and a fake provider whose evicted files can't be read.
