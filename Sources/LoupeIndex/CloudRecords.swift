import Foundation
import GRDB
import LoupeCore

public enum CloudRecordsError: LocalizedError {
    /// Written by a newer Loupe, or not readable at all: left as it is.
    case readOnly

    public var errorDescription: String? {
        "The list of photos that are only in the cloud can't be changed: a newer version of Loupe made it, or the file "
            + "can't be read."
    }
}

/// The photos with files that are only in the cloud: `<root>/.loupe/cloud/manifest.json`, with their previews next to it.
///
/// Losing this list would lose track of originals, so there are three copies of it: the manifest, the one before its last
/// change (`manifest.previous.json`, without entries dropped since) and the index (`cloud_only`). Reading takes everything any of them can tell; a
/// damaged manifest is set aside, never overwritten, and written again from the others.
///
/// Entries are added to the manifest first and removed from it last. A crash leaves one too many, never one too few,
/// and an entry whose files are back is dropped later (`Library.settleReturnedOriginals`).
final class CloudRecords: @unchecked Sendable {
    let directory: URL
    private let index: LibraryIndex
    private let lock = NSRecursiveLock()
    /// The entries by id, as read from the manifest with this stamp; changes that aren't written yet included.
    private var entries: [String: CloudOriginal] = [:]
    private var stamp: (size: Int64, modified: Double)?
    private var isLoaded = false
    private var isReadOnly = false
    private var isDamaged = false
    private var hasUnwrittenChanges = false

    init(index: LibraryIndex, root: URL) {
        self.index = index
        directory = Self.directory(in: root)
    }

    static func directory(in root: URL) -> URL {
        root.appendingPathComponent(".loupe", isDirectory: true).appendingPathComponent("cloud", isDirectory: true)
    }

    /// `name` is a path in `.loupe` for photos in connected folders.
    static func previewURL(_ name: String, root: URL) -> URL {
        if name.contains("/") { return Library.url(".loupe/" + name, in: root) }
        return directory(in: root).appendingPathComponent("previews", isDirectory: true).appendingPathComponent(name)
    }

    private var manifestURL: URL { directory.appendingPathComponent("manifest.json") }
    private var previousURL: URL { directory.appendingPathComponent("manifest.previous.json") }

    // MARK: - Reading

    func all() -> [CloudOriginal] { lock.withLock { load(); return Array(entries.values) } }

    func entry(_ id: String) -> CloudOriginal? { lock.withLock { load(); return entries[id] } }

    /// By the photo's folder (`photo.folderPath`).
    func byFolder() -> [String: [CloudOriginal]] { Dictionary(grouping: all(), by: \.folder) }

    /// The file names recorded in a folder, which nothing else there may get.
    func names(inFolder folder: String) -> [String] {
        all().filter { $0.folder == folder }.flatMap { $0.files.map { ($0.path as NSString).lastPathComponent } }
    }

    /// Reads the manifest unless it is the one already read.
    private func load() {
        let now = FileHash.stamp(manifestURL)
        if isLoaded, now?.size == stamp?.size, now?.modified == stamp?.modified { return }
        let mirrored = (try? index.cloudEntries()) ?? []
        var found: [String: CloudOriginal] = [:]
        isDamaged = false
        isReadOnly = false
        var isComplete = false
        if now != nil || FileManager.default.fileExists(atPath: manifestURL.path) {
            do {
                let data = try Data(contentsOf: manifestURL)
                do {
                    let manifest = try CloudManifest(data: data)
                    for entry in manifest.photos { found[entry.id] = entry }
                    isReadOnly = manifest.version > CloudManifest.currentVersion
                    isDamaged = manifest.unreadable > 0
                    isComplete = !isDamaged
                } catch {
                    isDamaged = true
                }
            } catch {
                isReadOnly = true  // it is there, but can't be opened
            }
        }
        let known = found.count
        for entry in mirrored where found[entry.id] == nil { found[entry.id] = entry }
        if !isComplete, let data = try? Data(contentsOf: previousURL), let previous = try? CloudManifest(data: data) {
            for entry in previous.photos where found[entry.id] == nil { found[entry.id] = entry }
        }
        entries = found
        stamp = now
        isLoaded = true
        hasUnwrittenChanges = isDamaged || found.count != known
        if Set(mirrored.map(\.id)) != Set(found.keys) || mirrored.contains(where: { found[$0.id] != $0 }) {
            try? index.setCloudEntries(Array(found.values), replacing: nil)
        }
    }

