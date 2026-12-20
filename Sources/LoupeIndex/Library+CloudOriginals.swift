import Foundation
import GRDB
import LoupeCore
import LoupeMedia
import LoupeXMP

/// Originals that are only in the cloud. Nothing here removes an original from the library: see `OriginalRemoval`.
extension Library {
    /// Posted when where originals are, or a preview, changed without any photo changing. userInfo `photoID` (Int64): only
    /// of that photo.
    public static let cloudStateDidChange = Notification.Name("LoupeLibraryCloudStateDidChange")

    /// Kept free on the library's volume, beyond what a download needs.
    static let downloadReserve: Int64 = 1_000_000_000
    private static let evictionTries = 3

    // MARK: - Recording

    /// Writes down a photo whose files the cloud has: its preview, and all that is needed to show it without them and to
    /// get them back. The files stay; once they are gone, the next scan finds the photo here. `folder` is the upload
    /// folder's real path.
    @discardableResult
    func recordOriginals(of id: Int64, inFolder folder: String) async throws -> CloudOriginal {
        let (entry, _) = try await makeEntry(of: id, inFolder: folder)
        try cloud.save([entry])
        return entry
    }

    /// The entry for a photo that is all here, its files read through, and its preview. Not recorded yet.
    @concurrent nonisolated func makeEntry(of id: Int64, inFolder folder: String) async throws -> (CloudOriginal, [HashedFile]) {
        let root = location.rootURL
        guard let photo = try index.photo(id: id), !photo.metadataUnknown,
            let display = try index.versions(ofPhoto: id).first(where: \.isDisplay)
        else { throw CocoaError(.fileNoSuchFile) }
        let group = try index.groupFiles(ofPhoto: id, root: root)
        guard group.absent == nil else { throw CloudOriginalError.notOnThisMac(photo.stem) }
        // First the preview: without one, nothing has to be read.
        let cloudID = UUID().uuidString, preview = cloudID + ".heic"
        try await CloudPreview.write(of: display.url(in: root), kind: display.kind, to: CloudRecords.previewURL(preview, root: root))
        var isDone = false
        defer { if !isDone { try? FileManager.default.removeItem(at: CloudRecords.previewURL(preview, root: root)) } }
        var files: [CloudOriginal.File] = [], read: [HashedFile] = []
        for version in try index.versions(ofPhoto: id) {
            let url = version.url(in: root)
            guard let row = try uploadRecord(of: version.path, inFolder: folder), let stamp = FileHash.stamp(url), stamp.size == row["size"], stamp.modified == row["modified"]
            else { throw CloudOriginalError.unavailable }
            let info = await MediaInfoReader.read(url, kind: version.kind, rotation: nil)
            guard let hashed = await HashedFile.read(url) else { throw CocoaError(.fileReadUnknown) }
            read.append(hashed)
            let created = try url.resourceValues(forKeys: [.creationDateKey]).creationDate
            files.append(CloudOriginal.File(
                path: version.path, kind: version.kind, size: stamp.size, modified: stamp.modified,
                created: created?.timeIntervalSince1970 ?? stamp.modified,
                sha256: hashed.sha256, cloudPath: row["cloudPath"], cloudSize: row["cloudSize"],
                cloudModified: row["cloudModified"], isOurs: row["isOurs"], confirmedAt: row["confirmedAt"],
                pixelWidth: info.pixelWidth, pixelHeight: info.pixelHeight, duration: info.duration))
        }
        let entry = CloudOriginal(
            id: cloudID, cloudFolder: folder, preview: preview, captureDate: photo.captureDate?.timeIntervalSince1970,
            cameraModel: photo.cameraModel, lensModel: photo.lensModel,
            baseOrientation: EmbeddedMetadataReader.orientation(in: group.orientationBase.file.url),
            metadata: .init(try index.metadata(ofPhoto: id)), files: files)
        isDone = true
        return (entry, read)
    }

    nonisolated func uploadRecord(of path: String, inFolder folder: String) throws -> Row? {
        try index.dbPool.read {
            try Row.fetchOne($0, sql: "SELECT * FROM upload_state WHERE folder = ? AND path = ?", arguments: [folder, path])
        }
    }

    // MARK: - Files that are back

