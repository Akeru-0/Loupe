import Foundation
import GRDB
import LoupeCore
import LoupeMedia
import LoupeXMP

/// Previews and originals of photos in connected folders. Both are kept in `.loupe/connected`, within limits.
extension Library {
    /// Bytes of originals and of previews kept on this Mac.
    public static let connectedCacheLimit: Int64 = 5_000_000_000
    public static let connectedPreviewLimit: Int64 = 2_000_000_000

    // MARK: - Previews

    /// Makes the preview of a photo that has none, from the picture the cloud gives without downloading the original. If it
    /// was downloaded all the same, files of that kind in that folder get no more previews.
    public nonisolated func connectedPreview(
        of id: Int64, source: any CloudPreviewSource = QuickLookPreviewSource(), provider: any CloudProvider = SystemCloudProvider(),
        timeout: Duration = .seconds(60)
    ) async -> PreviewRepair {
        guard let photo = try? index.photo(id: id), let name = photo.cloudPreview,
            let folder = photo.connectedFolder.flatMap(connected.folders.entry), folder.isConnected,
            let display = try? index.versions(ofPhoto: id).first(where: \.isDisplay), display.isCloudOnly
        else { return .notNeeded }
        let kind = (display.path as NSString).pathExtension.lowercased()
        let preview = CloudRecords.previewURL(name, root: location.rootURL)
        guard !folder.costlyKinds.contains(kind), !CloudPreview.isReadable(preview) else { return .notNeeded }
        let (picture, wasDownloaded) = await ConnectedFolderAccess(folder: folder, provider: provider).picture(
            of: Self.pathInFolder(display.path, folder.id), expected: Self.file(display, in: location.rootURL), source: source,
            timeout: timeout)
        if wasDownloaded { await stopPreviews(of: kind, in: folder) }
        guard let picture, (try? Self.leaveOutOfBackups(preview.deletingLastPathComponent())) != nil,
            (try? CloudPreview.write(picture, to: preview)) != nil
        else { return wasDownloaded ? .repairedByDownloading : .failed }
        NotificationCenter.default.post(name: Library.cloudStateDidChange, object: self, userInfo: ["photoID": id])
        return wasDownloaded ? .repairedByDownloading : .repaired
    }

    private func stopPreviews(of kind: String, in folder: ConnectedFolder) {
        guard var current = connected.folders.entry(folder.id), !current.costlyKinds.contains(kind) else { return }
        current.costlyKinds.append(kind)
        try? connected.folders.save([current])
        log("\(folder.name): the cloud downloads .\(kind) files to make their previews, so Loupe doesn't ask for more of them")
    }

    static func pathInFolder(_ path: String, _ id: String) -> String {
        String(path.dropFirst(ConnectedStore.originals(id).count + 1))
    }

    private static func file(_ version: VersionRecord, in root: URL) -> MediaFile {
        MediaFile(url: version.url(in: root), size: version.size, modified: version.modified, created: version.modified)
    }

    /// They can be had again from the cloud, so Time Machine needn't keep them.
    private static func leaveOutOfBackups(_ folder: URL) throws {
        guard !FileManager.default.fileExists(atPath: folder.path) else { return }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var folder = folder, values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? folder.setResourceValues(values)
    }

    // MARK: - Originals