    /// False when the manifest was made by a newer Loupe or can't be opened: entries then can't be changed.
    var isWritable: Bool { lock.withLock { load(); return !isReadOnly } }

    /// What the manifest on the disk says, read again: proof that an original's record is there before it is removed.
    /// Throws unless it is whole and of a version Loupe writes.
    func readBack() throws -> CloudManifestOnDisk {
        guard let stamp = FileHash.stamp(manifestURL) else { throw CloudRecordsError.readOnly }
        let manifest = try CloudManifest(data: Data(contentsOf: manifestURL, options: .uncached))
        guard manifest.version == CloudManifest.currentVersion, manifest.unreadable == 0 else { throw CloudRecordsError.readOnly }
        return CloudManifestOnDisk(
            url: manifestURL, stamp: stamp,
            entries: Dictionary(manifest.photos.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a }))
    }

    /// Nothing recorded yet, or a manifest that is whole and can be changed.
    var isSound: Bool {
        lock.withLock {
            load()
            return !isReadOnly && !isDamaged && (entries.isEmpty || (try? readBack()) != nil)
        }
    }

    // MARK: - Changing

    /// Adds entries, or changes the ones with the same id. `alongside` changes the index in the same transaction.
    func save(_ changed: [CloudOriginal], alongside: (Database) throws -> Void = { _ in }) throws {
        guard !changed.isEmpty else { return }
        try lock.withLock {
            load()
            let before = entries
            for entry in changed { entries[entry.id] = entry }
            do { try write() } catch {
                entries = before
                throw error
            }
            try index.setCloudEntries(changed, replacing: changed.map(\.id), alongside: alongside)
        }
    }

    /// Forgets entries; the manifest follows with `flush()`, as rewriting it for every one of many downloads would take
    /// long. If that never happens, they are dropped again after their files were compared.
    func remove(_ ids: [String]) throws {
        try lock.withLock {
            load()
            let gone = ids.filter { entries[$0] != nil }
            guard !gone.isEmpty else { return }
            try index.setCloudEntries([], replacing: gone)
            for id in gone { entries[id] = nil }
            hasUnwrittenChanges = true
        }
    }

    /// Gives files new places in the library, and tells the upload records. Call before the files themselves are moved.
    func move(_ moves: [(from: String, to: String)]) throws {
        guard !moves.isEmpty else { return }
        try lock.withLock {
            load()
            let targets = Dictionary(moves.map { (Self.key($0.from), $0.to) }, uniquingKeysWith: { a, _ in a })
            let moved = entries.values.compactMap { entry -> CloudOriginal? in
                guard let first = entry.files.lazy.compactMap({ targets[Self.key($0.path)] }).first else { return nil }
                let folder = (first as NSString).deletingLastPathComponent
                var entry = entry
                for i in entry.files.indices {  // all in one folder, always
                    let name = (entry.files[i].path as NSString).lastPathComponent
                    entry.files[i].path = targets[Self.key(entry.files[i].path)] ?? (folder.isEmpty ? name : folder + "/" + name)
                }
                return entry
            }
            try save(moved)
            try index.moveUploadRecords(moves)
        }
    }

    /// The entries with a file at one of these library paths.
    func entries(withFiles paths: [String]) -> [CloudOriginal] {
        let keys = Set(paths.map(Self.key))
        return all().filter { $0.files.contains { keys.contains(Self.key($0.path)) } }
    }

    static func key(_ path: String) -> String { PhotoGrouper.stemKey(path) }

    /// Writes what isn't written yet: removed entries, and a manifest that was damaged or missed some. Returns what to
    /// log if it was damaged.
    @discardableResult func flush() throws -> String? {
        try lock.withLock {
            load()
            guard hasUnwrittenChanges, !isReadOnly else { return nil }
            let wasDamaged = isDamaged
            try write()
            return wasDamaged
                ? "The list of photos that are only in the cloud was damaged. It was rebuilt with \(entries.count) photos; the "
                    + "damaged file is in .loupe/cloud."
                : nil
        }
    }

    private func write() throws {
        guard !isReadOnly else { throw CloudRecordsError.readOnly }
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        if isDamaged {
            let aside = directory.appendingPathComponent("manifest-damaged-\(UUID().uuidString).json")
            try fm.copyItem(at: manifestURL, to: aside)
        } else if let current = try? Data(contentsOf: manifestURL) {
            try Self.writeDurably(withoutDropped(current), to: previousURL)
        }
        try Self.writeDurably(try CloudManifest(photos: Array(entries.values)).encoded(), to: manifestURL)
        stamp = FileHash.stamp(manifestURL)
        isDamaged = false
        hasUnwrittenChanges = false
    }

    /// Entries are dropped once their files are back, or deleted for good. Recovering them would show the photos twice.
    private func withoutDropped(_ data: Data) throws -> Data {
        guard var manifest = try? CloudManifest(data: data), manifest.photos.contains(where: { entries[$0.id] == nil }) else { return data }
        manifest.photos.removeAll { entries[$0.id] == nil }
        return try manifest.encoded()
    }

    /// Through a temporary file that is on the disk before it takes the name, so there is always a whole one.
    static func writeDurably(_ data: Data, to url: URL) throws {
        let temp = url.deletingLastPathComponent().appendingPathComponent(".\(url.lastPathComponent)-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: temp) }
        try data.write(to: temp, options: .withoutOverwriting)
        let handle = try FileHandle(forWritingTo: temp)
        defer { try? handle.close() }
        if fcntl(handle.fileDescriptor, F_FULLFSYNC) != 0 { try handle.synchronize() }  // not every volume has it
        guard rename(temp.path, url.path) == 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        // The name too, as originals are removed on the strength of it.
        let folder = open(url.deletingLastPathComponent().path, O_RDONLY)
        guard folder >= 0 else { return }
        defer { Darwin.close(folder) }
        if fcntl(folder, F_FULLFSYNC) != 0 { fsync(folder) }
    }
}