    /// After every scan. A recorded file that is on disk again and is the same one isn't recorded any more: its photo is
    /// an ordinary one. If another file took its name, the recorded photo gets a free name, so both are in the library.
    /// Returns true if photos changed.
    @discardableResult
    func settleReturnedOriginals() async -> Bool {
        let root = location.rootURL
        var rescan = settlePhoneMoves()
        settleCloudMoves()
        do {
            for entry in cloud.all() {
                var left = entry
                var taken = false, isChanging = false
                for file in entry.files {
                    let url = Self.url(file.path, in: root)
                    guard let stamp = FileHash.stamp(url) else { continue }
                    // Read, not taken from the hash cache: this ends the record of the cloud's copy.
                    if stamp.size == file.size, (try? FileHash.sha256(of: url, uncached: true)) == file.sha256 {
                        left.files.removeAll { $0.path == file.path }
                    } else if wasJustWritten(url) {
                        isChanging = true  // still being copied, perhaps: looked at again after the next scan
                    } else {
                        taken = true
                    }
                }
                if left.files.isEmpty {
                    try cloud.remove([entry.id])
                    removePreview(entry)
                } else if taken, !isChanging {
                    rescan.insert(entry.folder)
                    try makeWay(for: left)
                } else if left != entry {
                    try cloud.save([left])
                }
            }
            if let damage = try cloud.flush() { log(damage) }
        } catch {
            log("Could not check the photos that are only in the cloud: \(error.localizedDescription)")
        }
        var changed = false
        for folder in rescan.sorted() {
            do {
                let report = try await scanner.rescan(folder: folder)
                changed = changed || report.added + report.updated + report.removed > 0
            } catch { log("Scan failed, index kept: \(error)") }
        }
        return changed
    }

    /// Within the last half minute, by the time its attributes changed: a copy may keep its original's dates.
    private func wasJustWritten(_ url: URL) -> Bool {
        var st = stat()
        return stat(url.path, &st) == 0 && Date().timeIntervalSince1970 - Double(st.st_ctimespec.tv_sec) < settleDelay
    }

    /// Gives a recorded photo the next free name in its folder. Its sidecar is copied along.
    private func makeWay(for entry: CloudOriginal) throws {
        let folder = Self.url(entry.folder, in: location.rootURL)
        let files = entry.files.map {
            MediaFile(url: Self.url($0.path, in: location.rootURL), size: $0.size, modified: .distantPast, created: .distantPast)
        }
        guard let group = PhotoGrouper(editMarkers: settings.editMarkers).group(files, sidecars: [], in: folder).first
        else { return }
        let names = entry.files.map { ($0.path as NSString).lastPathComponent }
        // Only edited versions (`IMG_1-edited.jpg`, whose original is here): any name that keeps "IMG_1-edited" would join
        // IMG_1 again, so the original's stem gets the number instead (`IMG_1 (2)-edited.jpg`).
        var stems = [group.stem]
        for marker in settings.editMarkers {
            if let range = group.stem.range(of: marker, options: [.caseInsensitive, .backwards]), range.lowerBound > group.stem.startIndex {
                stems.append(String(group.stem[..<range.lowerBound]))
            }
        }
        var found: (n: Int, stem: String)?
        var failure: (any Error)?
        for stem in stems where found == nil {
            do {
                found = (try FileOperations.freeStemSuffix(
                    for: names, stem: stem, in: folder, editMarkers: settings.editMarkers,
                    reserved: cloud.names(inFolder: entry.folder)), stem)
            } catch { failure = failure ?? error }
        }
        guard let (n, stem) = found else { throw failure ?? FileOperationError.noFreeName(group.stem, destination: folder) }
        let parent = (entry.files[0].path as NSString).deletingLastPathComponent
        let moves = try zip(entry.files, names).map { file, name in
            let new = try FileOperations.suffixedName(name, stem: stem, suffix: n)
            return (from: file.path, to: parent.isEmpty ? new : parent + "/" + new)
        }
        let sidecar = group.sidecarURLForWriting
        if FileManager.default.fileExists(atPath: sidecar.path) {
            try FileManager.default.copyItem(
                at: sidecar, to: folder.appendingPathComponent(FileOperations.suffixedStem(stem, n) + ".xmp"))
        }
        // The file that took the name may be uploaded under it already, so the upload records stay.
        var moved = entry
        for (i, move) in moves.enumerated() { moved.files[i].path = move.to }
        try cloud.save([moved])
    }