    /// `downloadOriginals` for a photo in a connected folder: its files are copied into the cache, and what they say
    /// (date, camera, size, SHA-256) is kept.
    nonisolated func downloadConnected(
        _ photo: PhotoRecord, provider: any CloudProvider, progress: @escaping @Sendable (Double?) -> Void
    ) async throws {
        guard let folder = photo.connectedFolder.flatMap(connected.folders.entry), folder.isConnected
        else { throw CloudOriginalError.unavailable }
        let root = location.rootURL
        let wanted = try index.versions(ofPhoto: photo.id!).filter(\.isCloudOnly)
        guard !wanted.isEmpty else { return }
        if let free = provider.freeSpace(at: root), free - 2 * wanted.reduce(0, { $0 + $1.size }) < Self.downloadReserve {
            throw CloudOriginalError.noSpace
        }
        let downloads = ConnectedStore.directory(in: root).appendingPathComponent("downloads", isDirectory: true)
        try Self.leaveOutOfBackups(downloads)
        let access = ConnectedFolderAccess(folder: folder, provider: provider)
        let bytes = LockedBytes(sizes: wanted.map(\.size))
        var fetched: [FetchedConnected] = []
        defer { for one in fetched { try? FileManager.default.removeItem(at: one.temp) } }
        progress(nil)
        for version in wanted {
            try Task.checkCancellation()
            let name = (version.path as NSString).lastPathComponent
            let temp = downloads.appendingPathComponent(UUID().uuidString + "." + (name as NSString).pathExtension)
            fetched.append(FetchedConnected(version: version, temp: temp))
            do {
                try await access.download(
                    Self.pathInFolder(version.path, folder.id), expected: Self.file(version, in: root), to: temp
                ) { fraction in progress(bytes.update { $0.report(fraction) }) }
            } catch let error as CloudOriginalError {
                throw error
            } catch {
                if error is CancellationError { throw error }
                log("Could not download \(name): \(error.localizedDescription)")
                let isFull = (error as? POSIXError)?.code == .ENOSPC || (error as? CocoaError)?.code == .fileWriteOutOfSpace
                throw isFull ? CloudOriginalError.noSpace : .unavailable
            }
            fetched[fetched.count - 1].sha256 = try FileHash.sha256(of: temp, uncached: true)
            fetched[fetched.count - 1].info = await MediaInfoReader.read(temp, kind: version.kind, rotation: nil)
            // The same date as in the folder: how Loupe knows later that nobody changed the copy.
            try FileManager.default.setAttributes([.modificationDate: version.modified], ofItemAtPath: temp.path)
            progress(bytes.update { $0.fileDone() })
        }
        try await placeConnected(fetched, of: photo, in: folder.id)
        await findConnectedInLibrary()
    }

    private struct FetchedConnected: Sendable {
        var version: VersionRecord
        var temp: URL
        var sha256 = ""
        var info = MediaInfo()
    }

    private func placeConnected(_ fetched: [FetchedConnected], of photo: PhotoRecord, in folder: String) async throws {
        let root = location.rootURL
        let result: Result<Void, any Error> = await serialized {
            do {
                // The photo may be gone, or another file, since the download began.
                guard let photo = try index.photo(id: photo.id!), photo.connectedFolder == folder else { throw CloudOriginalError.unavailable }
                let versions = try index.versions(ofPhoto: photo.id!)
                let records = connected.photos(of: folder)
                let key = connectedKey(photo.folderPath, photo.stemKey, of: folder)
                var entry = records.entry(key) ?? ConnectedPhoto(key: key)
                for one in fetched {
                    guard versions.contains(where: { $0.path == one.version.path && $0.size == one.version.size && $0.modified == one.version.modified })
                    else { throw CloudOriginalError.unavailable }
                    let target = one.version.url(in: root)
                    try Self.leaveOutOfBackups(root.appendingPathComponent(ConnectedStore.originals(folder), isDirectory: true))
                    try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
                    if Self.isUntouched(target, size: one.version.size, modified: one.version.modified.timeIntervalSince1970) {
                        try FileManager.default.removeItem(at: target)  // left from before
                    } else if FileManager.default.fileExists(atPath: target.path) {
                        try setAside(target)
                    }
                    try Self.moveWithoutReplacing(one.temp, to: target)
                    entry.files.removeAll { $0.name == target.lastPathComponent }
                    entry.files.append(.init(
                        name: target.lastPathComponent, size: one.version.size, modified: one.version.modified.timeIntervalSince1970,
                        sha256: one.sha256, pixelWidth: one.info.pixelWidth, pixelHeight: one.info.pixelHeight, duration: one.info.duration))
                }
                // What the shown file says counts first.
                let infos = fetched.sorted { $0.version.isDisplay && !$1.version.isDisplay }.map(\.info)
                entry.captureDate = infos.compactMap(\.captureDate).first?.timeIntervalSince1970 ?? entry.captureDate
                entry.cameraModel = infos.compactMap(\.cameraModel).first ?? entry.cameraModel
                entry.lensModel = infos.compactMap(\.lensModel).first ?? entry.lensModel
                try records.save([entry])
                try storeArrival(fetched, entry, of: photo, stillMissing: versions.contains { version in
                    version.isCloudOnly && !fetched.contains { $0.version.path == version.path }
                })
                return .success(())
            } catch { return .failure(error) }
        }
        try result.get()
    }

