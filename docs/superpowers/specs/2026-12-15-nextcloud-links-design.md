# Nextcloud share links

Status: build started at the owner's request, 2026-12-15. Builds on
[Share to a cloud folder](2026-12-15-share-to-cloud-folder-design.md), where share links were a non-goal.

## Intent

Hand out a link to chosen photos straight from the library, without opening Nextcloud.

## Goals

- **Share ▸ Nextcloud Link ▸ Public Link / Link with Password / Private Link.** The link is copied to the clipboard.
- Public and password links, and each cloud folder, offer Original, High Quality and Small in the menu.
- Connect once in Settings by approving Loupe in the browser. Loupe gets its own access key, which can be revoked.
- Links to whole albums, Favorites and other sidebar items, as a snapshot.
- A folder of the user's choice for shared copies, such as one on the server's big disk.
- Stop Sharing in Loupe, and Stop Sharing and Delete Copy.
- The server's rules are respected: links turned off, required password, required end date.

## Non-goals

- Links for Proton Drive or other clouds.
- Managing shares made outside Loupe, or sharing with named people.
- Replacing anything on the server, or deleting anything other than the copies Loupe uploaded for a link.
- Links that follow an album as it changes.

## Design

**The links**

| | Who can open it | What is shared |
|---|---|---|
| Public | anyone with the link | a new copy in the shares folder, in the size picked |
| Password | link and password, optional end date | the same |
| Private | people who sign in and can open the folder it is in | a new copy in the folder for private links, in the size picked |

Several photos: one new folder and one link.

**Connecting** (Nextcloud Login Flow v2). The address is https only. The browser approves; Loupe polls for up to
20 minutes, and this can be cancelled. A login, poll or server URL that isn't https on the typed host is refused.
Loupe follows no redirects at all, so its key can't reach another host; if the server redirects, the error names the
address to enter. Disconnect revokes the key and forgets it here even if the server can't be reached, and says so.

**Public and password links**

1. Ask the server for its rules, then for the password, then warn if a file would keep its location.
2. Export to a temp folder in the size picked. High Quality and Small never have a location. Original removes it from
   JPEG, PNG and TIFF; if one is still found (a place name), a High Quality JPEG is made instead. If a location is left
   even then, nothing is shared. Other originals (HEIC, RAW) and all videos keep theirs, after the warning in step 1.
3. Upload over WebDAV from the file, never over an existing one (`If-None-Match: *`, then " (2)"), and check the size.
4. Create a read-only share. If the server refuses the password, ask again with its message; nothing is uploaded twice.

Photos are exported and uploaded one by one, so they never all need space on the Mac. A connection error, 423 or 5xx
(not 507) is tried twice more. After a lost answer Loupe first looks whether the file arrived. If some photos still fail,
it asks whether to share the rest; three in a row without a connection end the upload. Signed out, a full server, or no
photo arriving: an error and no link.

**No link, no copies.** Whenever an upload ends without a link (cancelled, "Share the rest?" declined, given up at the
password, an error), Loupe removes what that upload put there, by the rules for Delete Copy below.

- It deletes the files it recorded, then the new folder if that is empty and still the same one.
- A file that was cut off has no recorded id. In the folder made for the upload, a file of that exact name and size is
  taken to be it. A single file goes straight into the shares folder, where it could be anyone's: it stays and is named.
- If the answer about the share got lost, the copies may be in use. Like Delete Copy, Loupe asks for shares first, and
  keeps the copies if there is one or if it can't find out.
- It runs in its own task, so the cancel doesn't stop it, for at most 30 s, and no other link can be made until it ends.
  It looks twice after a cut-off, as the server may still be finishing the file.
- If anything stays, the message names the folder and why. Otherwise: "Cancelled. Nothing was left in Nextcloud."
- Making the folder is finished even after a cancel, so that Loupe knows its id.

The notice shows the progress with Cancel. One link is made at a time. Cancel is off while the link itself is made, as it
could then exist without Loupe knowing it.

**The shares folder** is `Loupe Shares` until another is chosen in Settings, per account. The folder picked on the Mac is
mapped to its server path as for private links. It can't be the Nextcloud folder itself, in the library, or in the cloud
upload's folder. A chosen folder is used as it is and must exist on the server before each upload: Loupe neither makes it
nor falls back to `Loupe Shares`, as that may be on the wrong disk. Copies made before aren't moved, since moving them to
another storage could break their links.

**Photos that aren't on this Mac.** An original that is online-only, in a connected folder or in the upload folder, is
copied on the server with WebDAV `COPY` and `Overwrite: F`, if its folder is in `CloudStorage/Nextcloud-*`. The app tells
the feature where each file is (`Nextcloud.cloudSources`) and downloads one only when it must be read
(`fetchOriginal`), so these menu items don't download first as others do.

- Only where the upload would be the original byte for byte: size Original without a rotation to apply, and videos.
- Just before copying, the source must have the recorded size and, within a second, the modification time. That also keeps
  Loupe from copying from another account than the folder's. The source gets `PROPFIND` and `COPY`, nothing else.
- The copy's size is checked and its id recorded, so Delete Copy and the cleanup work as for uploads. If the size is wrong,
  the source changed in between: no link is made, and the copy is removed.