    /// Delete Permanently: the photo isn't in the library any more. Its copy in the cloud stays.
    func forgetOriginals(of group: PhotoGroup) throws {
        guard let absent = group.absent else { return }
        let entries = cloud.entries(withFiles: absent.urls.map { LoupeIndex.Scanner.relative($0, root: location.rootURL) })
        try cloud.remove(entries.map(\.id))
        try cloud.flush()
        entries.forEach(removePreview)
    }

    /// Moves a photo's files, and the record of those that aren't here. If the files can't be moved, the record goes back.
    func moveGroupLocked(_ group: PhotoGroup, to destination: URL, key: String) throws -> PhotoGroup {
        let root = location.rootURL
        var recorded: [(from: String, to: String)] = []
        let moved: PhotoGroup
        do {
            moved = try FileOperations.moveGroup(
                group, to: destination, editMarkers: settings.editMarkers, reserved: cloud.names(inFolder: key)
            ) { absent in
                let moves = absent.map {
                    (from: LoupeIndex.Scanner.relative($0.from, root: root), to: LoupeIndex.Scanner.relative($0.to, root: root))
                }
                try cloud.move(moves)
                recorded = moves
            }
        } catch {
            try? cloud.move(recorded.map { (from: $0.to, to: $0.from) })
            throw error
        }
        moveCloudFiles(recorded)
        return moved
    }

    /// After photos with files only in the cloud were moved in the library (`moves`: library paths), those files follow in
    /// the upload folder to the names a backup gives the new paths, never over another file, and their records follow.
    /// The cloud is asked again whether it has them. A file that can't be moved stays, and its records keep saying where it
    /// is. Files Loupe didn't put there stay, and so do those that are being downloaded, that wait in the holding folder
    /// (its records lead to them) or that were deleted (Recently Deleted).
    ///
    /// The new place is written down before anything is moved, with the old one (`movedFrom`), so that a crash in between
    /// loses nothing: the file is at one of the two, and `settleCloudMoves` finds out which.
    func moveCloudFiles(_ moves: [(from: String, to: String)]) {
        guard !moves.isEmpty else { return }
        let held = Set(holding.all().map(\.photo.entryID))
        let deleted = LibrarySettings.recentlyDeletedFolderName
        for entry in cloud.entries(withFiles: moves.map(\.to)) where !held.contains(entry.id) {
            guard entry.folder != deleted, !entry.folder.hasPrefix(deleted + "/") else { continue }
            let base = URL(fileURLWithPath: entry.cloudFolder, isDirectory: true)
            let wanted = entry.files.indices.filter { i in
                let file = entry.files[i]
                return file.isOurs && file.movedFrom == nil && !CloudUploadPass.isNamed(file.cloudPath, for: file.path)
                    && !downloading.contains(entry.cloudFolder, file.cloudPath)
                    && MissingOriginal(cloudFolder: entry.cloudFolder, file: file).isAsRecorded
            }
            guard !wanted.isEmpty else { continue }
            let recorded = recordedCloudPaths(inFolder: entry.cloudFolder)
            // The photo's files share a number, as the backup gives them.
            guard let n = (1...1000).first(where: { n in
                wanted.allSatisfy { Self.isFree(CloudUploadPass.numbered(entry.files[$0].path, n), in: base, recorded: recorded) }
            }) else { continue }
            var moving = entry
            for i in wanted {
                moving.files[i].movedFrom = entry.files[i].cloudPath
                moving.files[i].cloudPath = CloudUploadPass.numbered(entry.files[i].path, n)
                moving.files[i].confirmedAt = nil
            }
            do { try cloud.save([moving]) } catch {
                log("Could not move originals in the cloud: \(error.localizedDescription)")
                continue
            }
            onCloudMoveStep(.recorded)
            var done = moving
            var moved: [(from: String, to: String)] = []
            for i in wanted {
                let from = entry.files[i].cloudPath, to = moving.files[i].cloudPath
                var made: [String] = []
                do {
                    made = try CloudUploadPass.makeFolders(for: to, under: base)
                    try Self.moveWithoutReplacing(Self.url(from, in: base), to: Self.url(to, in: base))
                    moved.append((from, to))
                    cloudActivity.info(.move, "Moved \(from) → \(to) to follow the library")
                } catch {
                    CloudUploadPass.removeFolders(made, under: base)
                    log("Could not move an original in the cloud: \(error.localizedDescription)")
                    cloudActivity.warning(.move, "Couldn't move \(from) → \(to): \(error.localizedDescription). It stays where it is")
                    done.files[i] = entry.files[i]  // it is where it was
                }
                done.files[i].movedFrom = nil
            }
            onCloudMoveStep(.moved)
            do {
                try cloud.save([done]) { try LibraryIndex.moveCloudCopies($0, inFolder: entry.cloudFolder, moved) }
            } catch {
                // `moving` says where each file may be: the next scan settles it.
                log("Could not record that originals were moved in the cloud: \(error.localizedDescription)")
                continue
            }
            for move in moved { CloudUploadPass.removeEmptyFolders(above: move.from, under: base) }
        }
    }

