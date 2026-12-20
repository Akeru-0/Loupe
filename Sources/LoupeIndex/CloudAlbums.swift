import Foundation
import GRDB
import LoupeCore

public enum CloudAlbumError: LocalizedError, Equatable {
    /// The phone's folder and the upload folder aren't in the same cloud: a move would be a download and an upload.
    case otherCloud(String)
    /// The library has the photo already (Keep on This Mac or Copy to Library).
    case inLibrary(String)
    case notCloudAlbum

    public var errorDescription: String? {
        switch self {
        case .otherCloud(let name):
            "\(name) and the backup's folder aren't in the same cloud, so its photos can't be moved there without a download."
        case .inLibrary(let name): "Your library has \(name) already. Move the library's photo instead."
        case .notCloudAlbum: "The album doesn't keep its originals only in the cloud."
        }
    }
}

/// Cloud albums: album folders whose originals are kept only in the cloud, marked by a hidden file in the folder, and phone
/// photos moved into them on the server. See docs/superpowers/specs/2026-12-20-cloud-albums-design.md.
extension Library {
    /// The mark in a cloud album's folder. Hidden, so the scanner and the backup pass it by.
    public static let cloudAlbumMarker = ".loupe-cloud-album"

    /// Whether an album (root-relative) is a cloud album.
    public nonisolated func isCloudAlbum(_ path: String) -> Bool {
        let given = path.split(separator: "/").map(String.init)
        guard !given.isEmpty, let (_, url) = try? LoupeIndex.Scanner.resolveOnDisk(given, under: location.rootURL) else { return false }
        return FileManager.default.fileExists(atPath: url.appendingPathComponent(Self.cloudAlbumMarker).path)
    }

    /// Makes an album a cloud album, or an ordinary one again. Only the mark: which originals leave or come back is chosen
    /// by the caller, as Keep Only in Cloud and Keep on This Mac choose them.
    public func setCloudAlbum(_ path: String, _ isInCloud: Bool) throws {
        let root = location.rootURL
        let given = path.split(separator: "/").map(String.init)
        guard !given.isEmpty, !given.contains(where: { $0 == "." || $0 == ".." }),
            let (components, url) = try LoupeIndex.Scanner.resolveOnDisk(given, under: root), !scanner.isIgnored(components, under: root)
        else { throw CocoaError(.fileNoSuchFile) }
        let marker = url.appendingPathComponent(Self.cloudAlbumMarker)
        guard FileManager.default.fileExists(atPath: marker.path) != isInCloud else { return }
        if isInCloud { try Data().write(to: marker, options: .withoutOverwriting) } else { try FileManager.default.removeItem(at: marker) }
        let name = components.joined(separator: "/")
        cloudActivity.info(.album, isInCloud ? "\(name) now keeps its originals only in the cloud" : "\(name) now keeps its originals on this Mac")
        NotificationCenter.default.post(name: Library.didChange, object: self)
    }

    // MARK: - Phone photos into cloud albums

    /// Whether a connected folder's photos can be moved into the upload folder: both are in the same cloud.
    public nonisolated func canMoveConnected(from id: String, into uploadFolder: URL, provider: any CloudProvider = SystemCloudProvider()) -> Bool {
        guard let folder = connected.folders.entry(id), folder.isConnected else { return false }
        return ConnectedFolderAccess(folder: folder, provider: provider).canMoveOut(to: uploadFolder)
    }

    /// Moves photos of connected folders into a cloud album: on the server, as a rename from the phone's folder into the
    /// album's folder in the upload folder, never over another file. Nothing is downloaded, copied or deleted. A moved photo
    /// leaves the phone's folder and is the album's own photo, only in the cloud, with its rating and tags.
    ///
    /// Written ahead (`PhoneMoves`): a crash at any point leaves each file at its old or its new place, and the next scan
    /// records the ones at the new place (`settlePhoneMoves`).
    public func moveConnected(
        _ ids: [Int64], toAlbum album: String, uploadFolder: URL, provider: any CloudProvider = SystemCloudProvider()
    ) async -> [Int64: any Error] {
        let (errors, folders): ([Int64: any Error], Set<String>) = await serialized {
            await moveConnectedLocked(ids, toAlbum: album, uploadFolder: uploadFolder, provider: provider)
        }
        // What the phone's folder lists now.
        for folder in folders.sorted() { await scanConnectedFolder(folder, provider: provider) }
        return errors
    }