/// The manifest as it was read from the disk (`CloudRecords.readBack`).
struct CloudManifestOnDisk: Sendable {
    fileprivate let url: URL
    fileprivate let stamp: (size: Int64, modified: Double)
    let entries: [String: CloudOriginal]

    /// Still the same file.
    var isCurrent: Bool { FileHash.stamp(url).map { $0 == stamp } ?? false }
}

// MARK: - The index's copy

extension LibraryIndex {
    /// Where a photo's preview is (`photo.cloudPreview`).
    public static func cloudPreviewURL(_ name: String, root: URL) -> URL { CloudRecords.previewURL(name, root: root) }

    func cloudEntries() throws -> [CloudOriginal] {
        try dbPool.read { try String.fetchAll($0, sql: "SELECT entry FROM cloud_only") }.compactMap(Self.cloudEntry)
    }

    func cloudEntry(id: String) throws -> CloudOriginal? {
        try dbPool.read { try String.fetchOne($0, sql: "SELECT entry FROM cloud_only WHERE id = ?", arguments: [id]) }
            .flatMap(Self.cloudEntry)
    }

    private static func cloudEntry(_ text: String) -> CloudOriginal? {
        (try? JSONDecoder().decode(CloudOriginal.self, from: Data(text.utf8))).flatMap { $0.isValid ? $0 : nil }
    }