    /// After a move that was cut off: each file being moved is where it was or where it was going. The records say which.
    func settleCloudMoves() {
        for entry in cloud.all() where entry.files.contains(where: { $0.movedFrom != nil }) {
            var settled = entry
            var moved: [(from: String, to: String)] = []
            for (i, file) in entry.files.enumerated() {
                guard let from = file.movedFrom, !downloading.contains(entry.cloudFolder, file.cloudPath) else { continue }
                settled.files[i].movedFrom = nil
                // Found at neither place, it is recorded where it was, as the backup's record says.
                if MissingOriginal(cloudFolder: entry.cloudFolder, file: settled.files[i]).isAsRecorded {
                    moved.append((from, file.cloudPath))
                    cloudActivity.info(.move, "An interrupted move had finished: \(from) → \(file.cloudPath)")
                } else {
                    settled.files[i].cloudPath = from
                    cloudActivity.info(.move, "An interrupted move hadn't happened: \(from) stays")
                }
            }
            guard settled != entry else { continue }
            do {
                try cloud.save([settled]) { try LibraryIndex.moveCloudCopies($0, inFolder: entry.cloudFolder, moved) }
            } catch { log("Could not record where originals are in the cloud: \(error.localizedDescription)") }
        }
    }

    /// The copies `upload_state` and the list of originals know in an upload folder, as `CloudUploadPass.key`.
    func recordedCloudPaths(inFolder folder: String) -> Set<String> {
        let paths = (try? index.dbPool.read {
            try String.fetchAll($0, sql: "SELECT cloudPath FROM upload_state WHERE folder = ?", arguments: [folder])
        }) ?? []
        return Set(paths.map(CloudUploadPass.key))
            .union(cloud.all().filter { $0.cloudFolder == folder }.flatMap(\.files).map { CloudUploadPass.key($0.cloudPath) })
    }

    /// No file or folder in the upload folder has this name, in any case, and no record says one has.
    static func isFree(_ cloudPath: String, in base: URL, recorded: Set<String>) -> Bool {
        guard !recorded.contains(CloudUploadPass.key(cloudPath)) else { return false }
        let folder = url((cloudPath as NSString).deletingLastPathComponent, in: base)
        let key = CloudUploadPass.key((cloudPath as NSString).lastPathComponent)
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        return !names.contains { CloudUploadPass.key($0) == key }
    }

    func removePreview(_ entry: CloudOriginal) {
        try? FileManager.default.removeItem(at: CloudRecords.previewURL(entry.preview, root: location.rootURL))
    }

    static func url(_ relative: String, in base: URL) -> URL {
        relative.split(separator: "/").reduce(base) { $0.appendingPathComponent(String($1)) }
    }

    // MARK: - Downloading