    private func storeArrival(_ fetched: [FetchedConnected], _ entry: ConnectedPhoto, of photo: PhotoRecord, stillMissing: Bool) throws {
        let swaps = Orientation.turn(photo.rotation)?.swapsDimensions == true
        try index.dbPool.write { db in
            for one in fetched {
                let turns = swaps && one.version.kind != .video && one.version.kind != .live
                try db.execute(
                    sql: """
                        UPDATE version SET isCloudOnly = 0, sha256 = ?, pixelWidth = ?, pixelHeight = ?, duration = ? WHERE path = ?
                        """,
                    arguments: [one.sha256, turns ? one.info.pixelHeight : one.info.pixelWidth,
                                turns ? one.info.pixelWidth : one.info.pixelHeight, one.info.duration, one.version.path])
            }
            try db.execute(
                sql: """
                    UPDATE photo SET captureDate = IFNULL(?, captureDate), cameraModel = ?, lensModel = ?,
                    cloudID = CASE WHEN ? THEN cloudID END WHERE id = ?
                    """,
                arguments: [entry.captureDate, entry.cameraModel, entry.lensModel, stillMissing, photo.id])
        }
    }

    /// A file Loupe didn't leave like this, probably an editor's work, gets a free name next to it.
    private func setAside(_ file: URL) throws {
        let name = file.deletingPathExtension().lastPathComponent
        for n in 1...100 {
            let target = file.deletingLastPathComponent().appendingPathComponent("\(name) (edited \(n)).\(file.pathExtension)")
            do { return try Self.moveWithoutReplacing(file, to: target) } catch CloudOriginalError.nameTaken { continue }
        }
        throw CloudOriginalError.nameTaken(file.lastPathComponent)
    }

    // MARK: - Limits

    /// Notes that these photos' originals are being used, for `trimConnectedCache`.
    public nonisolated func touchConnected(_ ids: [Int64]) {
        for id in (try? index.connected(among: ids)) ?? [] {
            for version in (try? index.versions(ofPhoto: id)) ?? [] where !version.isCloudOnly {
                let times = [timespec(tv_sec: time(nil), tv_nsec: 0), timespec(tv_sec: 0, tv_nsec: Int(UTIME_OMIT))]
                utimensat(AT_FDCWD, version.url(in: location.rootURL).path, times, 0)
            }
        }
    }

    /// Removes the copies of originals that weren't used for longest, until `limit` is kept, and old previews. Never a photo
    /// in `inUse`, and never a file that isn't as it was downloaded.
    public func trimConnectedCache(
        inUse: Set<Int64>, limit: Int64 = Library.connectedCacheLimit, previewLimit: Int64 = Library.connectedPreviewLimit
    ) async {
        await serializedReporting {
            do {
                try trimOriginals(inUse: inUse, limit: limit)
                for folder in connected.folders.all() {
                    try trimPreviews(of: folder.id, limit: previewLimit)
                }
            } catch { log("Could not tidy up the copies from connected folders: \(error.localizedDescription)") }
            return ((), false)
        }
    }

