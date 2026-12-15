# Share to a Cloud Folder Implementation Plan

> **For agentic workers:** implement task by task, test first. **Never commit**: the owner approves every commit.

**Goal:** Share ▸ sends the selected photos to a saved cloud folder, with settings kept per folder.

**Architecture:** `CloudFolders` (settings in `PreferenceStore`) and `CloudFolderSender` (export, then verified copy that
never overwrites) live in LoupeFeatures/Share. `ShareAction` adds the menu items; AppModel provides the folder panel
and library root; Settings ▸ Sharing edits the list.

**Tech Stack:** Swift 6, SwiftUI/AppKit, Swift Testing. Tests: `scripts/test.sh` (plain `swift test` doesn't build here).

**Spec:** docs/superpowers/specs/2026-12-15-share-to-cloud-folder-design.md

## Global Constraints

- Never change the library; never overwrite or delete anything in a cloud folder except Loupe's own temp file.
- Never create a missing cloud folder. Say "copied", never "uploaded".
- Tests never touch the real defaults, `~/Library/CloudStorage` or `~/Pictures`. Don't launch the app.
- The working tree has unrelated uncommitted work; keep it. No new dependencies.

## Review Focus

1. Two selected photos with the same file name from different albums: both arrive (Task 2).
2. Sending the same photos twice: no `(2)` copies (Task 2).
3. A video sent to a folder set to High Quality or Small: its original is sent (Task 2).
4. A folder whose app is not running: an error naming it, nothing created (Task 2).
5. HEIC/RAW/video with Remove Location on: the menu title says "location kept", as Share's Original does (Task 3).

### Task 1: Folder settings

**Files:** Create `Sources/LoupeFeatures/Share/CloudFolders.swift`; test `Tests/LoupeFeaturesTests/CloudFoldersTests.swift`

**Produces:**
```swift
public struct CloudFolder: Codable, Equatable, Identifiable, Sendable {
    public enum Size: String, Codable, CaseIterable, Sendable { case original, hq, small }  // = the exporters' ids
    public var path: String          // id
    public var name: String
    public var size: Size
    public var removeLocation: Bool
    public var id: String { path }
}
public enum CloudFolders {
    public static func all(in: any PreferenceStore) -> [CloudFolder]                  // in the order added
    @discardableResult public static func add(_ url: URL, in: any PreferenceStore) -> CloudFolder
    public static func update(_ folder: CloudFolder, in: any PreferenceStore)
    public static func remove(_ folder: CloudFolder, in: any PreferenceStore)
    static func defaultName(for url: URL) -> String
}
```
Stored as JSON under `share.cloudFolders`: the listed folders, the removed ones (for re-adding), and the last chosen
size and removeLocation.

- [ ] Tests, then code:
  - first ever folder: `.original`, `removeLocation == true`
  - after `update` sets `.small`/`false`, a newly added folder starts with `.small`/`false`; renaming alone doesn't
    change those defaults
  - remove, then add the same path: name, size and removeLocation are back
  - adding a listed folder again returns it unchanged, no second entry
  - a fresh read from the same store gives the same list
  - `defaultName`: `…/CloudStorage/Nextcloud-host-User/Photos` → `Nextcloud ▸ Photos`;
    `…/CloudStorage/ProtonDrive-a@b.c-folder/Family` → `Proton Drive ▸ Family`; GoogleDrive → `Google Drive`;
    `…/Mobile Documents/com~apple~CloudDocs/X` → `iCloud Drive ▸ X`; the provider's top folder → the provider alone;
    nested → last component; any other path → the folder's name

### Task 2: Sending

**Files:** Create `Sources/LoupeFeatures/Share/CloudFolderSender.swift`; test `Tests/LoupeFeaturesTests/CloudFolderSenderTests.swift`

**Consumes:** `CloudFolder`; `ShareExporter.export(_:kind:rotation:removeLocation:into:)`; `FileHash.sha256(of:uncached:)`

**Produces:**
```swift
public struct CloudSendReport: Equatable, Sendable { var copied = 0, skipped = 0, failed = 0; var firstFailure: String? }
public enum CloudFolderError: LocalizedError { case unavailable(CloudFolder), overlapsLibrary(URL), copyMismatch(String) }
struct CloudFolderSender: Sendable {
    let exporters: [any ShareExporter]
    let outputDirectory: URL
    @concurrent func send(_ files: [(url: URL, kind: VersionKind, rotation: Int?)], to: CloudFolder, libraryRoot: URL?) async throws -> CloudSendReport
    static func checkOverlap(_ folder: URL, libraryRoot: URL) throws   // real paths, as CloudUploader.checkDestination
}
```
Per file: export; compare with the target name, then `stem (2).ext`, `(3)`…: a same-size, same-SHA-256 file means skipped
(check size first, since hashing an online-only file downloads it); otherwise the first free name. Copy to
`.loupe-upload-<UUID>` in the folder, verify uncached, `moveItem` (which fails rather than overwrites; on a clash try the
next name). Remove the temp and the exported file afterwards. An exporter that can't export the kind falls back to Original.

- [ ] Tests, then code: the copy matches; source unchanged; no temp files left; Review Focus 1–4; a clash keeps the
  existing bytes and adds `IMG_1 (2).jpg`; one unreadable file among three gives copied 2, failed 1 and its name in
  `firstFailure`; a folder inside, equal to or containing the library throws `.overlapsLibrary` (also via a symlink);
  `removeLocation` is the folder's, not the global Share setting

### Task 3: Share menu and AppModel

**Files:** Modify `Sources/LoupeCore/Extensions/PhotoAction.swift` (ActionContext), `Share/ShareAction.swift`,
`Sources/LoupeUI/AppModel.swift` (ActionContext section); the three test contexts; test in `ShareTests.swift`

**Produces** on `ActionContext`: `var libraryRoot: URL? { get }` and `func addCloudFolder() async`.

- [ ] Tests, then code:
  - children after the sizes: one per folder (id `share.cloud.<path>`, title = name, plus the "location kept" note),
    then `Add Folder…` (id `share.cloud.add`), then Remove Location, which applies to the sizes only. Use a separator
    if menu entries already support one; don't add support for it
  - performing a folder item copies and logs `12 photos copied to Nextcloud ▸ Photos` (count of files; "1 photo"),
    adding `, 3 already there` when some were skipped; failures also `present` an error with the count and first reason
  - Add Folder… only calls `addCloudFolder()`
- [ ] `AppModel.addCloudFolder()`: an NSOpenPanel like SettingsView.chooseUploadFolder (starts in
  `~/Library/CloudStorage` if it exists, prompt "Add"), `checkOverlap`, then `CloudFolders.add`; errors via `present`

### Task 4: Settings and docs

**Files:** Modify `Sources/LoupeUI/SettingsView.swift` (sharingSection), `docs/FEATURES.md`

- [ ] A "Cloud Folders" section in the Sharing tab: per folder a name field, size picker, Remove location toggle and
  Remove button, with the path as help; then Add Folder…. A folder added from the Share menu shows up while Settings is
  open. Caption: "Photos are copied here; the folder's own app uploads them. Removing a folder only removes it from Loupe."
- [ ] FEATURES.md: Sharing section and Settings table. Also correct the "Picking up where you left off" section: filters
  and sort are remembered now, search is not.
- [ ] `scripts/test.sh` passes in full; `scripts/bundle.sh debug` builds (don't open the app)