    /// Brings a photo's missing originals back: each is read through the cloud's folder into a temporary file, compared
    /// with the recorded SHA-256, and put in its place, never over another file. Then the cloud's copies are made
    /// online-only again. Does nothing for a photo that is all here.
    ///
    /// `progress`: the part downloaded over all the photo's files, nil while it isn't known. The library stays usable
    /// meanwhile; a photo moved during the download arrives at its new place. After several downloads call
    /// `finishDownloads()`. If the cloud lost or changed one of the files, the others still come, and then it throws.
    public nonisolated func downloadOriginals(
        of id: Int64, provider: any CloudProvider = SystemCloudProvider(), progress: @escaping @Sendable (Double?) -> Void = { _ in }
    ) async throws {
        if let photo = try index.photo(id: id), photo.connectedFolder != nil {
            return try await downloadConnected(photo, provider: provider, progress: progress)
        }
        // Not deleted yet: no download needed.
        await putBackHeld(ofPhoto: id)
        let wanted = try await startDownload(of: id)
        defer { downloading.end(wanted.map { (folder: $0.cloudFolder, cloudPath: $0.file.cloudPath) }) }
        guard !wanted.isEmpty else { return }
        let size = wanted.reduce(0) { $0 + $1.file.size }
        // Both the cloud's copy and the one in the library take space for a while.
        if let free = provider.freeSpace(at: location.rootURL), free - 2 * size < Self.downloadReserve {
            cloudActivity.warning(
                .download, "Not enough free space to download \(CloudActivity.count(wanted.count, "original")) "
                    + "(\(CloudActivity.size(size)))")
            throw CloudOriginalError.noSpace
        }
        let downloads = CloudRecords.directory(in: location.rootURL).appendingPathComponent("downloads", isDirectory: true)
        try FileManager.default.createDirectory(at: downloads, withIntermediateDirectories: true)
        var fetched: [(wanted: MissingOriginal, temp: URL)] = []
        defer { for (_, temp) in fetched { try? FileManager.default.removeItem(at: temp) } }
        let bytes = LockedBytes(sizes: wanted.map(\.file.size))
        progress(nil)
        var damage: CloudOriginalError?
        for one in wanted {
            try Task.checkCancellation()
            let temp = downloads.appendingPathComponent(UUID().uuidString)
            fetched.append((one, temp))
            do {
                let sha = try await fetch(one, to: temp, provider: provider) { fraction in
                    progress(bytes.update { $0.report(fraction) })
                }
                fetched[fetched.count - 1].wanted.file.sha256 = sha  // learned, if it wasn't known
            } catch let error as CloudOriginalError {
                guard error.isOnlyAbout(one) else { throw error }
                damage = damage ?? error
                fetched.removeLast()
                try? FileManager.default.removeItem(at: temp)
            }
            progress(bytes.update { $0.fileDone() })
        }
        try await place(fetched)
        if let damage { throw damage }
    }

    final class LockedBytes: @unchecked Sendable {
        private let lock = NSLock()
        private var bytes: CloudDownloadBytes
        init(sizes: [Int64]) { bytes = CloudDownloadBytes(sizes: sizes) }
        func update(_ change: (inout CloudDownloadBytes) -> Void) -> Double? {
            lock.withLock {
                change(&bytes)
                return bytes.fraction
            }
        }
    }

    struct MissingOriginal: Sendable {
        var cloudFolder: String
        var file: CloudOriginal.File
        /// Where the file is. While a move is unsettled, the old place if it isn't at the new one.
        var cloudURL: URL {
            let base = URL(fileURLWithPath: cloudFolder, isDirectory: true), url = Library.url(file.cloudPath, in: base)
            guard let from = file.movedFrom, FileHash.stamp(url) == nil else { return url }
            return Library.url(from, in: base)
        }

        /// Still the copy that was recorded, going by size and time.
        var isAsRecorded: Bool {
            guard let stamp = FileHash.stamp(cloudURL) else { return false }
            return stamp.size == file.cloudSize && CloudUploadPass.sameTime(stamp.modified, file.cloudModified)
        }
    }

    /// Where Finder can show a file: here, in its connected folder, or the cloud's copy if the original is only there. A
    /// connected photo the library has too is shown there. Nil if that isn't known or the folder is disconnected. Nothing is
    /// downloaded.
    public func finderURL(of version: VersionRecord) async -> URL? {
        guard let photo = try? index.photo(id: version.photoId) else { return nil }
        if photo.connectedFolder != nil {
            if let copy = await libraryCopy(of: version) { return copy }
            return connectedURL(of: version, in: photo)
        }
        guard version.isCloudOnly else { return version.url(in: location.rootURL) }
        return cloudCopy(of: version)
    }

