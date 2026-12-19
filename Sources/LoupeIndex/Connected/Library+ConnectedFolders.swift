import CryptoKit
import Foundation
import GRDB
import LoupeCore
import LoupeXMP

/// Connected cloud folders: following what is in them, and what the user does with their photos. See
/// docs/superpowers/specs/2026-12-15-connected-cloud-folders-design.md.
extension Library {
    /// Posted when a connected folder was added, removed or changed, or its state did (`connectedFolderState`).
    public static let connectedFoldersDidChange = Notification.Name("LoupeLibraryConnectedFoldersDidChange")

    /// How long most of a folder's photos must seem gone before Loupe believes it.
    static let doubtTime: TimeInterval = 24 * 3600
    private static let photosPerWrite = 1000

    // MARK: - Folders

    public nonisolated var connectedFolders: [ConnectedFolder] { connected.connected() }

    /// The starting point for a folder that wasn't connected before: as the last one was set.
    public nonisolated var showsNextConnectedFolderInLibrary: Bool { connected.folders.all().last?.showsInLibrary ?? true }

    public func connectedFolderState(_ id: String) -> ConnectedFolderState { connectedStates[id] ?? .notListedYet }

    /// Connects a folder; list it next (`scanConnectedFolder`). One that was connected before comes back with its name and
    /// settings, and its photos with their ratings. `others`: more folders it may not overlap, with what to call them.
    public func connect(
        _ url: URL, others: [(folder: URL, name: String)] = [], provider: any CloudProvider = SystemCloudProvider()
    ) throws -> ConnectedFolder {
        var isFolder: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isFolder), isFolder.boolValue
        else { throw ConnectedFolderError.notFound }
        let path = CloudUploader.recordedPath(of: url)
        let all = connected.folders.all()
        let taken = [(location.rootURL, "the library")] + others.map { ($0.folder, $0.name) }
            + all.filter(\.isConnected).map { ($0.url, "the connected folder “\($0.name)”") }
        for (folder, name) in taken where Self.overlap(path, CloudUploader.recordedPath(of: folder)) {
            throw ConnectedFolderError.overlaps(name)
        }
        var folder = all.first { $0.path == path } ?? ConnectedFolder(
            id: UUID().uuidString, path: path, name: url.lastPathComponent,
            showsInLibrary: showsNextConnectedFolderInLibrary, isCloud: false)
        folder.isConnected = true
        folder.isCloud = provider.tracksUploads(url)
        folder.doubtedSince = nil
        folder.costlyKinds = []  // tried again
        try save(folder)
        return folder
    }

    public static func overlap(_ a: String, _ b: String) -> Bool {
        let a = a.lowercased().split(separator: "/"), b = b.lowercased().split(separator: "/")
        return a.starts(with: b) || b.starts(with: a)
    }

    /// An empty name changes nothing.
    public func setConnectedFolder(_ id: String, name: String? = nil, showsInLibrary: Bool? = nil) throws {
        guard var folder = connected.folders.entry(id) else { throw ConnectedFolderError.notFound }
        if let name = name?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty { folder.name = name }
        if let showsInLibrary { folder.showsInLibrary = showsInLibrary }
        try save(folder)
    }

    /// nil: the icon is guessed from the name again.
    public func setConnectedFolderIcon(_ id: String, _ icon: ConnectedFolder.Icon?) throws {
        guard var folder = connected.folders.entry(id) else { throw ConnectedFolderError.notFound }
        folder.icon = icon
        try save(folder)
    }

    /// Its photos leave Loupe. The folder stays as it is, and so do the settings and ratings, for when it comes back.
    public func disconnect(_ id: String) async throws {
        let result: Result<Void, any Error> = await serialized {
            guard var folder = connected.folders.entry(id) else { return .success(()) }
            folder.isConnected = false
            connectedStates[id] = nil
            return Result { try save(folder) }
        }
        try result.get()
    }

    func save(_ folder: ConnectedFolder) throws {
        try connected.folders.save([folder])
        try connected.updateIndex()
        NotificationCenter.default.post(name: Library.connectedFoldersDidChange, object: self)
    }

    func access(to folder: ConnectedFolder, _ provider: any CloudProvider) -> ConnectedFolderAccess {
        ConnectedFolderAccess(folder: folder, provider: provider)
    }

    // MARK: - Following a folder

    /// Lists the folder without opening a file, and updates its photos. If it is being listed already, it is listed once
    /// more after that, and this returns at once. Listing and comparing happen outside the serial section, and photos are
    /// written in parts, so edits come through meanwhile.
    ///
    /// What can't be listed stays as it was. If nothing is listed any more, or more than half of the photos are missing
    /// (and at least 20), the photos stay until it has been so for `doubtTime`: a cloud that is signed out or still
    /// starting can look like that.
    public func scanConnectedFolder(
        _ id: String, provider: any CloudProvider = SystemCloudProvider(), now: Date = Date()
    ) async {
        guard connectedScans.insert(id).inserted else {
            connectedRescans.insert(id)
            return
        }
        repeat {
            connectedRescans.remove(id)
            await scanOnce(id, provider: provider, now: now)
        } while connectedRescans.contains(id) && !Task.isCancelled
        connectedScans.remove(id)
    }

    private func scanOnce(_ id: String, provider: any CloudProvider, now: Date) async {
        guard let folder = connected.folders.entry(id), folder.isConnected else { return }
        let access = access(to: folder, provider)
        let originals = ConnectedStore.originals(id)
        let grouper = PhotoGrouper(editMarkers: settings.editMarkers)
        guard let listing = await Self.list(access, base: Self.url(originals, in: location.rootURL)) else {
            setState(.unavailable, of: id)
            return
        }
        do {
            let plan = try await Self.plan(listing, originals: originals, folder: id, grouper: grouper, index: index)
            var gone = plan.gone
            let isDoubtful = !gone.isEmpty && (listing.count == 0 || (gone.count >= 20 && gone.count * 2 > plan.known))
            var doubtedSince: Double?
            if isDoubtful {
                let since = folder.doubtedSince ?? now.timeIntervalSince1970
                if now.timeIntervalSince1970 - since < Self.doubtTime { (doubtedSince, gone) = (since, []) }
            }
            if doubtedSince != folder.doubtedSince, var changed = connected.folders.entry(id) {
                changed.doubtedSince = doubtedSince
                try connected.folders.save([changed])
            }
            for start in stride(from: 0, to: plan.changed.count, by: Self.photosPerWrite) {
                let part = plan.changed[start..<min(start + Self.photosPerWrite, plan.changed.count)]
                try await write(Array(part), of: id, added: plan.known == 0 ? nil : now, now: now)
                await Task.yield()
            }
            if !gone.isEmpty { try await remove(gone) }
            setState(doubtedSince != nil ? .doubted : listing.unreadable.isEmpty ? .available : .unavailable, of: id)
            if !plan.changed.isEmpty || !gone.isEmpty { await findConnectedInLibrary() }
        } catch {
            log("Could not update the connected folder \(folder.name): \(error.localizedDescription)")
        }
    }

    private func setState(_ state: ConnectedFolderState, of id: String) {
        guard connectedStates[id] != state else { return }
        connectedStates[id] = state
        NotificationCenter.default.post(name: Library.connectedFoldersDidChange, object: self)
    }

    @concurrent private static func list(_ access: ConnectedFolderAccess, base: URL) async -> ConnectedFolderAccess.Listing? {
        access.list(base: base)
    }

    private struct ScanPlan: Sendable {
        struct Photo: Sendable {
            /// The photo's folder in the index.
            var folder: String
            var group: PhotoGroup
            var existing: Int64?
        }
        var changed: [Photo] = []
        var gone: [Int64] = []
        var known = 0
    }

    @concurrent private static func plan(
        _ listing: ConnectedFolderAccess.Listing, originals: String, folder id: String, grouper: PhotoGrouper, index: LibraryIndex
    ) async throws -> ScanPlan {
        // What the index has, with the files as they were: name, size and time.
        var known = try await index.dbPool.read { db in
            var known: [String: (id: Int64, folder: String, files: Set<String>)] = [:]
            let rows = try Row.fetchCursor(db, sql: """
                SELECT p.id, p.folderPath, p.stemKey, v.path, v.size, v.modified FROM photo p JOIN version v ON v.photoId = p.id
                WHERE p.connectedFolder = ?
                """, arguments: [id])
            while let row = try rows.next() {
                let folder: String = row["folderPath"], stem: String = row["stemKey"]
                known[folder + "/" + stem, default: (row["id"], folder, [])].files
                    .insert(fingerprint(row["path"], size: row["size"], modified: row["modified"]))
            }
            return known
        }
        var plan = ScanPlan()
        plan.known = known.count
        for (path, files) in listing.files {
            let folder = (path.isEmpty ? originals : originals + "/" + path).precomposedStringWithCanonicalMapping
            let prefix = path.isEmpty ? originals + "/" : originals + "/" + path + "/"
            for group in grouper.group(files, sidecars: [], in: files[0].url.deletingLastPathComponent()) {
                let old = known.removeValue(forKey: folder + "/" + group.stemKey)
                let now = Set(group.versions.map {
                    fingerprint(
                        prefix + $0.file.url.lastPathComponent, size: $0.file.size, modified: $0.file.modified.timeIntervalSince1970)
                })
                if old?.files != now { plan.changed.append(.init(folder: folder, group: group, existing: old?.id)) }
            }
        }
        let unknown = listing.unreadable.map { (originals + "/" + $0).precomposedStringWithCanonicalMapping }
        plan.gone = known.values.filter { photo in
            !unknown.contains { photo.folder == $0 || photo.folder.hasPrefix($0 + "/") }
        }.map(\.id)
        // The newest first: they show up while the rest is still being written.
        plan.changed.sort { $0.group.stemKey > $1.group.stemKey }
        return plan
    }

    private static func fingerprint(_ path: String, size: Int64, modified: Double) -> String {
        "\(path)|\(size)|\(Int64((modified * 1000).rounded()))"
    }

    /// Adds or updates photos. `added`: when they were noticed; nil for the first ones, which count from their own date.
    private func write(_ photos: [ScanPlan.Photo], of id: String, added: Date?, now: Date) async throws {
        let result: Result<Void, any Error> = await serialized {
            guard let folder = connected.folders.entry(id), folder.isConnected else { return .success(()) }
            let records = connected.photos(of: id)
            let rows = photos.map { record($0, in: folder, records.entry(connectedKey($0.folder, $0.group.stemKey, of: id)), now) }
            do {
                try await index.dbPool.write { db in
                    for row in rows {
                        try Self.store(row, added: added, db)
                    }
                }
                return .success(())
            } catch { return .failure(error) }
        }
        try result.get()
    }

    /// A photo's name in `photos.json`: its path in the folder without extension.
    func connectedKey(_ folderPath: String, _ stemKey: String, of id: String) -> String {
        let inside = folderPath.dropFirst(ConnectedStore.originals(id).count + 1)
        return inside.isEmpty ? stemKey : inside + "/" + stemKey
    }

    /// `hashes`: the SHA-256s known, by `version.path`.
    private typealias Rows = (photo: PhotoRecord, versions: [VersionRecord], hashes: [String: String], metadata: PhotoMetadata)

    private func record(_ planned: ScanPlan.Photo, in folder: ConnectedFolder, _ known: ConnectedPhoto?, _ now: Date) -> Rows {
        let group = planned.group, display = group.displayVersion
        let metadata = known?.metadata.value ?? PhotoMetadata()
        let turn = Orientation.turn(metadata.orientation)
        var hashes: [String: String] = [:]
        let versions = group.versions.map { version in
            let url = version.file.url
            let path = LoupeIndex.Scanner.relative(url, root: location.rootURL)
            let learned = known?.files.first { $0.name == url.lastPathComponent }
            let isCurrent = learned?.isAbout(version.file) == true
            if let learned, isCurrent { hashes[path] = learned.sha256 }
            // The copy of a file that was replaced since goes, unless an editor changed it.
            if let learned, !isCurrent, Self.isUntouched(url, size: learned.size, modified: learned.modified) {
                try? FileManager.default.removeItem(at: url)
            }
            let isMotion = version.kind == .video || version.kind == .live
            let swaps = !isMotion && turn?.swapsDimensions == true
            let (width, height) = isCurrent ? (learned?.pixelWidth, learned?.pixelHeight) : (nil, nil)
            return VersionRecord(
                photoId: planned.existing ?? 0, path: path, kind: version.kind, size: version.file.size, modified: version.file.modified,
                pixelWidth: swaps ? height : width, pixelHeight: swaps ? width : height,
                duration: isCurrent ? learned?.duration : nil, isDisplay: version == display,
                isCloudOnly: learned == nil || FileHash.stamp(url) == nil)
        }
        let isKnown = !hashes.isEmpty
        let taken = (isKnown ? known?.captureDate : nil).map(Date.init(timeIntervalSince1970:))
            ?? captureDate(fromName: group.stem, now: now) ?? display.file.modified
        let photo = PhotoRecord(
            id: planned.existing, locationId: ConnectedFolder.locationID(folder.id), folderPath: planned.folder, stem: group.stem,
            stemKey: group.stemKey, captureDate: taken, addedDate: taken, rating: metadata.rating, isFavorite: metadata.isFavorite,
            isHidden: metadata.isHidden, cameraModel: isKnown ? known?.cameraModel : nil, lensModel: isKnown ? known?.lensModel : nil,
            hasRaw: group.versions.contains { $0.kind == .raw },
            hasVideo: group.versions.contains { $0.kind == .video || $0.kind == .live },
            orientationOverride: turn?.exif, rotation: turn?.exif,
            lastEditedAt: LoupeIndex.Scanner.lastEditedAt(group, sidecarModified: nil, hasLightCraftEdits: false),
            keepLocal: metadata.keepsLocal, cloudID: versions.contains(where: \.isCloudOnly) ? ConnectedFolder.locationID(folder.id) : nil,
            cloudPreview: Self.previewName(of: display.file, in: folder.id), connectedFolder: folder.id)
        return (photo, versions, hashes, metadata)
    }

    /// As Loupe left it, so it can be downloaded again.
    static func isUntouched(_ copy: URL, size: Int64, modified: Double) -> Bool {
        guard let stamp = FileHash.stamp(copy) else { return false }
        return stamp.size == size && abs(stamp.modified - modified) < 0.001
    }

    /// A changed file gets another name, and so a new preview. Relative to `.loupe`.
    private static func previewName(of file: MediaFile, in id: String) -> String {
        let what = fingerprint(file.url.path, size: file.size, modified: file.modified.timeIntervalSince1970)
        return "connected/\(id)/previews/\(FileHash.hex(SHA256.hash(data: Data(what.utf8))).prefix(32)).heic"
    }

    private static func store(_ row: Rows, added: Date?, _ db: Database) throws {
        var photo = row.photo
        if let id = photo.id {
            guard let old = try Double.fetchOne(db, sql: "SELECT addedDate FROM photo WHERE id = ?", arguments: [id]) else { return }
            photo.addedDate = Date(timeIntervalSince1970: old)
            try photo.update(db)
            for table in ["version", "photo_tag", "photo_album"] {
                try db.execute(sql: "DELETE FROM \(table) WHERE photoId = ?", arguments: [id])
            }
        } else {
            if let added { photo.addedDate = added }
            try photo.insert(db)
        }
        for var version in row.versions {
            version.photoId = photo.id!
            // One that moved between photos may still be listed under another.
            try db.execute(sql: "DELETE FROM version WHERE path = ?", arguments: [version.path])
            try version.insert(db)
            if let sha = row.hashes[version.path] {
                try db.execute(sql: "UPDATE version SET sha256 = ? WHERE id = ?", arguments: [sha, version.id])
            }
        }
        try storeNames(row.metadata, of: photo.id!, db)
    }

    private static func storeNames(_ metadata: PhotoMetadata, of id: Int64, _ db: Database) throws {
        for name in metadata.tags {
            try db.execute(sql: "INSERT OR IGNORE INTO photo_tag(photoId, name) VALUES (?, ?)", arguments: [id, name])
        }
        for name in metadata.albums {
            try db.execute(sql: "INSERT OR IGNORE INTO photo_album(photoId, name) VALUES (?, ?)", arguments: [id, name])
        }
    }

    private func remove(_ ids: [Int64]) async throws {
        let result: Result<Void, any Error> = await serialized {
            do {
                try await index.dbPool.write {
                    try $0.execute(
                        sql: "DELETE FROM photo WHERE connectedFolder IS NOT NULL AND id IN (SELECT value FROM json_each(?))",
                        arguments: [LibraryIndex.jsonList(ids)])
                }
                return .success(())
            } catch { return .failure(error) }
        }
        try result.get()
    }

    // MARK: - Ratings and the like

    /// `apply` for photos in connected folders: to the library's own records, never next to the files.
    func applyToConnected(_ changes: [MetadataChange], _ ids: [Int64]) -> [Int64: any Error] {
        var errors: [Int64: any Error] = [:]
        let photos = ids.compactMap { try? index.photo(id: $0) }.compactMap(\.self)
        for (folder, photos) in Dictionary(grouping: photos, by: { $0.connectedFolder ?? "" }) {
            let records = connected.photos(of: folder)
            let changed = photos.map { photo -> (photo: PhotoRecord, entry: ConnectedPhoto) in
                let key = connectedKey(photo.folderPath, photo.stemKey, of: folder)
                var entry = records.entry(key) ?? ConnectedPhoto(key: key)
                entry.metadata = .init(SidecarIO.applying(changes, to: entry.metadata.value))
                return (photo, entry)
            }
            do {
                try records.save(
                    changed.map(\.entry).filter { !$0.isEmpty }, removing: changed.map(\.entry).filter(\.isEmpty).map(\.key))
                try index.dbPool.write { db in
                    for (photo, entry) in changed { try Self.store(entry.metadata.value, of: photo, db) }
                }
            } catch {
                for photo in photos { errors[photo.id!] = error }
            }
        }
        return errors
    }

    private static func store(_ metadata: PhotoMetadata, of photo: PhotoRecord, _ db: Database) throws {
        let turn = Orientation.turn(metadata.orientation)
        try db.execute(
            sql: """
                UPDATE photo SET rating = ?, isFavorite = ?, isHidden = ?, keepLocal = ?, orientationOverride = ?, rotation = ?
                WHERE id = ?
                """,
            arguments: [metadata.rating, metadata.isFavorite, metadata.isHidden, metadata.keepsLocal, turn?.exif, turn?.exif, photo.id])
        if (turn?.swapsDimensions ?? false) != (Orientation.turn(photo.rotation)?.swapsDimensions ?? false) {
            try db.execute(
                sql: """
                    UPDATE version SET pixelWidth = pixelHeight, pixelHeight = pixelWidth \
                    WHERE photoId = ? AND kind NOT IN ('video', 'live')
                    """, arguments: [photo.id])
        }
        for table in ["photo_tag", "photo_album"] {
            try db.execute(sql: "DELETE FROM \(table) WHERE photoId = ?", arguments: [photo.id])
        }
        try storeNames(metadata, of: photo.id!, db)
    }

    /// Every operation on files starts with this: in a connected folder there are none.
    func refuseConnected(_ photo: PhotoRecord?) throws {
        if let photo, photo.connectedFolder != nil { throw ConnectedFolderError.notPossible(photo.stem) }
    }
}