    private func moveConnectedLocked(
        _ ids: [Int64], toAlbum album: String, uploadFolder: URL, provider: any CloudProvider
    ) async -> ([Int64: any Error], Set<String>) {
        let root = location.rootURL
        let given = album.split(separator: "/").map(String.init)
        guard !given.isEmpty, !given.contains(where: { $0 == "." || $0 == ".." }),
            let (components, albumURL) = try? LoupeIndex.Scanner.resolveOnDisk(given, under: root),
            !scanner.isIgnored(components, under: root)
        else { return (Dictionary(ids.map { ($0, CocoaError(.fileNoSuchFile) as any Error) }, uniquingKeysWith: { a, _ in a }), []) }
        let key = components.joined(separator: "/").precomposedStringWithCanonicalMapping
        var errors: [Int64: any Error] = [:], folders: Set<String> = []
        for id in ids {
            do {
                guard isCloudAlbum(key) else { throw CloudAlbumError.notCloudAlbum }
                guard cloud.isWritable else { throw CloudRecordsError.readOnly }
                if let folder = try moveConnectedPhoto(id, into: key, at: albumURL, uploadFolder: uploadFolder, provider: provider) {
                    folders.insert(folder)
                }
            } catch { errors[id] = error }
        }
        await rescanFolders([key])
        return (errors, folders)
    }

