# Loupe features

Loupe is a photo library for macOS 15 or later. Your photos stay as ordinary files in ordinary folders.
Loupe indexes them, shows them, and keeps everything you set (ratings, tags, favorites, rotation) in XMP
sidecar files next to the photos. Other apps can read those files, and Loupe doesn't lock anything away in a
database of its own.

This guide describes what Loupe does today.

---

## Your library

### A library is a folder

- **Default folder.** The library is `~/Pictures`. Choose another under **Settings ▸ General ▸ Root folder**.
- **Folders are albums.** A folder that holds photos is an album. A folder that holds only other folders is a
  group: it shows everything inside it and expands in the sidebar.
- **Photos at the top.** Photos lying directly in the library folder appear in **Library** but in no album.
- **Folders Loupe skips:**
  - hidden folders
  - app and library packages, such as `.photoslibrary` or `.lrlibrary`
  - anything listed under **Settings ▸ General ▸ Excluded folders** (by default `LightCraft Library`)
- **Changes made outside Loupe show up automatically.** Loupe watches the folder, so a photo added, moved or
  edited in Finder or another app appears in Loupe a moment later.

### Special folders

Loupe creates and manages these at the top of your library:

| Folder | What it's for |
|---|---|
| `Photos` | Where imports go by default. Shown in Library, not listed as an album. |
| `Recently Deleted` | Deleted photos wait here for 30 days. |
| `Favorites` | A copy of every favorite photo, for editing in other apps (see [Favorites folder](#favorites-folder)). |
| `.loupe` | Hidden. Holds your smart albums, people names, Favorites-folder records, the list and previews of originals that are only in the cloud, and originals that wait 7 days before they are deleted. |

### How files become one photo

Loupe groups files that belong together into one photo:

- **RAW + JPEG** with the same name, such as `IMG_1.CR2` and `IMG_1.JPG`, are one photo.
- **Live Photos.** An image and a movie with the same name form one Live Photo.
- **Edited versions** join their original when the file name adds an *edit marker* to the original's name:
  - `IMG_1-edited.jpg`, `IMG_1_edited.jpg` and `IMG_1 (edited).jpg` all join `IMG_1`.
  - You can change the markers under **Settings ▸ General ▸ Edit markers**.
- **LightCraft exports** saved next to a RAW are recognised as edits.

The newest edit is what you see. Every file of a photo is a *version*, and you can switch between versions in
the viewer.

### Where your settings live

| What you set | Where it's saved |
|---|---|
| Rating, favorite, hidden, tags, rotation | The photo's `.xmp` sidecar, next to the photo |
| Albums | Real folders on disk |
| Smart albums, people names | `.loupe/` inside the library |
| Index, thumbnails | `~/Library/Application Support/Loupe` and `~/Library/Caches/Loupe` (both can be rebuilt) |

How Loupe treats your files:

- **The image file itself is never modified.** Rotation, for example, is stored in the sidecar.
- **Sidecars are edited carefully.** Loupe changes only the fields it owns and leaves everything else in the
  sidecar untouched.
- **Nothing is overwritten.** If a file name is already taken, Loupe adds ` (2)`.

---

## The window

### Sidebar

**Top section**
- **Library**: every photo.
- **Favorites**: photos marked as favorite.
- **Recently Added**: photos added in the last 30 days.

**Devices**
- Appears while a camera card or an external drive is connected.
- Pick a card to import from it.
- Each item has an eject button.

**Pinned**
- Pin any sidebar item from its right-click menu to keep it here.
- Drag pinned items to reorder them.

**Media Types**
- **Videos**, **Panoramas** (photos at least twice as wide as tall) and **RAW**.
- Each appears only if your library has that kind of photo.

**Utilities**
- Your [connected folders](#connected-folders) first, each with its icon.
- **People**: faces and pets Loupe has recognised.
- **Edited**: every edited photo, newest edit first.
- **Not in an Album**: photos loose at the top of the library or in the `Photos` folder imports go to (also its
  subfolders, such as `Photos/2026`).
- **Backed Up**: photos whose every file the cloud has confirmed in the [upload folder](#cloud-upload), as it is now (or
  that a [connected folder](#connected-folders) has), and photos whose originals are only in the cloud. The same photos the
  filled cloud marks in the grid. Only while cloud upload is on.
- **Not Backed Up**, with their number: the library's other photos, only while cloud upload is on. Photos under Unable to
  Upload are here too. A NAS or plain folder can't confirm uploads, so its photos stay here.
- **Only in Cloud**: photos whose originals aren't on this Mac (see [Originals in the cloud](#originals-in-the-cloud)).
- **Kept on This Mac**: photos [Free up space](#free-up-space-on-this-mac) leaves here: marked Keep on This Mac, and
  favorites and edited photos while Keep favorites / Keep edited photos on this Mac are on. Only while Free up space is on.
- **Leaving Soon**: photos whose originals wait in the 7-day holding folder. The title bar says when they leave;
  right-click **Put Back** brings the chosen ones back, as Download Original does.
- These views show only your library's own photos, none in Recently Deleted or Hidden, and appear only when they have photos.
- **Duplicates**: identical copies of the same photo.
- **Imports**: what you imported from cards, grouped by day.
- **Hidden** and **Recently Deleted**: both locked behind Touch ID or your password.
- **Unable to Upload**: appears only when cloud upload has failed for some photos.

**Albums**
- Your smart albums first, then your folders.
- A [cloud album](#cloud-albums) has a cloud mark at the end of its row.

**Tags**
- One item per tag used in your library.

**Making the sidebar your own**
- Drag a section header onto another to change the section order.
- Drag albums to reorder them.
- Right-click an album and choose **Change Icon…** to pick one of 24 icons.
- Right-click a connected folder and choose **Icon** to pick its icon.
- Right-click an album, tag, media type, Library, Favorites, Recently Added or Edited and choose
  **Nextcloud Link** to share all of it (see [Nextcloud links](#nextcloud-links)).
- Sections with nothing in them are hidden (except Albums).
- **Settings ▸ Sidebar** shows or hides Favorites, Recently Added, each media type, each Utilities item and each
  connected folder, and the Media Types, Albums and Tags sections as a whole, for all libraries. Library always shows.
  Everything shows until you hide it, and an item without photos stays hidden anyway. Right-click one of these items and
  choose **Hide from Sidebar** to do the same. Hiding the item you are on goes back to Library.

**At the bottom**
- The number of photos, and above it how the [cloud upload](#cloud-upload) is doing, if it is on: how far it is, whether
  everything is backed up, or why it stopped. Hold the pointer over it for the details. Click it for **Settings ▸ Cloud**,
  or for **Unable to Upload** if files failed.

### Toolbar

- **Back (⌘[)**: closes the viewer, or goes back to the previous sidebar item.
- **Get Info**: details about the selected photos (see [Info](#info)).
- **Play Slideshow**.
- **Share**: Original, High Quality or Small, with an option to remove location, a copy to one of your cloud
  folders, or a Nextcloud link (see [Sharing](#sharing)).
- **Favorite**: marks the selection as favorite, or unmarks it if every selected photo already is.
- **Rotate Left**: Option-click rotates right.
- **Zoom slider**: 3 to 15 photos per row.
- **Filter**: by minimum rating, by kind (Has RAW, Without RAW, Videos, Edited in LightCraft), by camera or by
  lens.
- **Sort**: by Capture Date, Date Added, Name or Rating, ascending or descending. Inside Edited you can
  also sort by Date Edited.

In a narrow window, the buttons fold into an **Actions** (…) menu.

### Search

The **Search** field at the top of the sidebar narrows whatever you're looking at, together with the filters.

- **What it matches:** each word anywhere in a photo's
  - file name
  - folder
  - camera model
  - lens model
  - tags
  - album names imported from Apple Photos
- **Filters** can stand next to the words. Everything must match: the words, the filters, the toolbar filters and
  the sidebar view. They work on every photo the grid shows, phone photos and photos only in the cloud too.

| Filter | Finds |
|---|---|
| `1.9.2026`, `9.2026`, `2026` | taken on that day, in that month, in that year |
| `>1.9.2026`, `<15.9.2026` | taken from that day on, up to that day (the day included) |
| `1.9.2026-15.9.2026` (or `–`, `..`) | taken from the first day through the last |
| `camera:sony`, `lens:50mm`, `name:IMG_` | camera, lens or file name contains |
| `tag:work`, `album:Trips`, `person:Anna` | has the tag, is in the album (and its subalbums), shows the person |
| `rating:4`, `rating:4+`, `rating:<3` | exactly, at least, fewer stars |
| `fav`, `edited`, `raw`, `video`, `pano` | favorites, edited photos, with a RAW file, videos, panoramas |
| `-raw`, `-tag:work` | a minus turns a filter around |
| `fav \| edited` | either side: `fav raw \| tag:work` is favorite RAWs, or anything tagged work |

- Dates are written day.month.year, or as `2026-09-01`, and are days as your Mac's calendar has them (as the grid
  groups them). Photos without a date never match a date.
- Quotes keep spaces together: `album:"Iceland 2026"`, or `"black sand"` as one phrase.
- A `|` means "or" between the groups around it; a space means "and" and goes first, so `a b | c` is (a and b) or
  c. Each group can hold filters and words, the spaces around `|` are optional (`fav|edited`), and a `|` in quotes
  is text. The groups still stay inside the sidebar view and the toolbar filters. A `|` with nothing on one side is
  left out, which a note under the field says.
- Album, tag and person must be written whole, as the album's folder path (`Trips/Iceland`) or name.
- A word that looks like a filter but isn't one (`31.2.2026`, `rating:9`) is searched as text; a note under the
  field says so.
- **Rest on the magnifying glass** (or click it) for a list of every filter with an example; click an example to
  add it to the search.
- **Save as Smart Album…** appears under the field when the search has filters. It opens the smart album sheet
  with the same conditions; plain words become "Filename contains", which the sheet points out. With `|`, it saves
  when every group is a single filter or word (the smart album then matches any condition); a smart album can't
  hold "and" inside "or", so otherwise the link is off and resting on it says why.
- **What it doesn't match yet:** photo content (searching "mountains" doesn't find mountains unless the word is
  in one of the fields above), titles and captions.

### Activity Log

**View ▸ Activity Log (⌥⌘L)** opens a panel listing what Loupe has been doing:

- scans and imports
- script output
- Favorites-folder syncing
- errors

What the cloud upload, downloads and Free up space do, file by file, is in [Cloud Activity](#cloud-activity).

### Picking up where you left off

Loupe remembers, for each library:

- the sidebar item you were on
- the zoom level
- your place in the grid
- the photo open in the viewer
- the filters and sort order

It doesn't remember search.

---

## Browsing photos

### Grid

Each tile shows the photo at its own shape, with small badges, white on dark parts of the photo and black on light ones:

| Where | Badge |
|---|---|
| Bottom left | File types (`RAW JPG`, `HEIC`, `LIVE`), or a video's length |
| Bottom right | Rating (`★4`) |
| Top right | With an upload folder: a filled cloud when the cloud has the photo, an outlined one when the original is only there. ♥ for favorites, to its left |
| Top left | Sliders icon for edited photos: in LightCraft, or with an edited version |

**Selecting and moving around**
- Click, Shift-click, Command-click or drag a box to select.
- The arrow keys move the selection; Shift + arrows extend it.
- **⌘A** selects all.

**Zooming**
- Use the slider, **⌘+** / **⌘−**, or pinch on the trackpad.

**Drag and drop**
- Drag photos to Finder or another app to copy their files there.
- Drag photos onto an album in the sidebar to **move** them into that album.

### Viewer

- **Open:** double-click a photo or press **Space**.
- **Close:** **Space**, **Esc** or ✕.
- **Next / previous photo:** **←** / **→**.
- **Zoom:**
  - Pinch, or **⌘+** / **⌘−**, up to 400%.
  - The toolbar's zoom slider zooms the photo too, from fit-to-window (far left) to 400% (far right), and follows
    every other way of zooming; in a narrower window its − / + buttons step like **⌘−** / **⌘+**. Off for videos.
  - Double-click switches between fit-to-window and 100% at the point you clicked.
  - Zooming in loads the full-resolution image.
- **Videos and Live Photos** play by themselves, with playback controls.
- **Versions:** when a photo has several (RAW, JPEG, edit…), a strip of buttons lets you switch between them.
- **Bottom bar:** the photo's name, rating and favorite, plus Share, Edit, Scripts, Show in Finder and an
  **(i)** button that opens the info panel.
- **Right-click** gives the same menu as in the grid.

### Info

**In the viewer's info panel, or Get Info for one photo**, you see:
- name, date and time
- title and caption (from Apple Photos, read-only)
- camera and lens
- exposure: aperture, shutter, ISO, focal length
- size in pixels and on disk
- rating and favorite
- tags (click to edit them)
- albums
- the full file path

**Get Info with several photos selected** shows their common rating and the tags they share.

### Slideshow

- **Start** from the toolbar, the Actions menu, or right-click ▸ **Create ▸ Slideshow**.
  - With two or more photos selected, the slideshow plays those.
  - Otherwise it plays everything in the current view, starting from the selected photo.
- **How it plays:**
  - Fills the screen; photos cross-fade.
  - Each photo shows for 2, 3, 5 or 10 seconds (3 by default).
  - Videos play to the end before moving on.
  - After the last photo it starts over.
- **Keys:** **Space** pauses or resumes, **←** / **→** step, **Esc** ends.
- **Controls** appear when you move the mouse.
- **When it ends**, Loupe shows the last photo the slideshow reached.

---

## Organising

### Ratings, favorites and tags

| Action | How |
|---|---|
| Rate 1–5 stars | Press **1**–**5** (**0** clears) |
| Favorite | Press **F**, or the ♥ button |
| Edit tags | **⌘T**, or click the tags in Info |

**The tag editor**
- Type a tag and press Return to add it to every selected photo.
- Click ✕ on a tag to remove it from all of them.
- Tags only some of the photos have are shown dimmed.

**Finder tags stay in sync**
- Loupe puts your tags, favorites (`Favorite`) and ratings (`★4`) on the files as Finder tags.
- Tags you add or remove in Finder come back into Loupe; a `Favorite` tag added in Finder marks the photo as a
  favorite.
- Ratings go from Loupe to Finder only.

### Albums

Albums are folders, so a photo is always in exactly one album, or in none.

- **New Album…** (right-click in the sidebar) creates a folder. You can create albums inside albums. **Only in the cloud**
  makes it a [cloud album](#cloud-albums).
- **Add to ▸** (right-click a photo) or dragging onto an album **moves** the photo's files into that folder. Photos from a
  [connected folder](#connected-folders) are downloaded into it instead, and kept there; into a cloud album they are moved
  in the cloud.
- **Remove from Album** moves the photo to the top of the library.
- **Create ▸ New Album with Selection…** makes an album and moves the selected photos into it.
- **Rename…** renames the folder in Finder.
- **Delete Album…** moves the album's photos to the top of the library and removes the folder if nothing else
  is left in it. No photo is deleted.

### Smart albums

A smart album shows every photo that matches your conditions and updates by itself.

- **Create** with **File ▸ New Smart Album… (⌥⌘N)**. Edit or delete one by right-clicking it in the sidebar.
- **Match any or all** of your conditions. While you edit, Loupe shows how many photos match.

| Condition | Options |
|---|---|
| Album | is / is not *album* |
| Date | is before / is after *date*, or is in the last *N* days |
| Keyword | is / is not *tag* |
| Person | includes / does not include *a named person or pet* |
| Photo | is / is not Favorite, Edited, RAW, Video or Panorama |
| Rating | is at least / is / is at most *stars* |
| Camera, Lens | is / is not / contains / does not contain |
| Filename | contains / does not contain / is |

Deleting a smart album never deletes photos.

### Cloud albums

A cloud album keeps its originals only in the cloud, in its folder in the [upload folder](#cloud-upload), such as
`Iceland` there. This Mac keeps their previews, and the album works as any other.

- **Make one:** **New Album…** or **Create ▸ New Album with Selection…** with **Only in the cloud**, or right-click an album
  and choose **Keep Only in Cloud**. Both need [Free up space on this Mac](#free-up-space-on-this-mac), and are greyed out
  without it; the tooltip says what to change. The album's folder in the cloud is made when its first original goes there.
- **Keep Only in Cloud** on an album chooses its photos as Keep Only in Cloud on photos does: they leave once the backup has
  them, by the same rules (Keep favorites / Keep edited photos, the 7-day holding folder), with the same notices. It is greyed
  out when all its photos would stay anyway, and its tooltip says why.
- **Keep on This Mac** on an album makes it an ordinary album again: every original of it is downloaded and marked Keep on
  This Mac.
- **Photos you add** in Loupe (Add to, dragging, New Album with Selection) move into its folder and leave once the cloud
  has confirmed them. Photos you put in its folder in Finder stay until you choose Keep Only in Cloud for them.
- **Phone photos** (from a [connected folder](#connected-folders)) are moved in the cloud from the phone's folder into the
  album's folder: nothing is downloaded or uploaded, and no space is used twice. The photo leaves the phone's view and is
  then your own photo, only in the cloud, with its rating and tags. This needs the phone's folder and the upload folder to
  be in the same cloud; otherwise the album is greyed out in Add to, with the reason, and dropping says it. A photo your
  library has already (Keep on This Mac, Copy to Library) isn't moved: move the library's one. If Loupe is stopped in the
  middle, it finishes the record the next time it starts: each file is in the phone's folder or in the album, never lost.
- **On this Mac** the album is a folder with a hidden mark, `.loupe-cloud-album`, and the sidecars of its photos. Rename and
  Delete Album work as for any album, and its originals in the cloud follow.

### Hiding photos

- **Right-click ▸ Hide** removes a photo from every view except **Hidden**.
- **Unhide** brings it back.

### Locked albums

**Hidden** and **Recently Deleted** ask for Touch ID or your Mac password before showing anything.

- **How long:** one unlock opens both for 15 minutes.
- **Locking again:** they lock when the 15 minutes are up, when you lock the screen, when the Mac sleeps, or
  when you click the open padlock in the sidebar.
- **Note:** this hides the photos inside Loupe only. The files themselves are still ordinary files in Finder.

### Deleting and recovering

- **Delete:** **⌘⌫**, or right-click ▸ **Delete**. It asks first, then moves the photo to **Recently Deleted**.
- **Recover:** right-click a photo in **Recently Deleted** ▸ **Recover** puts it back in its original folder.
- **Delete Permanently:** in Recently Deleted, this sends the photo to the macOS Trash.
- **After 30 days**, photos in Recently Deleted go to the macOS Trash automatically. Loupe checks this each time
  it opens your library.

### Other photo actions (right-click)

- **Duplicate**: makes a copy next to the original, named "… copy".
- **Show in Library**, **Show in Album ▸** or **Show in Finder**. Finder shows an iPhone photo in its
  connected folder, or in your library if it is there too, and an original that is only in the cloud as the cloud's copy. This downloads nothing. Don't change or
  delete the file there: it may be the only copy.
- **Show in Nextcloud** (your cloud's name) shows the cloud's copy in Finder, also of a photo that is on this Mac: the
  backup's copy, or the phone's upload for a photo from the phone. This downloads nothing.
- **Download Original**, **Keep Only in Cloud** and **Keep on This Mac**: see [Originals in the cloud](#originals-in-the-cloud).
- **Rotate Left / Right**: also **⌘L** / **⌘R**. Videos and Live Photos can't be rotated.

---

## People and pets

Loupe finds faces, cats and dogs in your photos and groups them by who they are. Everything runs on your Mac;
no photo leaves it.

### Setting it up

In **Settings ▸ Faces**:

1. **Download** the recognition model (about 39 MB, once).
2. **Install ONNX Runtime with Homebrew**, which runs the model.

Loupe then scans your library in the background, and scans new and changed photos as they appear.
**Scan Now** starts a scan right away.

### Using People

**What you see**
- **People** in the sidebar shows one tile per person or pet who appears in at least two photos.
- Unnamed ones are numbered, e.g. "Person 1", "Cat 2".
- Click a tile to see that person's photos.

**Naming**
- Right-click a tile ▸ **Rename…**. Photos of them found later get the name too.
- Giving two people the same name merges them into one.
- **Remove Name** takes the name away again.

**Fixing mistakes**
- In someone's photos, right-click ▸ **Not *Name*** takes the face out of that person.
- **Change Person ▸** moves the face to someone else or to a **New Person…**.

**Other details**
- **Names from Apple Photos:** people you named in Apple Photos keep their names after an Apple Photos import.
- **Pets:** **Group pets (cats and dogs)** in Settings turns pet grouping on or off. It's on by default.
- **Where names are kept:** in the library's `.loupe` folder, so they survive rebuilding the index. They aren't
  written into the photo files.

---

## Duplicates

**Utilities ▸ Duplicates** lists photos that have byte-for-byte identical copies elsewhere in the library.
Loupe checks for them in the background.

### Each set of copies

- Each copy shows a thumbnail, its folder, name, size and date.
- Choose **Keep this one** on the copy you want to keep. Each of the other copies then shows one of two
  things:
  - **"Moves to the Trash"**: everything in it is identical to the kept copy.
  - **"Has its own files"**: it has something extra, such as an edit, so it stays.
- **Move Other Copies to Trash** asks first, checks the files again on disk, then sends the extra copies to
  the macOS Trash. You can put them back from the Trash in Finder.

### Many sets at once

- Tick sets, or **Select All**.
- **Keep ▸** chooses which copy to keep in each ticked set: *The Most Complete Copy*, *The Copy in an Album* or
  *The Copy in ▸ a folder*.
- Then move all the other copies to the Trash in one go.

The header shows how many sets there are and how much space you'd get back.

---

## Importing

### From a camera card

Insert a card: it appears under **Devices**. Pick it to open the import window.

**What the window shows**
- Thumbnails of everything on the card.
- Photos already in your library are dimmed and marked **On Mac**. Loupe also checks a
  `Photos Library.photoslibrary` inside your library folder, if there is one; it may ask for Full Disk Access
  for this.

**Importing**
- **Import All New** (Return) or **Import Selected**.
- **Destination:**
  - **Photos** (the default)
  - any existing album
  - **New Album…**, placed by default in a folder for the current year, e.g. `2026/Vacation`
  - Loupe remembers your choice for next time.
- Every file is checked after copying, so a bad card or cable can't leave a broken copy. A photo is imported
  whole or not at all.
- **Delete from card after import** (in the window, or **Settings ▸ Import**) deletes each photo from the card
  only after its copy is verified.
- Files keep their names.

**While and after importing**
- Importing keeps going if you move to another part of the app.
- When it ends, you get a summary, **Show in Library** or **Show Album**, and **Eject**.
- **Imports** in the sidebar lists everything you've imported, by day.

### From Apple Photos

In **Settings ▸ Import ▸ Apple Photos**:

1. **Choose the Photos library**: your system library is picked by default.
2. **Import…**: Loupe asks for confirmation and shows how much free space you have.

**Where photos go:** into `Photos/year/date` inside your library.

**What comes across:**
- originals, RAW files and edited versions
- favorites, hidden photos and keywords
- album names, which you can search for and use in smart albums
- titles and captions, shown in Info
- the people you named

**Running it again** copies only what's new or changed. Your Photos library is never modified.

**First run:** Loupe installs a helper tool, osxphotos, which needs Python 3.10 or later. If macOS blocks
access, Loupe explains how to give it Full Disk Access.

---

## Editing

### Edit in another app

- **Press E**, or right-click ▸ **Edit**, to open the photo in your default editor. The first time, Loupe asks
  which app to use.
- **Edit With ▸** changes the default editor (it doesn't open the photo). You can also set it in
  **Settings ▸ Editing**.
- **When you save an edit** next to the original, using an edit marker such as `-edited`, it shows up as the
  photo's newest version.

### LightCraft

When LightCraft is your editor, Loupe works with it directly:

- **Opening a photo:** **Edit** opens the photo straight in LightCraft's editor, without copying anything. For
  a RAW + JPEG photo, LightCraft gets the RAW. If LightCraft is running in a mode Loupe can't control, Loupe
  restarts it.
- **Sharing settings:** ratings, favorites and tags you change in Loupe are passed to LightCraft right away.
  If LightCraft later writes an old value back, Loupe puts yours back and notes it in the Activity Log.
- **Finding edited photos:** photos edited in LightCraft get a sliders badge, and the **Edited in LightCraft**
  filter shows them.

### Favorites folder

Loupe keeps a `Favorites` folder at the top of your library with a copy of every file of every favorite photo,
so you can open all of them in any editor at once.

- **Space:** the copies take no extra disk space until they're changed.
- **Two-way sync:**
  - Changes to the originals are copied into the folder.
  - Edits saved in the folder, including new files such as `IMG_1-edited.jpg`, are copied back next to the
    originals.
- **When a photo leaves:** unfavoriting, hiding or deleting removes its copies, but never a copy you've
  edited.

### Scripts

You can add your own actions to the **Scripts** menu (right-click a photo, or in the viewer).

1. Choose **Scripts ▸ Open Scripts Folder**. The folder is `~/Library/Application Support/Loupe/Scripts`.
2. Put an executable script there, or a `.shortcut` file named like a Shortcut you have installed.
3. It appears in the menu under its file name.

**What a script receives:**
- the selected photos' file paths as arguments
- the environment variables `LOUPE_PHOTO_IDS` and `LOUPE_VERSION_KINDS`

What it prints shows up in the Activity Log.

---

## Sharing

Right-click ▸ **Share**, or the Share button, offers three sizes:

| Option | What you get |
|---|---|
| **Original** | The file itself |
| **High Quality** | Full-size JPEG |
| **Small** | JPEG, 2048 px on the long side |

**Remove Location** strips GPS data before sharing. It's on by default; you can also change it in
**Settings ▸ Sharing**.

**How exports handle the photo:**
- JPEG exports work from RAW files too and apply Loupe's rotation.
- For originals, Loupe can remove location and apply rotation only on JPEG, PNG and TIFF files; the menu says
  when it can't.

Ratings and tags are not included in shared files.

### Cloud folders

Share can also copy the selected photos into a folder that a cloud's app uploads, such as Nextcloud or Proton Drive.
Any other folder works too.

- **Add one:** **Share ▸ Add Folder…**, or **Settings ▸ Sharing ▸ Cloud Folders**. It then appears in the Share menu.
  Adding a folder doesn't send anything yet.
- **Send:** **Share ▸** the folder **▸ Original**, **High Quality** or **Small**. The tick shows the size used last; the
  size you pick becomes the folder's size.
- **Each folder has its own settings**, in **Settings ▸ Sharing**: name, size (Original, High Quality or Small) and
  **Remove location**. The Share menu's Remove Location doesn't change them. A new folder starts with the settings
  you last chose.
- **Videos** are always sent as their original.
- **Nothing in the folder is replaced.** A photo that is already there is skipped; a different file with the same name
  stays, and the new one gets ` (2)`.
- Each copy is checked after copying, and the Activity Log says how many photos were copied. Uploading them is up to
  the folder's own app.
- **If the folder isn't there** (its app isn't running, or the drive is unplugged), Loupe says so and copies nothing.
- The folder can't be inside your library, or contain it.
- **Removing a folder** only takes it off Loupe's list. Add it again and its settings are back.

### Nextcloud links

Once your Nextcloud is connected, **Share ▸ Nextcloud Link** makes a link to the selected photos and copies it to the
clipboard.

| Link | Who can open it |
|---|---|
| **Public Link** | Anyone with the link |
| **Link with Password** | Anyone with the link and the password, until an end date if you set one |
| **Private Link** | Only people who sign in to that Nextcloud and can open the folder the copy is in |

- **Connect:** in **Settings ▸ Sharing ▸ Nextcloud**, enter the address and approve Loupe in your browser. Loupe gets a
  key of its own, kept in your Keychain. **Disconnect** revokes it.
- **Public and password links** share a new copy, uploaded to `Loupe Shares` on your Nextcloud. Several photos get a new
  folder and one link. People can view and download, not change anything.
- **Choose where shared copies go** with **Shared copies go to** in the same settings, for example a folder on another
  disk of your server. It must be inside your Nextcloud folder and outside the cloud upload's folder. If it isn't on the
  server, nothing is uploaded. Copies shared before stay where they are, and their links keep working.
- **Whole albums:** right-click one in the sidebar and choose **Nextcloud Link**. It shares all its photos, whatever the
  grid is filtered by, but never hidden ones. They go to a new folder such as `Trip 2026-12-15`. Photos you add to the
  album later aren't in the link. Not for Hidden, Recently Deleted, Duplicates, Imports, People, Unable to Upload or
  devices.
- **While it uploads** you can keep using Loupe, or click **Cancel** in the notice: then no link is made, and
  Loupe removes what it had already uploaded. It does the same whenever no link comes of an upload. If it can't be sure
  that a file is its own, can't reach the server, or the folder is one of your saved cloud folders, the copies stay and
  the notice names the folder. Loupe makes one link at a time.
- **Size:** pick **Original**, **High Quality** or **Small** for each link. Videos always go as their original.
- **Location is removed** from High Quality and Small, and from JPEG, PNG and TIFF originals. If such an original still
  names a place, it is shared as a High Quality JPEG instead. **Videos, and originals such as HEIC and RAW, keep their
  location**, so Loupe asks first.
- **Photos that aren't on this Mac** but are on the same Nextcloud, such as a connected phone folder or originals only in
  the cloud, are copied there by the server: nothing is downloaded or uploaded. That is for **Original**, and for videos in
  any size. The original is only read. If the server can't copy one, or it isn't the same file any more, Loupe downloads
  and uploads it, and the notice says so.
  - **Such a copy keeps its location.** Where Loupe would remove it, it asks once: **Remove Location** downloads those photos
    first, **Keep Location** lets the server copy them. Photos that are on this Mac never keep theirs because of this.
  - **Small** is made from the preview on this Mac if it is large enough, which it is for most photos. **High Quality** has the
    original's full size, so only photos of up to 2,560 pixels can do without the download. A picture made from a
    preview may lack the date and camera.
- **If photos fail**, Loupe tries each up to three times when the connection or the server has trouble, then asks whether
  to share the rest.
- **Private links:** set **Private links go to** in the same settings to a folder that others can open in Nextcloud. The
  link then works like the others, for selected photos and whole albums, with the same sizes. **Everyone with access to
  that folder can see all photos you put there, with or without the link**.
  **Remove location** is on until you turn it off; it is only for private links.
- **Without that folder**, a private link needs a saved cloud folder inside your Nextcloud folder, and is for selected
  photos only. They are copied there with that folder's settings, and the link is ready once the Nextcloud app has
  uploaded them; Loupe waits up to 2 minutes for each. Several photos give one link per line, and these links aren't
  listed.
- **Your server's rules apply:** links may be turned off, or need a password or an end date.
- **Remove or copy a link:** **Share ▸ Nextcloud Link ▸ Shared Links** lists your 15 newest links,
  each with **Copy Link** and **Stop Sharing**. **All Links…** opens the full list in **Settings ▸ Sharing**. The copy
  stays on your Nextcloud. Links keep working after Disconnect.
- **Stop Sharing and Delete Copy…** also deletes the copies Loupe uploaded for that link; your library isn't touched. Loupe
  keeps a copy that was changed or replaced, one that is shared in another way, and a folder with other files in it, and
  says so. It deletes nothing in the cloud upload's folder or your saved cloud folders. Links made with an earlier version
  only have Stop Sharing.
- **Delete Copy…** is what private links have instead: there is no share to stop, so people lose access because the copy is
  deleted. The same rules apply. While copies remain, the link stays in the list.
- Loupe doesn't keep link passwords. The Activity Log never shows links or passwords.

---

## Cloud upload

Loupe can copy your library into a folder that a sync app uploads, such as iCloud Drive, Nextcloud, Dropbox or a NAS.
It is a copy, not a sync: nothing comes back from the cloud, and your originals stay on this Mac unless
you turn on [Free up space](#free-up-space-on-this-mac).

- **Turn it on:** in **Settings ▸ Cloud**, choose the folder. Each library has its own setting.
- **What it copies:** every photo, with its sidecar, into the same album folders. Each copy is checked after
  copying.
- **Saves space:** Loupe copies up to 1 GB or 200 files at a time, waits until the cloud confirms them, then makes its
  copies online-only. If the cloud refuses that for a file, Loupe tries again later. So the library can be larger than the free space on this Mac. A NAS or plain folder can't confirm
  or free anything, so everything is copied in full.
- **Upload speed:** 5 MB/s unless you choose another limit, or none, in **Settings ▸ Cloud**. The sync app does the
  uploading, so Loupe spaces out its copies to stay near the limit on average. A large video can briefly go faster; Loupe
  then waits for as long as its size calls for. Sharing isn't limited.
- **Never replaces other files:** if the folder has another file with the same name, the photo is uploaded next to it
  as `IMG_1 (2).jpg`, with its sidecar. A file that is already there and is the same isn't uploaded again.
- **Follows moves:** a photo you move or rename, in Loupe or in Finder, or a folder you rename, is moved in the upload
  folder too, with its sidecar, instead of being uploaded again. Only if it is the same file, and only Loupe's own copy.
  The cloud confirms it again at its new place. A folder that the move left empty is removed.
- **When it runs:** after start-up, after changes, or with **Upload Now**.
- **Asks the cloud little:** listing a folder in a sync app's folder can make the app ask its server, so a backup looks
  only at the folders of photos that are new, changed, waiting for the cloud or being moved. A backup with nothing new
  lists no folder. What it knows about photos that are backed up comes from its own record.
- **Checks the whole backup** every 3 days, or **Daily** or **Weekly** as chosen in **Settings ▸ Cloud** (for all
  libraries); **Check Now** does it with the next backup, and the first backup to a newly chosen folder is one. It lists
  every folder Loupe uploads to and removes temp files that an interrupted backup left there for more than a day, and
  compares each backed-up copy with Loupe's record of it, without reading it. A copy that was deleted in the cloud is
  uploaded again; one that someone replaced with another size gets the photo next to it as `IMG_1 (2).jpg`; one changed
  otherwise is no longer Loupe's, so Loupe never replaces it or makes it online-only. If the original is only in the
  cloud, Loupe only says so in Cloud Activity. Between checks such changes go unnoticed, and a leftover temp file
  stays until the next check. Free up space doesn't depend on it: it checks each cloud copy itself, right before it
  moves an original.
- **Pauses** when less than 10 GB would stay free, or when nothing is confirmed for 10 minutes (longer for large
  videos), for example because the sync app is closed. **Settings ▸ Cloud** and the bottom of the sidebar say why. Loupe tries again after
  15 minutes, also when the folder isn't available, and continues where it stopped. **Upload Now** does so at once.
- **Files the cloud can't upload:** sometimes a sync app gives up on a single file and never tries it again, while
  others go through. When the cloud reports an upload error for a copy for 10 minutes without a break, or doesn't
  confirm it for far longer than its size needs (three times 10 minutes plus what it needs at 250 KB/s) while it
  confirms other files, Loupe sends it again: it removes its own copy and copies the photo again under the same name,
  which the cloud takes as a new file. Only Loupe's own copy, unconfirmed and as Loupe left it, of a photo that hasn't
  changed; never a confirmed copy or anyone else's file. Only once the cloud has confirmed something since the copy was
  made: when it is offline or closed, the upload pauses as before. Each file is sent again up to 3 times, also across
  restarts. The bottom of the sidebar then says "Nextcloud can't upload 3 files · sending again". After the last try the
  file is listed under **Unable to Upload** with the cloud's reason, and the backup no longer waits for it; **Retry
  Upload** gives it its 3 tries again.
- **Notifications:** when files are given up on (click it for Unable to Upload), and once a pass when files first get
  stuck while Loupe is in the background (click it for Cloud Activity). macOS asks for permission the first time.
- **Waiting for the next try:** the bottom of the sidebar and **Settings ▸ Cloud** say when it comes, such as
  "Nextcloud isn't confirming · trying again at 14:35", next to a ring that fills up as the time passes. Click the ring,
  or **Try Now** in Settings, to try at once. When the Mac has no network connection, they say **Offline** instead
  (not for low disk space). When the connection comes back, Loupe tries again after a few seconds instead of waiting
  out the 15 minutes. Going offline starts nothing. A Wi-Fi network without internet still counts as a connection.
- **Keeps the Mac awake** while it uploads, if it is plugged in; the display may still sleep. It also stays awake between
  tries when nothing is confirmed or the folder isn't available, for up to 2 hours without progress, but not when disk
  space is low. After that the Mac may sleep, and Loupe tries again when it wakes. Closing the lid or choosing **Sleep**
  still puts the Mac to sleep, and the upload waits until it wakes.
- **Another upload folder** gets the whole library; the old one stays as it is.
- **Failures:** failed photos are listed under **Utilities ▸ Unable to Upload**, with **Retry Upload**.
- **No photo is deleted from the upload folder.** Photos you delete in Loupe stay there, and so do copies that earlier
  versions of Loupe left behind after moves. **Turn Off** leaves what's already uploaded. It can't be turned off or
  changed while originals are only in the folder.

### Originals in the cloud

Loupe can show a photo whose original is only in the upload folder. It removes originals from this Mac only if you turn on
[Free up space on this Mac](#free-up-space-on-this-mac).

- **The photo stays in the library** with a preview (2,560 pixels), its rating, tags and albums. You can rate, tag,
  rotate, move and delete it as usual. If the file comes back, it is an ordinary photo again.
- **Opening it** shows the preview at once and downloads the original in the background. Loupe checks that it is the same
  file, never replaces another file with it, and makes the cloud's copy online-only again. A thin white bar over the photo
  shows the download, here and in the grid; it only moves to and fro if the cloud doesn't say how far it is.
- **Editing, sharing, sending to folders, scripts and Duplicate** download the original first;
  [Nextcloud links](#nextcloud-links) often needn't. Making the photo a favorite
  downloads it in the background, while **Keep favorites on this Mac** is on. Dragging it to another app works once it is
  downloaded.
- **If the cloud can't be reached,** the preview stays and the viewer says so. If it lost or changed one file of a photo,
  such as the RAW, the others are still downloaded.
- **Keep on This Mac** (right-click) marks photos whose originals must always be here. The mark is saved in the sidecar.
  **Download Original** is greyed out when the original is here already.
- **Settings ▸ Cloud** says how many photos could be kept only in the cloud, while Remove older photos automatically is on.
  Favorites and edited photos (unless you turn that off), marked ones, ones in Recently Deleted, ones taken or added in the last 30 days (you choose) and ones the cloud
  hasn't confirmed always stay. **Download All Originals** brings everything back.
- **A phone photo moved into a [cloud album](#cloud-albums)** has no SHA-256 until it is downloaded once: its download is
  checked by its size, as a connected folder's is.
- **Moving such a photo** in Loupe, or renaming its folder, moves its original in the upload folder too. If that can't be
  done, it stays where it is, and Loupe still finds it there.
- **Deleting such a photo permanently** leaves its original in the cloud.
- The list of these photos is in `.loupe/cloud`. Don't delete that folder. Rename folders in Loupe, not in Finder, while
  originals in them are only in the cloud.

### Free up space on this Mac

**Settings ▸ Cloud ▸ Free up space on this Mac** removes originals once the cloud safely has them. It is off until you turn it
on, for each library. The cloud then holds the only copy, so Loupe asks you to confirm that the cloud's disk is backed up.
Below it, while it is on, each library has:

- **Remove older photos automatically** (off): photos older than **Keep on this Mac for** (30 days, you choose) go by
  themselves. While it is off, only photos you choose with **Keep Only in Cloud** leave, and the time setting is greyed out.
- **Keep favorites on this Mac** and **Keep edited photos on this Mac** (both on): favorites, and photos with LightCraft edits
  or an edited version such as `IMG_1-edited.jpg`, always stay. Turn one off and such photos go like any other, by Keep Only
  in Cloud and by the automatic rule, all their files together; the sidecar stays. A photo that is both stays if either
  setting is on. Turned on again, Loupe brings those originals back. While Free up space is off, both count as on.
  A favorite that leaves takes its copy in the [Favorites folder](#favorites-folder) along, and the copy comes back with
  the original; a copy that differs from the cloud's stays, and is never copied to where the original was.

- **What stays:** favorites and edited photos (as set above), photos marked Keep on This Mac, photos in Recently Deleted,
  photos taken or added in the chosen time, and photos from connected folders. A downloaded original stays for 30 days. If
  anything about a photo isn't known, it stays. A photo with another app's sidecar per file (`IMG_1.CR2.xmp`) always stays.
- **What is checked:** the cloud confirmed the upload, its copy is unchanged, and the file here has the same content as when it
  was backed up. A copy Loupe only found in the cloud is read through once, up to 1 GB an hour.
- **7 days in a holding folder:** removed originals go to `.loupe/cloud/removed` in your library. Opening the photo or
  **Download Original** puts them back from there without a download. After 7 days Loupe checks the cloud again and deletes
  them, or puts them back if anything is wrong. Space is freed only then, also when it is low. Only time while this Mac is on
  counts.
- **Utilities ▸ Leaving Soon** lists the photos that wait, and **Put Back** (right-click) returns the chosen ones.
- **Put All Back** in Settings returns everything that waits. It also works by hand: `README.txt` in the folder says how.
- **Keep Only in Cloud** (right-click) does the same for the photos you choose, however new they are, and takes back Keep on
  This Mac for them. It is greyed out when none of the chosen photos could go, and its tooltip says what to change in
  Settings ▸ Cloud, such as turning on Free up space on this Mac or turning off Keep favorites on this Mac. A connected
  folder's copy can always go. For a mixed choice, the notice says how many stay and why (favorites, edited, another app's
  sidecar, in Recently Deleted), and that the rest leave once the backup has finished, or after the one running now. If
  none can go after all, a dialog says why. The photos stay chosen, also after a restart, until they have left: one that
  is open, or isn't confirmed yet, is tried again after each backup (at least hourly). A check mark shows that a photo is only in the cloud.
- **When it runs:** after each finished backup, at most 200 photos or 5 GB an hour. Photos that are open, or that you sent to
  another app since Loupe started, stay for now.
- **It turns itself off** if a check finds something wrong, and Settings says why. While it is off, nothing is removed or
  deleted.
- **Not available** for a NAS or plain folder, which can't confirm uploads.
- **What Loupe can't see:** if the cloud damages a copy but keeps its size and date, Loupe notices only when it downloads it.

### Connected folders

Loupe can show the photos your phone uploads to a cloud folder, without storing them on this Mac.

- **Connect one:** **Settings ▸ Cloud ▸ Connect Folder…**. Give it a name, such as iPhone. It gets its own item in the
  sidebar, under **Utilities**. **Show in Library** also puts its photos among your own, by the date they were taken. A folder that overlaps your
  library or another folder Loupe uses is refused.
- **Loupe changes nothing in the folder**, except that it moves photos out of it into a [cloud album](#cloud-albums) when you
  ask. Ratings, favorites, tags and rotation are kept in `.loupe/connected` in your library, so don't delete that folder. **Remove** only disconnects the folder. Its settings and ratings come back when you
  connect it again.
- **Its icon:** an iPhone, iPad, camera, Mac, folder or cloud, guessed from the folder's name (a folder named iPad gets the
  iPad, one named GoPro or Canon the camera, one named Phone the iPhone, anything else the folder). To choose another,
  right-click the folder in the sidebar and choose **Icon**, or pick it in **Settings ▸ Cloud**; **Automatic** goes back to
  the guess.
- **Its folder's icon** in the corner marks these photos, in the place of the cloud.
- **Previews** come from the cloud for the photos on screen, and stay on this Mac (up to 2 GB). If the cloud downloads whole
  originals for them, Loupe stops asking for that kind of file there; **Settings ▸ Cloud** says so.
- **Opening a photo** shows the preview and downloads a copy of the original. Loupe keeps up to 5 GB of copies and removes
  those not used for longest. Sharing, editing and scripts use this copy, never the file in the folder. Only a
  [Nextcloud link](#nextcloud-links) may have the server copy that file.
- **Keep on This Mac** (right-click) downloads the original and saves it in your library, in `Photos/iPhone` (the folder's
  name), with its rating and tags. It is then an ordinary photo of yours, and stays if the phone's photo is deleted in the
  cloud. The backup doesn't copy it again while the phone's folder has the same file: that is its copy in the cloud, and
  the cloud mark says so. Only its ratings and tags are backed up. If the phone's file is deleted or changed, the next
  backup copies the photo. To undo this, delete it from the library; the phone's photo stays.
- **Keep Only in Cloud** removes the copy Loupe downloaded for viewing at once; the file in the folder stays.
- **Add to ▸ an album** (or dragging onto it) does the same as Keep on This Mac, into that album. Into a
  [cloud album](#cloud-albums) the photo is moved in the cloud instead.
- **Copy to Library** (right-click) adds photos to the top of your library with their rating, tags and favorite mark. The
  photo is then shown once. Moving, duplicating and deleting aren't available until then.
- **Edits stay in the copy on this Mac.** Use **Copy to Library** to keep them. If an app saves its result as a new file,
  save it in your library yourself: Loupe doesn't show new files next to the copy.
- **Shown once** only if Loupe knows the content is the same, which it does after downloading the photo. Until then the same
  photo can appear twice.
- **New photos** appear by themselves, at the latest after 15 minutes. If the folder isn't available, or most of its photos
  seem to be gone, Loupe keeps showing what it knew, for a day in the second case.
- **Never included:** cloud upload, Duplicates, and the Favorites folder. **People** looks only at photos that have a
  preview already.

### Cloud Activity

A window that shows, line by line, what the cloud work is doing, as a terminal would. Open it with **Show Cloud
Activity…** in **Settings ▸ Cloud**, by right-clicking the upload status at the bottom of the sidebar, or from the
**Window** menu.

- **Each line:** time, kind (UPLOAD, CONFIRM, DOWNLOAD, REMOVE, PUT BACK, MOVE, ALBUM, RETRY, NETWORK) and what happened, such
  as `14:35:02  UPLOAD    Copied Trip/IMG_1.jpg (2.4 MB)`. Errors are red, warnings orange, success green.
- **What it shows:** each backup pass's start and end with counts; each full check's start and end, with the folders
  listed, the copies compared, what was missing or changed, and when the next one is due; each file copied, found there already, confirmed by
  the cloud or made online-only; waits for the cloud, pauses and why; files that couldn't be uploaded; copies the cloud can't upload, with its reason,
  each time one is sent again, and when Loupe gives up on one; when the next try
  comes, Try Now and Upload Now, going offline and coming back; each original downloaded or not, moved to the holding
  folder, deleted after its 7 days or put back; each Free up space run, with why photos stayed, counted; copies moved in
  the cloud to follow the library; phone photos moved into a cloud album, and moves that a stop cut off; an album made a
  cloud album or kept on this Mac again. The first refusal to make a copy online-only in a pass is shown; the others are
  counted at its end.
- **Paths** are relative to the library or the upload folder. Nothing in a file is ever shown.
- **Follows the newest line** until you scroll up; **Jump to Latest** goes back. **Pause** holds the view still while
  lines keep coming. The toolbar also has a filter, a choice of kind, **Clear**, **Copy All**, **Save…** (plain text) and
  **Show Log File**.
- **Kept:** the latest 5,000 lines while Loupe runs. They are also written to `~/Library/Logs/Loupe/cloud.log`; at 5 MB
  it becomes `cloud.1.log`, and the one before goes. If the file or its folder is deleted (by a cleaning app, say), it
  is made again with the next lines. Clear empties the window, not the file.
- The [Activity Log](#activity-log) keeps its short summaries.

---

## Settings

| Tab | Options |
|---|---|
| **General** | Library folder · edit markers · excluded folders (**Apply** rescans) |
| **Import** | Apple Photos import · delete from card after import |
| **Faces** | Recognition model · ONNX Runtime · Scan Now · group pets |
| **Cloud** | Upload folder · Upload Now · Turn Off · Show Cloud Activity… · upload speed · check the whole backup (Daily, Every 3 days, Weekly) · Check Now · days originals stay · Free up space on this Mac · Put All Back · Download All Originals · connected folders (name, Show in Library) |
| **Sidebar** | Show or hide each sidebar item, connected folder, and the Media Types, Albums and Tags sections |
| **Editing** | Default editor |
| **Sharing** | Remove location when sharing · cloud folders (name, size, remove location) · Nextcloud (connect, folders for shared copies and private links, links) |
| **Updates** | Check automatically · Check Now |

**Updates** come from GitHub through Sparkle, and work in the installed app in Applications.

---

## Keyboard shortcuts

| Key | In the grid | In the viewer |
|---|---|---|
| **1**–**5**, **0** | Rate (0 clears) | Rate |
| **F** | Favorite | Favorite |
| **E** | Edit in default editor | Edit in default editor |
| **Space** | Open viewer | Close viewer |
| **Esc** | — | Close viewer |
| **← → ↑ ↓** | Move selection (Shift extends) | ← / → previous / next photo |
| **⌘+** / **⌘−** | Bigger / smaller tiles | Zoom in / out |
| **⌘A** | Select all | — |
| **⌘⌫** | Delete | Delete and show the next photo |
| **⌘L** / **⌘R** | Rotate left / right | Rotate left / right |
| **⌘T** | Edit tags | Edit tags |
| **⌘[** | Back | Back (closes viewer) |
| **⌥⌘N** | New smart album | New smart album |
| **⌥⌘L** | Activity Log | Activity Log |

**In a slideshow:** **Space** pause or resume · **←** / **→** step · **Esc** end.

---

## Not available yet

These appear in menus but are greyed out, or aren't there at all:

**Greyed out in the right-click menu**
- Copy Edits and Paste Edits
- Revert to Original
- Reprocess RAW
- Use RAW as Original
- Turn On Live Photo
- Add to Shared Album

**Not in the app yet**
- Grouping the grid by year, month or day (only Imports is grouped by day).
- Browsing albums that came from Apple Photos as albums: you can search for them and use them in smart albums.
- Renaming individual photos.
- Searching by what's in a photo, or by titles and captions.