- Names, retries and lost answers are those of uploads. A refusal (any HTTP error but 401 and 507) means download and
  upload. After a 5xx Loupe first looks whether the copy arrived after all.
- A copy keeps its location. Where the location would be removed, the question has Remove Location (default: download),
  Keep Location and Cancel. Keeping is only for those files, and also holds if the server then refuses to copy.
- High Quality and Small are made from the preview if that gives the same number of pixels as the original would: Small
  from 2,048 pixels on the long side, or the original's if it is smaller; High Quality only if the preview is as large as
  the original. Previews have no location, and the photo's rotation is applied as usual.
- If downloads fail three times in a row, the rest aren't tried.
- Photos that are here and in the backup are still uploaded.

**Albums.** A sidebar item's Nextcloud Link reads its photos from the index by the item's scope alone: no filters, no
search, never hidden photos. Not offered for Hidden, Recently Deleted, Duplicates, Imports, People, Unable to Upload and
devices. The copies always get a new folder, named after the item and the day; characters that some systems refuse
become "-", and the name is cut to 180 bytes. One question gives the number of photos, says that it is a snapshot, and
warns about locations that stay. The versions shared are the ones Share picks; sidecars never are.

**Stop Sharing and Delete Copy.** Apart from uploads that end without a link, this is the only place where Loupe deletes
in the cloud.

- Each link records its copy: path, file id, and for each file its name, id and size. Older links have no record and
  offer only Stop Sharing.
- Refused before anything happens: an empty path or one with `.` or `..`; anything directly in the user's root; the shares
  folder, the folder for private links, or a parent of them; anything in, or holding, the cloud upload's folder or a saved cloud folder.
- The share goes first. If that fails, nothing is deleted.
- The copy stays if another link of Loupe's uses it, if Nextcloud lists a share of it or of a file in it, or if its id
  changed. A file also stays if its size changed. Already gone is fine.
- A share of a parent folder doesn't count: that is how private links work. `GET shares?path=` returns only shares of that
  very file or folder (the server's source, stable31: `getSharesBy` compares `file_source` with its id); inherited ones
  have their own address, `shares/inherited`. Someone else's share of the copy may be left out by the server if the account
  isn't allowed to share it again.
- In a folder only the recorded files are deleted, one by one, each checked just before. The folder goes only if a new
  listing is empty. WebDAV can't delete "only if empty", so a file arriving between that listing and the delete would go
  too, to Nextcloud's trash if that is on.
- Any answer Loupe can't read counts as "keep". If something stays, the link is gone from the list and the message names
  the folder and the reason.

**Private links.** A copy in the shares folder would be useless, as nobody else has access to it. So Settings has a second
folder, "Private links go to", with the same mapping, refusals and storage per account, and its own choice to remove
locations (on by default). Export, upload, questions, names and cancelling are those of public links. No share is made:
the link is `/index.php/f/<file id>` of the file or the new folder, whose id is read before anything is uploaded. The
server's rules for public links don't apply. Loupe can't tell who has access to the folder, so the album question and the
caption say that everyone who can open it sees the photos. With locations kept by choice, an album's question says so and
a selection isn't asked about.

A private link is listed with Copy Link and Delete Copy. Deleting follows the rules below, without a share to end. The link
stays listed while any of its copies remain, as people can still see them; it goes if only other people's files are left.

**Private links without that folder** work as before, for selected photos only: the photos go to a
saved cloud folder in `CloudStorage/Nextcloud-*`, with that folder's settings. Its path below `Nextcloud-*` is *assumed*
to be the path on the server, so Loupe gives a link only once the server has a file there with the same size. It gives
up after 2 minutes in which no file arrived. Several such folders: a submenu. None: no item.

**Shared Links** in the same menu lists the 15 newest links, each with Copy Link, Stop Sharing and Stop Sharing and Delete Copy, then All Links…, which
opens Settings. It also shows when the server has turned links off, so old ones can be removed.

**Cloud folders** have the sizes as a submenu, with a tick on the folder's size. The size picked is saved as the folder's.

**What is kept.** The account, its key, the server's rules, the two folders and the links are one Keychain item, never preferences: a
share link is a key too. Passwords for links are never stored. Logs and errors contain no links, keys or passwords.

**Settings ▸ Sharing ▸ Nextcloud:** Connect/Disconnect, the account, the two folders, and the links with Copy Link and Stop Sharing.
Private links through a saved cloud folder aren't listed. Stop Sharing removes a link from the list
only once the server confirms the share is gone. A "not found" is checked with a second request, because Nextcloud
gives the same answer for a file that is locked. After Disconnect links keep working;
connecting the same account again brings the list back.

## Tests

With a fake HTTP transport and an in-memory key store: sign-in, foreign host and http refused; path encoding; no
overwrite; location removed from HEIC and JPEG; failures, retries, cancelling and what it removes; a missing shares folder; hidden photos; folder names;
each rule for deleting copies; copies on the server, with the source only read, the location question, refusals and lost
answers; previews by size; private links through their folder, without a share; errors inside HTTP 200; required password
and end date; private link only on matching size, and its timeout; redirects not followed; Stop Sharing and its
failures; no secrets in logs or preferences.

## Limits

- Files go up in one request, so a server or proxy with an upload limit may refuse large videos.
- A server with a certificate macOS doesn't trust can't be connected.