    /// Returns the photo's connected folder once something was moved.
    private func moveConnectedPhoto(
        _ id: Int64, into key: String, at albumURL: URL, uploadFolder: URL, provider: any CloudProvider
    ) throws -> String? {
        guard let photo = try index.photo(id: id), let folderID = photo.connectedFolder,
            let folder = connected.folders.entry(folderID), folder.isConnected
        else { throw CloudOriginalError.unavailable }
        let access = access(to: folder, provider)
        guard access.canMoveOut(to: uploadFolder) else { throw CloudAlbumError.otherCloud(folder.name) }
        let isInLibrary = try index.dbPool.read {
            try Bool.fetchOne($0, sql: "SELECT isInLibrary FROM photo WHERE id = ?", arguments: [id])
        }
        guard isInLibrary != true else { throw CloudAlbumError.inLibrary(photo.stem) }
        let versions = try index.versions(ofPhoto: id)
        let names = versions.map { ($0.path as NSString).lastPathComponent }
        let n = try FileOperations.freeStemSuffix(
            for: names + [photo.stem + ".xmp"], stem: photo.stem, in: albumURL, editMarkers: settings.editMarkers,
            reserved: cloud.names(inFolder: key))
        let paths = try names.map { key + "/" + (try FileOperations.suffixedName($0, stem: photo.stem, suffix: n)) }
        let cloudFolder = CloudUploader.recordedPath(of: uploadFolder)
        let base = URL(fileURLWithPath: cloudFolder, isDirectory: true)
        let recorded = recordedCloudPaths(inFolder: cloudFolder)
        guard let number = (1...1000).first(where: { m in
            paths.allSatisfy { Self.isFree(CloudUploadPass.numbered($0, m), in: base, recorded: recorded) }
        }) else { throw CloudOriginalError.nameTaken(names[0]) }

        let record = connected.photos(of: folderID).entry(connectedKey(photo.folderPath, photo.stemKey, of: folderID))
        var metadata = record?.metadata.value ?? PhotoMetadata()
        metadata.keepsLocal = false
        let swaps = Orientation.turn(photo.rotation)?.swapsDimensions == true
        let entryID = UUID().uuidString
        var files: [CloudOriginal.File] = []
        for (version, path) in zip(versions, paths) {
            let sha = try index.dbPool.read {
                try String.fetchOne($0, sql: "SELECT sha256 FROM version WHERE path = ?", arguments: [version.path])
            }
            let turns = swaps && version.kind != .video && version.kind != .live
            let modified = version.modified.timeIntervalSince1970
            files.append(CloudOriginal.File(
                path: path, kind: version.kind, size: version.size, modified: modified, created: modified,
                sha256: sha ?? "", cloudPath: CloudUploadPass.numbered(path, number), cloudSize: version.size,
                cloudModified: modified, isOurs: true, confirmedAt: nil,
                pixelWidth: turns ? version.pixelHeight : version.pixelWidth,
                pixelHeight: turns ? version.pixelWidth : version.pixelHeight, duration: version.duration))
        }
        let entry = CloudOriginal(
            id: entryID, cloudFolder: cloudFolder, preview: entryID + ".heic", captureDate: photo.captureDate?.timeIntervalSince1970,
            cameraModel: photo.cameraModel, lensModel: photo.lensModel, baseOrientation: nil, metadata: .init(metadata), files: files)
        let move = PhoneMove(
            entry: entry, folder: folderID, key: record?.key ?? connectedKey(photo.folderPath, photo.stemKey, of: folderID),
            sources: versions.map { Self.pathInFolder($0.path, folderID) })
        // The preview the phone's photo has, if any: a copy on this Mac, nothing is downloaded.
        if let preview = photo.cloudPreview {
            let from = CloudRecords.previewURL(preview, root: location.rootURL)
            let to = CloudRecords.previewURL(entry.preview, root: location.rootURL)
            try? FileManager.default.createDirectory(at: to.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? FileManager.default.copyItem(at: from, to: to)
        }

        do { try phoneMoves.add(move) } catch {
            removePreview(entry)
            throw error
        }
        onCloudMoveStep(.recorded)
        var moved: [Int] = []
        var failure: (any Error)?
        for (i, version) in versions.enumerated() {
            let to = files[i].cloudPath
            var made: [String] = []
            do {
                made = try CloudUploadPass.makeFolders(for: to, under: base)
                try access.moveOut(
                    move.sources[i], expected: MediaFile(url: version.url(in: location.rootURL), size: version.size,
                                                         modified: version.modified, created: version.modified),
                    to: Self.url(to, in: base))
                moved.append(i)
                cloudActivity.info(.move, "Moved \(folder.name)/\(move.sources[i]) → \(to) into the album, in the cloud")
            } catch {
                CloudUploadPass.removeFolders(made, under: base)
                cloudActivity.warning(.move, "Couldn't move \(folder.name)/\(move.sources[i]) → \(to): \(error.localizedDescription). It stays where it is")
                failure = error
                break  // the others of the photo stay with it
            }
        }
        onCloudMoveStep(.moved)
        try settle(move, moved: moved)
        if let failure, moved.isEmpty { throw failure }
        // The copies Loupe downloaded of it for viewing aren't needed any more.
        for version in versions where !version.isCloudOnly {
            let url = version.url(in: location.rootURL)
            if Self.isUntouched(url, size: version.size, modified: version.modified.timeIntervalSince1970) {
                try? FileManager.default.removeItem(at: url)
            }
        }
        return folderID
    }

    /// Records the files of a move that are at their new place (`moved`, by index), and forgets the move. The phone's
    /// photo leaves the index once all its files are moved; otherwise the next listing shows what is left of it.
    private func settle(_ move: PhoneMove, moved: [Int]) throws {
        let base = URL(fileURLWithPath: move.entry.cloudFolder, isDirectory: true)
        if !moved.isEmpty {
            var entry = move.entry
            entry.files = moved.map { i in
                var file = move.entry.files[i]
                if let stamp = FileHash.stamp(Self.url(file.cloudPath, in: base)) { (file.cloudSize, file.cloudModified) = stamp }
                return file
            }
            let originals = ConnectedStore.originals(move.folder)
            let all = moved.count == move.sources.count
            try cloud.save([entry]) { db in
                guard all else { return }
                for source in move.sources {
                    try db.execute(
                        sql: "DELETE FROM photo WHERE connectedFolder = ? AND id IN (SELECT photoId FROM version WHERE path = ?)",
                        arguments: [move.folder, originals + "/" + source])
                }
            }
            if all { try? connected.photos(of: move.folder).save([], removing: [move.key]) }
        } else {
            removePreview(move.entry)
        }
        try phoneMoves.remove(move.entry.id)
    }

    /// After every scan: the moves a crash cut off. A file found at its new place, and no longer at its old one, was
    /// moved and is recorded; any other stays the phone's. Returns the albums to scan again.
    func settlePhoneMoves() -> Set<String> {
        guard let moves = try? phoneMoves.all() else {
            log("Could not read the list of phone photos being moved.")
            return []
        }
        var albums: Set<String> = []
        for move in moves {
            do {
                if cloud.entry(move.entry.id) != nil {
                    try phoneMoves.remove(move.entry.id)
                    continue
                }
                let base = URL(fileURLWithPath: move.entry.cloudFolder, isDirectory: true)
                let phone = connected.folders.entry(move.folder).map { ConnectedFolderAccess(folder: $0) }
                let moved = move.entry.files.indices.filter { i in
                    guard let stamp = FileHash.stamp(Self.url(move.entry.files[i].cloudPath, in: base)),
                        stamp.size == move.entry.files[i].size
                    else { return false }
                    return phone.map { FileHash.stamp($0.url(move.sources[i])) == nil } ?? true
                }
                for i in move.entry.files.indices {
                    let file = move.entry.files[i]
                    if moved.contains(i) {
                        cloudActivity.info(.move, "An interrupted move had finished: \(move.sources[i]) → \(file.cloudPath)")
                    } else {
                        cloudActivity.info(.move, "An interrupted move hadn't happened: \(move.sources[i]) stays with the phone's photos")
                    }
                }
                try settle(move, moved: moved)
                if !moved.isEmpty { albums.insert(move.entry.folder) }
            } catch { log("Could not settle a move of a phone photo: \(error.localizedDescription)") }
        }
        return albums
    }
}

/// A phone photo being moved into a cloud album: its entry, as it is to be recorded, and where its files are now.
struct PhoneMove: Codable, Equatable, Sendable {
    var entry: CloudOriginal
    /// The connected folder's id, and the photo's key in its records.
    var folder: String
    var key: String
    /// Each file's path in the connected folder, in the order of the entry's.
    var sources: [String]
}

/// `.loupe/cloud/phone-moves.json`: the moves of phone photos that aren't recorded yet. Written to the disk before any file
/// is moved.
final class PhoneMoves: @unchecked Sendable {
    private let url: URL
    private let lock = NSLock()