    /// Replaces the entries with these ids (nil: all) by `entries`.
    func setCloudEntries(
        _ entries: [CloudOriginal], replacing ids: [String]?, alongside: (Database) throws -> Void = { _ in }
    ) throws {
        let encoder = JSONEncoder()
        let texts = try entries.map { String(decoding: try encoder.encode($0), as: UTF8.self) }
        try dbPool.write { db in
            if let ids {
                for id in ids { try db.execute(sql: "DELETE FROM cloud_only WHERE id = ?", arguments: [id]) }
            } else {
                try db.execute(sql: "DELETE FROM cloud_only")
            }
            for (entry, text) in zip(entries, texts) {
                try db.execute(sql: "INSERT INTO cloud_only(id, entry) VALUES (?, ?)", arguments: [entry.id, text])
                // A file being moved is protected at both places.
                for file in entry.files {
                    for cloudPath in [file.cloudPath] + (file.movedFrom.map { [$0] } ?? []) {
                        try db.execute(
                            sql: "INSERT INTO cloud_only_file(entryId, path, size, sha256, folder, cloudKey) VALUES (?, ?, ?, ?, ?, ?)",
                            arguments: [entry.id, file.path, file.size, file.sha256, entry.cloudFolder, CloudUploadPass.key(cloudPath)])
                    }
                }
            }
            try alongside(db)
        }
    }

    /// The uploads of files that moved without being here belong to their new places.
    func moveUploadRecords(_ moves: [(from: String, to: String)]) throws {
        try dbPool.write { db in
            for move in moves {
                try db.execute(
                    sql: "UPDATE OR REPLACE upload_state SET path = ? WHERE path = ?", arguments: [move.to, move.from])
            }
        }
    }

    /// Copies of originals that aren't on this Mac were moved in the upload folder. The cloud is asked again whether it
    /// has them. Older records of the new places are stale: nothing was there.
    static func moveCloudCopies(_ db: Database, inFolder folder: String, _ moves: [(from: String, to: String)]) throws {
        for move in moves {
            try db.execute(
                sql: "DELETE FROM upload_state WHERE folder = ? AND cloudPath = ?", arguments: [folder, move.to])
            try db.execute(
                sql: "UPDATE upload_state SET cloudPath = ?, confirmedAt = NULL WHERE folder = ? AND cloudPath = ?",
                arguments: [move.to, folder, move.from])
        }
    }

    /// Whether a file in the upload folder is the recorded copy of an original that isn't on this Mac.
    func isRecordedOriginal(_ cloudPath: String, inFolder folder: String) throws -> Bool {
        try dbPool.read {
            try Bool.fetchOne(
                $0, sql: "SELECT EXISTS (SELECT 1 FROM cloud_only_file WHERE folder = ? AND cloudKey = ?)",
                arguments: [folder, CloudUploadPass.key(cloudPath)]) ?? false
        }
    }

    /// The SHA-256s of the originals that are only in the cloud, by size, so an import knows them.
    public func cloudOnlyHashes() throws -> [Int64: Set<String>] {
        let rows = try dbPool.read { try GRDB.Row.fetchAll($0, sql: "SELECT size, sha256 FROM cloud_only_file") }
        return rows.reduce(into: [:]) { $0[$1["size"], default: []].insert($1["sha256"]) }
    }

    /// The file names recorded in a library folder (as `photo.folderPath`), which nothing else there may get.
    public func cloudOnlyNames(inFolder folder: String) throws -> [String] {
        let paths = try dbPool.read { try String.fetchAll($0, sql: "SELECT path FROM cloud_only_file") }
        return paths.map { $0 as NSString }
            .filter { $0.deletingLastPathComponent.precomposedStringWithCanonicalMapping == folder }.map(\.lastPathComponent)
    }
}