    /// Where the cloud has a file, for Show in Nextcloud: in its connected folder, the copy of an original that is only
    /// there, the backup's copy in `uploadFolder` (its real path), or the same file in a connected cloud folder (a kept
    /// phone photo). Nil if none is known. Nothing is downloaded.
    public func cloudURL(of version: VersionRecord, uploadFolder: String?) -> URL? {
        guard let photo = try? index.photo(id: version.photoId) else { return nil }
        if photo.connectedFolder != nil { return connectedURL(of: version, in: photo) }
        if version.isCloudOnly { return cloudCopy(of: version) }
        if let uploadFolder, let row = try? uploadRecord(of: version.path, inFolder: uploadFolder),
            row["size"] as Int64 == version.size, CloudUploadPass.sameTime(row["modified"], version.modified.timeIntervalSince1970)
        {
            return Self.url(row["cloudPath"], in: URL(fileURLWithPath: uploadFolder, isDirectory: true))
        }
        guard let sha = try? index.cachedSHA256(of: version.url(in: location.rootURL), hasher: { try FileHash.sha256(of: $0) }),
            let same = try? index.dbPool.read({ db in
                try VersionRecord.fetchAll(db, sql: """
                    SELECT c.* FROM version c JOIN photo p ON p.id = c.photoId
                    WHERE p.connectedFolder IS NOT NULL AND c.size = ? AND c.sha256 = ?
                    """, arguments: [version.size, sha])
            })
        else { return nil }
        return same.lazy.compactMap { copy in (try? self.index.photo(id: copy.photoId)).flatMap { self.connectedURL(of: copy, in: $0) } }
            .first
    }

    private func connectedURL(of version: VersionRecord, in photo: PhotoRecord) -> URL? {
        guard let id = photo.connectedFolder, let folder = connected.folders.entry(id), folder.isConnected else { return nil }
        return ConnectedFolderAccess(folder: folder).url(Self.pathInFolder(version.path, id))
    }

    private func cloudCopy(of version: VersionRecord) -> URL? {
        let key = CloudRecords.key(version.path)
        return (try? missingOriginals(of: version.photoId))?.first { CloudRecords.key($0.file.path) == key }?.cloudURL
    }

    /// The files to download, which moves leave where they are from now on (`downloading`). In one step, so that no move
    /// comes between.
    private func startDownload(of id: Int64) throws -> [MissingOriginal] {
        let wanted = try missingOriginals(of: id)
        downloading.begin(wanted.map { (folder: $0.cloudFolder, cloudPath: $0.file.cloudPath) })
        return wanted
    }

    func missingOriginals(of id: Int64) throws -> [MissingOriginal] {
        let paths = try index.versions(ofPhoto: id).filter(\.isCloudOnly).map(\.path)
        let keys = Set(paths.map(CloudRecords.key))
        return cloud.entries(withFiles: paths).flatMap { entry in
            entry.files.filter { keys.contains(CloudRecords.key($0.path)) }
                .map { MissingOriginal(cloudFolder: entry.cloudFolder, file: $0) }
        }
    }

    /// Returns the downloaded file's SHA-256.
    private nonisolated func fetch(
        _ original: MissingOriginal, to temp: URL, provider: any CloudProvider, progress: @escaping @Sendable (Double) -> Void
    ) async throws -> String {
        let cloudURL = original.cloudURL, file = original.file
        guard let stamp = FileHash.stamp(cloudURL) else {
            cloudActivity.error(.download, "Couldn't download \(file.path): the cloud's copy \(file.cloudPath) isn't there")
            throw CloudOriginalError.unavailable
        }
        let name = (file.path as NSString).lastPathComponent
        guard stamp.size == file.size else {
            cloudActivity.error(.download, "Didn't download \(file.path): the cloud's copy was changed")
            throw CloudOriginalError.changed(name)
        }
        let wasOnlineOnly = provider.isOnlineOnly(cloudURL)
        do {
            try await provider.download(
                cloudURL, to: temp, timeout: .seconds(30 + Double(file.size) / CloudUploadLimits().slowestUpload), progress: progress)
        } catch {
            if error is CancellationError { throw error }
            log("Could not download \(name): \(error.localizedDescription)")
            cloudActivity.error(.download, "Couldn't download \(file.path): \(error.localizedDescription)")
            if (error as? POSIXError)?.code == .ENOSPC || (error as? CocoaError)?.code == .fileWriteOutOfSpace {
                throw CloudOriginalError.noSpace
            }
            throw CloudOriginalError.unavailable
        }
        let sha = try FileHash.sha256(of: temp, uncached: true)
        // Without a recorded SHA-256 (a phone's photo moved into a cloud album), as a connected folder's: by its size.
        let isRight = file.sha256.isEmpty ? FileHash.stamp(temp)?.size == file.size : sha == file.sha256
        try await makeOnlineOnlyAgain(original, wasOnlineOnly: wasOnlineOnly, provider: provider)
        guard isRight else {
            cloudActivity.error(.download, "Didn't keep \(file.path): the downloaded file isn't the original")
            throw CloudOriginalError.changed(name)
        }
        cloudActivity.success(.download, "Downloaded \(file.path) (\(CloudActivity.size(file.size)))")
        var times = [timespec](repeating: timespec(), count: 2)
        let seconds = file.modified.rounded(.down)
        times[0].tv_nsec = Int(UTIME_OMIT)
        times[1] = timespec(tv_sec: Int(seconds), tv_nsec: min(Int(((file.modified - seconds) * 1e9).rounded()), 999_999_999))
        try FileManager.default.setAttributes(
            [.creationDate: Date(timeIntervalSince1970: file.created)], ofItemAtPath: temp.path)
        guard utimensat(AT_FDCWD, temp.path, times, 0) == 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        return sha
    }