    private func trimOriginals(inUse: Set<Int64>, limit: Int64) throws {
        let root = location.rootURL
        let versions = try index.dbPool.read {
            try VersionRecord.fetchAll($0, sql: """
                SELECT v.* FROM version v JOIN photo p ON p.id = v.photoId WHERE p.connectedFolder IS NOT NULL
                AND v.isCloudOnly = 0
                """)
        }
        var used: [(id: Int64, files: [VersionRecord], lastUse: Double)] = Dictionary(grouping: versions, by: \.photoId).map { id, files in
            (id, files, files.compactMap { Self.lastUse($0.url(in: root)) }.max() ?? 0)
        }
        used.sort { $0.lastUse < $1.lastUse }
        var total = versions.reduce(0) { $0 + $1.size }
        for (id, files, _) in used where total > limit && !inUse.contains(id) {
            if try removeCopies(files, of: id) { total -= files.reduce(0) { $0 + $1.size } }
        }
    }

    /// False, with nothing removed, if a file isn't as it was downloaded.
    private func removeCopies(_ files: [VersionRecord], of id: Int64) throws -> Bool {
        let root = location.rootURL
        guard files.allSatisfy({
            Self.isUntouched($0.url(in: root), size: $0.size, modified: $0.modified.timeIntervalSince1970)
        }) else { return false }
        // The index first: a crash leaves a copy too many, which the next download replaces.
        try index.dbPool.write { db in
            try db.execute(sql: "UPDATE version SET isCloudOnly = 1 WHERE photoId = ?", arguments: [id])
            try db.execute(
                sql: "UPDATE photo SET cloudID = locationId WHERE id = ? AND connectedFolder IS NOT NULL", arguments: [id])
        }
        for file in files { try? FileManager.default.removeItem(at: file.url(in: root)) }
        return true
    }

    /// Keep Only in Cloud, for photos in connected folders: removes their copies now. Returns how many photos' copies went;
    /// the others are in `inUse` or were changed.
    public func removeConnectedCopies(of ids: [Int64], inUse: Set<Int64>) async -> Int {
        await serializedReporting {
            var removed = 0
            for id in (try? index.connected(among: ids)) ?? [] where !inUse.contains(id) {
                guard let files = try? index.versions(ofPhoto: id).filter({ !$0.isCloudOnly }), !files.isEmpty else { continue }
                if (try? removeCopies(files, of: id)) == true { removed += 1 }
            }
            return (removed, removed > 0)
        }
    }

    private static func lastUse(_ file: URL) -> Double? {
        var st = stat()
        return stat(file.path, &st) == 0 ? Double(st.st_atimespec.tv_sec) : nil
    }