    init(root: URL) { url = CloudRecords.directory(in: root).appendingPathComponent("phone-moves.json") }

    /// Throws if the list is there but can't be read: nothing is moved then.
    func all() throws -> [PhoneMove] {
        try lock.withLock {
            guard FileManager.default.fileExists(atPath: url.path) else { return [] }
            return try JSONDecoder().decode([PhoneMove].self, from: Data(contentsOf: url))
        }
    }

    func add(_ move: PhoneMove) throws { try change { $0.append(move) } }

    func remove(_ entryID: String) throws { try change { $0.removeAll { $0.entry.id == entryID } } }

    private func change(_ body: (inout [PhoneMove]) -> Void) throws {
        try lock.withLock {
            var moves = FileManager.default.fileExists(atPath: url.path)
                ? try JSONDecoder().decode([PhoneMove].self, from: Data(contentsOf: url)) : []
            body(&moves)
            if moves.isEmpty {
                if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
                return
            }
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            try CloudRecords.writeDurably(try encoder.encode(moves), to: url)
        }
    }
}

extension LibraryIndex {
    /// The library's own photos directly in an album (root-relative), hidden ones too.
    public func photoIDs(inAlbum path: String) throws -> [Int64] {
        try dbPool.read {
            try Int64.fetchAll(
                $0, sql: "SELECT id FROM photo WHERE folderPath = ? AND connectedFolder IS NULL ORDER BY id",
                arguments: [path.precomposedStringWithCanonicalMapping])
        }
    }
}