    /// Only a copy that was online-only before, or that Loupe made, and only once the cloud has it. If the cloud's app
    /// refuses, the next backup pass tries a copy of Loupe's again.
    nonisolated func makeOnlineOnlyAgain(
        _ original: MissingOriginal, wasOnlineOnly: Bool, provider: any CloudProvider
    ) async throws {
        let url = original.cloudURL
        guard wasOnlineOnly || original.file.isOurs, original.isAsRecorded, provider.isUploaded(url) else { return }
        for attempt in 1...Self.evictionTries {
            if (try? provider.evict(url)) != nil { return }
            if attempt < Self.evictionTries { try await Task.sleep(for: .seconds(1)) }
        }
        try await index.dbPool.write {
            try $0.execute(
                sql: "UPDATE upload_state SET isEvicted = 0 WHERE folder = ? AND cloudPath = ?",
                arguments: [original.cloudFolder, original.file.cloudPath])
        }
    }

    /// Puts downloaded files where their photo is now.
    private func place(_ fetched: [(wanted: MissingOriginal, temp: URL)]) async throws {
        let result: Result<Void, any Error> = await serialized {
            var folders: Set<String> = []
            let placed = Result {
                for (wanted, temp) in fetched {
                    // Deleted, or back in another way, while it was downloaded.
                    guard let entry = cloud.all().first(where: { entry in
                        entry.cloudFolder == wanted.cloudFolder
                            && entry.files.contains {
                                $0.cloudPath == wanted.file.cloudPath && ($0.sha256 == wanted.file.sha256 || $0.sha256.isEmpty)
                            }
                    }), let i = entry.files.firstIndex(where: { $0.cloudPath == wanted.file.cloudPath }) else { continue }
                    let file = entry.files[i]
                    let target = Self.url(file.path, in: location.rootURL)
                    try FileManager.default.createDirectory(
                        at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
                    folders.insert(entry.folder)
                    try Self.moveWithoutReplacing(temp, to: target)
                    try recordDownload(of: file, at: target, cloudFolder: entry.cloudFolder, comparedSHA: wanted.file.sha256)
                    var left = entry
                    left.files.remove(at: i)
                    if left.files.isEmpty {
                        try cloud.remove([entry.id])
                        removePreview(entry)
                    } else {
                        try cloud.save([left])
                    }
                }
            }
            await rescanFolders(folders)
            return placed
        }
        try result.get()
    }

    /// The backup knows the file, so it isn't uploaded again. `comparedSHA`: what the cloud's copy was found to have.
    func recordDownload(of file: CloudOriginal.File, at url: URL, cloudFolder: String, comparedSHA: String?) throws {
        guard let stamp = FileHash.stamp(url) else { return }
        try index.dbPool.write { db in
            let old = try Row.fetchOne(
                db, sql: "SELECT isEvicted, confirmedAt, cloudSize, cloudModified FROM upload_state WHERE folder = ? AND cloudPath = ?",
                arguments: [cloudFolder, file.cloudPath])
            let isThisCopy = old.map { $0["cloudSize"] == file.cloudSize && CloudUploadPass.sameTime($0["cloudModified"], file.cloudModified) }
            let wasEvicted: Bool = old?["isEvicted"] ?? true
            // A copy that was found to be another file stays unconfirmed. One that was moved in the cloud is confirmed by the
            // backup, at its new place.
            let confirmedAt: Double? =
                if let old, comparedSHA == nil { old["confirmedAt"] } else {
                    file.confirmedAt ?? (isThisCopy == true ? old?["confirmedAt"] : nil)
                }
            try db.execute(
                sql: "DELETE FROM upload_state WHERE folder = ? AND (cloudPath = ? OR path = ?)",
                arguments: [cloudFolder, file.cloudPath, file.path])
            try db.execute(
                sql: """
                    INSERT INTO upload_state(folder, path, size, modified, uploadedAt, cloudPath, cloudSize, cloudModified, isOurs,
                    confirmedAt, isEvicted, sha256, downloadedAt) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                    """,
                arguments: [cloudFolder, file.path, stamp.size, stamp.modified, Date().timeIntervalSince1970, file.cloudPath,
                            file.cloudSize, file.cloudModified, file.isOurs, confirmedAt, wasEvicted, comparedSHA,
                            Date().timeIntervalSince1970])
        }
    }

    static func moveWithoutReplacing(_ source: URL, to target: URL) throws {
        if renamex_np(source.path, target.path, UInt32(RENAME_EXCL)) == 0 { return }
        switch errno {
        case EEXIST: throw CloudOriginalError.nameTaken(target.lastPathComponent)
        case ENOTSUP, EINVAL:  // not every volume can; this one checks first
            do { try FileManager.default.moveItem(at: source, to: target) } catch CocoaError.fileWriteFileExists {
                throw CloudOriginalError.nameTaken(target.lastPathComponent)
            }
        default: throw POSIXError(.init(rawValue: errno) ?? .EIO)
        }
    }

    /// Writes the list once after a number of downloads.
    public func finishDownloads() async {
        await serializedReporting {
            do { try cloud.flush() } catch { log("Could not save the list of photos only in the cloud: \(error.localizedDescription)") }
            return ((), false)
        }
    }

    // MARK: - Previews

    public enum PreviewRepair: Sendable, Equatable {
        /// The preview is fine, or the photo has none to repair.
        case notNeeded
        case repaired
        case failed
        /// The cloud downloaded the original for it. It is online-only again, but asking for more costs as much.
        case repairedByDownloading
    }

    /// Makes a photo's preview again if it is missing or damaged, from the picture the cloud gives without downloading the
    /// original.
    ///
    /// `onlyQuick`: not for RAW files and videos, for which it isn't known that they stay online-only.
    public nonisolated func repairPreview(
        of id: Int64, source: any CloudPreviewSource = QuickLookPreviewSource(), provider: any CloudProvider = SystemCloudProvider(),
        onlyQuick: Bool
    ) async -> PreviewRepair {
        guard let photo = try? index.photo(id: id), let name = photo.cloudPreview,
            let display = try? index.versions(ofPhoto: id).first(where: \.isDisplay), display.isCloudOnly,
            !onlyQuick || (display.kind != .raw && display.kind != .video),
            let original = try? await missingOriginals(of: id).first(where: { CloudRecords.key($0.file.path) == CloudRecords.key(display.path) })
        else { return .notNeeded }
        let preview = CloudRecords.previewURL(name, root: location.rootURL)
        guard !CloudPreview.isReadable(preview) else { return .notNeeded }
        guard original.isAsRecorded else { return .failed }
        let wasOnlineOnly = provider.isOnlineOnly(original.cloudURL)
        let picture = await source.picture(of: original.cloudURL, maxPixelSize: CloudPreview.pixelSize)
        let wasDownloaded = wasOnlineOnly && !provider.isOnlineOnly(original.cloudURL)
        if wasDownloaded {
            try? await makeOnlineOnlyAgain(original, wasOnlineOnly: true, provider: provider)
        }
        guard let picture, (try? CloudPreview.write(picture, to: preview)) != nil
        else { return wasDownloaded ? .repairedByDownloading : .failed }
        NotificationCenter.default.post(name: Library.cloudStateDidChange, object: self)
        return wasDownloaded ? .repairedByDownloading : .repaired
    }
}

/// A move of copies in the upload folder (tests stop there): the new places are written down, the files are moved.
enum CloudMoveStep: Equatable, Sendable {
    case recorded, moved
}

extension CloudOriginalError {
    /// The cloud doesn't have this file any more, or another one in its place. Not: the cloud can't be reached.
    fileprivate func isOnlyAbout(_ original: Library.MissingOriginal) -> Bool {
        if case .changed = self { return true }
        return self == .unavailable && FileHash.stamp(original.cloudURL) == nil
            && FileManager.default.fileExists(atPath: original.cloudFolder)
    }
}