    /// The ones made first go first.
    private func trimPreviews(of id: String, limit: Int64) throws {
        let folder = CloudRecords.previewURL("connected/\(id)/previews", root: location.rootURL)
        guard let files = try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) else { return }
        var made = files.compactMap { url in FileHash.stamp(url).map { (url: url, size: $0.size, made: $0.modified) } }
        var total = made.reduce(0) { $0 + $1.size }
        guard total > limit else { return }
        made.sort { $0.made < $1.made }
        for file in made where total > limit {
            try FileManager.default.removeItem(at: file.url)
            total -= file.size
        }
    }

    // MARK: - Also in the library

    /// Marks the photos the library has too, so they are shown once: each file has the size and the SHA-256 of a file there,
    /// or of an original that is only in the cloud. Files in the library are read only if a size matches.
    func findConnectedInLibrary() async {
        let root = location.rootURL
        do {
            let candidates = try await index.dbPool.read { db in
                try Row.fetchAll(db, sql: """
                    SELECT DISTINCT l.path FROM version c JOIN photo cp ON cp.id = c.photoId AND cp.connectedFolder IS NOT NULL
                    JOIN version l ON l.size = c.size JOIN photo p ON p.id = l.photoId AND p.connectedFolder IS NULL
                    WHERE c.sha256 IS NOT NULL AND l.isCloudOnly = 0 AND \(Self.isKept)
                    """).map { $0["path"] as String }
            }
            let hashes = try await Self.hashes(of: candidates, root: root, index: index)
            let originals = try index.cloudOnlyHashes()
            let changed = try await index.dbPool.write { db in
                let rows = try Row.fetchAll(db, sql: """
                    SELECT p.id, p.isInLibrary, v.size, v.sha256 FROM photo p JOIN version v ON v.photoId = p.id
                    WHERE p.connectedFolder IS NOT NULL AND (p.isInLibrary = 1 OR v.sha256 IS NOT NULL)
                    """)
                var changed = false
                for (id, files) in Dictionary(grouping: rows, by: { $0["id"] as Int64 }) {
                    let count = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM version WHERE photoId = ?", arguments: [id])
                    let isInLibrary = files.count == count && files.allSatisfy { file in
                        guard let sha = file["sha256"] as String? else { return false }
                        return hashes.contains(sha) || originals[file["size"]]?.contains(sha) == true
                    }
                    guard isInLibrary != files[0]["isInLibrary"] as Bool else { continue }
                    try db.execute(sql: "UPDATE photo SET isInLibrary = ? WHERE id = ?", arguments: [isInLibrary, id])
                    changed = true
                }
                return changed
            }
            if changed { NotificationCenter.default.post(name: Library.didChange, object: self) }
        } catch {
            if !(error is CancellationError) { log("Could not compare connected folders with the library: \(error.localizedDescription)") }
        }
    }

    /// Not in Recently Deleted.
    static var isKept: String {
        let name = LibrarySettings.recentlyDeletedFolderName
        return "p.folderPath != '\(name)' AND p.folderPath NOT LIKE '\(name)/%'"
    }

    @concurrent private static func hashes(of paths: [String], root: URL, index: LibraryIndex) async throws -> Set<String> {
        var hashes: Set<String> = []
        for path in paths {
            try Task.checkCancellation()
            if let sha = try index.cachedSHA256(of: url(path, in: root), hasher: { try FileHash.sha256(of: $0) }) { hashes.insert(sha) }
        }
        return hashes
    }

    // MARK: - Copy to Library

    public struct ConnectedCopies: Sendable {
        public var copied = 0
        /// The library has them already.
        public var skipped = 0
        public var errors: [Int64: any Error] = [:]
    }

    /// Copies photos from connected folders into the top of the library, with their rating, tags and the rest. Their
    /// originals must be here (`downloadOriginals`). Nothing is replaced: a photo whose name is taken gets a number.
    /// `keeping`: for Keep on This Mac, into `keptFolder` (or `album`), and marked so.
    public nonisolated func copyToLibrary(_ ids: [Int64], keeping: Bool = false, into album: String? = nil) async -> ConnectedCopies {
        var result = ConnectedCopies()
        for id in ids {
            do {
                guard let photo = try index.photo(id: id), let connectedID = photo.connectedFolder else { continue }
                if try await index.dbPool.read({ try Bool.fetchOne($0, sql: "SELECT isInLibrary FROM photo WHERE id = ?", arguments: [id]) }) == true {
                    result.skipped += 1
                    continue
                }
                let versions = try index.versions(ofPhoto: id)
                guard versions.allSatisfy({ !$0.isCloudOnly }) else { throw CloudOriginalError.notOnThisMac(photo.stem) }
                let copies = try Self.stageCopies(of: versions, root: location.rootURL)
                defer { for copy in copies { try? FileManager.default.removeItem(at: copy.temp) } }
                try await addingFiles {
                    let folder = if let album { album } else { keeping ? await self.keptFolder(of: connectedID) : "" }
                    try await self.placeCopies(copies, of: photo, in: folder, keeping: keeping)
                    return ((), [folder])
                }
                result.copied += 1
            } catch { result.errors[id] = error }
        }
        await findConnectedInLibrary()
        return result
    }

    /// "Photos/iPhone": where Keep on This Mac puts a connected folder's photos.
    public func keptFolder(of id: String) -> String {
        var name = (connected.folders.entry(id)?.name ?? "Phone").replacingOccurrences(of: "/", with: ":")
        if name.hasPrefix(".") { name = "_" + name.dropFirst() }  // hidden folders aren't scanned
        return LibrarySettings.photosFolderName + "/" + name
    }

    /// The library's own file with the same content as a connected photo's, if it is on this Mac.
    func libraryCopy(of version: VersionRecord) async -> URL? {
        let root = location.rootURL
        guard let sha = try? await index.dbPool.read({
            try String.fetchOne($0, sql: "SELECT sha256 FROM version WHERE path = ?", arguments: [version.path])
        }), let paths = try? await index.dbPool.read({ db in
            try String.fetchAll(db, sql: """
                SELECT v.path FROM version v JOIN photo p ON p.id = v.photoId
                WHERE v.size = ? AND v.isCloudOnly = 0 AND p.connectedFolder IS NULL AND \(Self.isKept)
                """, arguments: [version.size])
        }) else { return nil }
        for path in paths where (try? await Self.hashes(of: [path], root: root, index: index))?.contains(sha) == true {
            return Self.url(path, in: root)
        }
        return nil
    }

    private typealias StagedCopy = (temp: URL, name: String, kind: VersionKind)

    /// Copies next to the cache, compared with the source, so a half-copied file never shows up in the library.
    private static func stageCopies(of versions: [VersionRecord], root: URL) throws -> [StagedCopy] {
        let folder = ConnectedStore.directory(in: root).appendingPathComponent("downloads", isDirectory: true)
        try leaveOutOfBackups(folder)
        var copies: [StagedCopy] = []
        do {
            for version in versions {
                let source = version.url(in: root), temp = folder.appendingPathComponent(UUID().uuidString)
                copies.append((temp, source.lastPathComponent, version.kind))
                try SystemCloudProvider.copyContent(of: source, to: temp)
                guard try FileHash.sha256(of: temp, uncached: true) == FileHash.sha256(of: source) else { throw CocoaError(.fileWriteUnknown) }
                let modified = FileHash.stamp(source)?.modified ?? version.modified.timeIntervalSince1970
                try FileManager.default.setAttributes(
                    [.modificationDate: Date(timeIntervalSince1970: modified)], ofItemAtPath: temp.path)
            }
        } catch {
            for copy in copies { try? FileManager.default.removeItem(at: copy.temp) }
            throw error
        }
        return copies
    }

    private func placeCopies(_ copies: [StagedCopy], of photo: PhotoRecord, in folder: String, keeping: Bool) throws {
        let root = location.rootURL, destination = Self.url(folder, in: root)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        let n = try FileOperations.freeStemSuffix(
            for: copies.map(\.name) + [photo.stem + ".xmp"], stem: photo.stem, in: destination, editMarkers: settings.editMarkers,
            reserved: cloud.names(inFolder: folder))
        var metadata = connected.photos(of: photo.connectedFolder ?? "").entry(
            connectedKey(photo.folderPath, photo.stemKey, of: photo.connectedFolder ?? ""))?.metadata.value ?? PhotoMetadata()
        if keeping { metadata.keepsLocal = true }
        var placed: [URL] = []
        do {
            for copy in copies {
                let target = destination.appendingPathComponent(try FileOperations.suffixedName(copy.name, stem: photo.stem, suffix: n))
                try Self.moveWithoutReplacing(copy.temp, to: target)
                placed.append(target)
            }
            let files = placed.map { MediaFile(url: $0, size: 0, modified: .distantPast, created: .distantPast) }
            if let group = PhotoGrouper(editMarkers: settings.editMarkers).group(files, sidecars: [], in: destination).first {
                try SidecarIO.writeNew(metadata, for: group)
            }
        } catch {
            for url in placed { try? FileManager.default.removeItem(at: url) }  // this copy's own files, just made
            throw error
        }
    }
}
