import Foundation
import GRDB
import LoupeCore

/// What could be only in the cloud under the keep rule. A count; nothing is removed here.
public struct CloudSavings: Equatable, Sendable {
    public var photos = 0
    /// Of their files in the library. Sidecars stay, and previews take some of it back.
    public var bytes: Int64 = 0

    public init(photos: Int = 0, bytes: Int64 = 0) {
        self.photos = photos
        self.bytes = bytes
    }
}

extension LibraryIndex {
    /// Counts the photos whose originals the keep rule would let go (`KeepRule`), as they are on disk now. `folder`: the
    /// upload folder's real path. Photos already only in the cloud don't count. Blocking: call off the main thread.
    public func cloudSavings(
        folder: String, days: Int, keeping: KeepRule.Choices = KeepRule.Choices(), root: URL, now: Date = Date()
    ) throws -> CloudSavings {
        try cloudSavings(folder: folder, days: days, keeping: keeping, root: root, now: now) {
            try? $0.resourceValues(forKeys: [.addedToDirectoryDateKey]).addedToDirectoryDate
        }
    }

    /// `addedToFolder`: when a file came into its folder. An old photo copied into the library keeps its old creation date.
    func cloudSavings(
        folder: String, days: Int, keeping: KeepRule.Choices = KeepRule.Choices(), root: URL, now: Date,
        addedToFolder: (URL) -> Date?
    ) throws -> CloudSavings {
        try removable(folder: folder, days: days, keeping: keeping, root: root, now: now, addedToFolder: addedToFolder).free
            .reduce(into: CloudSavings()) {
                $0.photos += 1
                $0.bytes += $1.bytes
            }
    }

    /// The photos the keep rule lets go, the oldest first, and how many it keeps for which reason. `ids`: only of these.
    /// `ignoringAge`: how old they are doesn't matter (Keep Only in Cloud). `keeping`: whether favorites and edited photos
    /// always stay.
    func removable(
        folder: String, days: Int, keeping: KeepRule.Choices = KeepRule.Choices(), root: URL, now: Date, among ids: [Int64]? = nil, ignoringAge: Bool = false,
        addedToFolder: (URL) -> Date? = { try? $0.resourceValues(forKeys: [.addedToDirectoryDateKey]).addedToDirectoryDate }
    ) throws -> (free: [(id: Int64, bytes: Int64)], kept: [KeepReason: Int]) {
        var free: [(id: Int64, bytes: Int64)] = []
        var kept: [KeepReason: Int] = [:]
        func reason(_ facts: KeepRule.Facts) -> KeepReason? {
            KeepRule.reason(ignoringAge ? facts.withoutAge : facts, days: days, now: now)
        }
        let list = ids.map(Self.jsonList)
        let (photos, versions) = try dbPool.read { db in
            let photos = try GRDB.Row.fetchAll(
                db, sql: """
                    SELECT p.*, \(Self.importedAt) AS importedAt FROM photo p WHERE p.cloudID IS NULL AND p.connectedFolder IS NULL \
                    \(list == nil ? "" : "AND p.id IN (SELECT value FROM json_each(?))") ORDER BY p.captureDate, p.id
                    """, arguments: list.map { [$0] } ?? [])
            // Uploaded as it is now, and confirmed.
            let versions = try GRDB.Row.fetchAll(
                db, sql: """
                    SELECT v.photoId, v.path, v.kind, v.size, v.modified, \(Self.isInCloud) AS isInCloud, u.downloadedAt FROM version v \
                    LEFT JOIN upload_state u ON u.folder = ? AND u.path = v.path \
                    \(list == nil ? "" : "WHERE v.photoId IN (SELECT value FROM json_each(?))")
                    """, arguments: [folder] + (list.map { [$0] } ?? []))
            return (photos, Dictionary(grouping: versions) { $0["photoId"] as Int64 })
        }
        for row in photos {
            let photo = try PhotoRecord(row: row)
            guard let files = photo.id.flatMap({ versions[$0] }) else { continue }
            // A sidecar that can't be read, or isn't yet.
            let isKnown = !photo.metadataUnknown && photo.legacySidecarFingerprint != Schema.rescanMarker
            // A sidecar per file (IMG_1.CR2.xmp) is another editor's.
            if isKnown, photo.legacySidecarFingerprint != nil {
                kept[.otherApp, default: 0] += 1
                continue
            }
            let isEdited = photo.hasLightCraftEdits || files.contains { $0["kind"] == VersionKind.edit.rawValue }
            var facts = KeepRule.Facts(
                isFavorite: isKnown ? keeping.favorites && photo.isFavorite : nil,
                isEdited: isKnown ? keeping.edited && isEdited : nil,
                takenAt: photo.captureDate,
                addedAt: max(photo.addedDate, (row["importedAt"] as Double?).map(Date.init(timeIntervalSince1970:)) ?? .distantPast),
                keepsLocal: isKnown ? photo.keepLocal : nil, isDeleted: Library.isDeleted(photo),
                isInCloud: files.allSatisfy { $0["isInCloud"] },
                downloadedAt: files.compactMap { $0["downloadedAt"] as Double? }.max().map(Date.init(timeIntervalSince1970:)))
            if let reason = reason(facts) {
                kept[reason, default: 0] += 1
                continue
            }
            // Only now the disk is asked.
            let urls = files.map { Library.url($0["path"], in: root) }
            facts.isInCloud = zip(files, urls).allSatisfy { file, url in
                guard let stamp = FileHash.stamp(url) else { return false }
                return stamp.size == file["size"] && abs(stamp.modified - (file["modified"] as Double)) < 0.001
            }
            // A volume that doesn't say when a file was added leaves that unknown.
            let added = urls.map(addedToFolder)
            facts.addedAt = added.contains(nil) ? nil : ([facts.addedAt] + added).compactMap { $0 }.max()
            if let reason = reason(facts) {
                kept[reason, default: 0] += 1
                continue
            }
            free.append((row["id"], files.reduce(0) { $0 + ($1["size"] as Int64) }))
        }
        return (free, kept)
    }

    /// Whether the cloud has version `v` as it is now, as upload record `u` says.
    static let isInCloud = "(u.confirmedAt IS NOT NULL AND u.size = v.size AND ABS(u.modified - v.modified) < 0.001)"
}

/// How many photos have originals that aren't on this Mac.
public struct CloudOnlyCount: Equatable, Sendable {
    public var photos = 0
    public var bytes: Int64 = 0

    public init() {}
}

extension LibraryIndex {
    public func cloudOnlyCount() throws -> CloudOnlyCount {
        try dbPool.read { db in
            var count = CloudOnlyCount()
            let row = try GRDB.Row.fetchOne(
                db, sql: """
                    SELECT COUNT(DISTINCT v.photoId) AS photos, IFNULL(SUM(v.size), 0) AS bytes FROM version v \
                    JOIN photo p ON p.id = v.photoId WHERE v.isCloudOnly = 1 AND p.connectedFolder IS NULL
                    """)
            if let row { (count.photos, count.bytes) = (row["photos"], row["bytes"]) }
            return count
        }
    }

    /// The photos with originals that aren't on this Mac; `wanted`: only those that should be: marked Keep on This Mac,
    /// and favorites and edited photos as the choices keep them. None from connected folders.
    public func cloudOnlyPhotos(wanted: KeepRule.Choices? = nil) throws -> [Int64] {
        var kept = ["keepLocal = 1"]
        if wanted?.favorites == true { kept.append("isFavorite = 1") }
        if wanted?.edited == true { kept.append("hasLightCraftEdits = 1 OR \(Self.hasEditVersion)") }
        return try dbPool.read { db in
            try Int64.fetchAll(
                db, sql: "SELECT id FROM photo WHERE cloudID IS NOT NULL AND connectedFolder IS NULL"
                    + (wanted == nil ? "" : " AND (\(kept.joined(separator: " OR ")))")
                    + " ORDER BY captureDate DESC")
        }
    }

    /// Of `ids`, the photos that stay on this Mac however old they are, as far as the index says, and the first reason:
    /// `.favorite` and `.edited` (as the choices say), `.otherApp`, `.recentlyDeleted`, `.markedKeep`. One query.
    public func staysAnyway(among ids: [Int64], _ keeping: KeepRule.Choices) throws -> [Int64: KeepReason] {
        guard !ids.isEmpty else { return [:] }
        let deleted = LibrarySettings.recentlyDeletedFolderName
        let rows = try dbPool.read { db in
            try GRDB.Row.fetchAll(
                db, sql: """
                    SELECT id, isFavorite, hasLightCraftEdits OR \(Self.hasEditVersion) AS isEdited, keepLocal, \
                    legacySidecarFingerprint IS NOT NULL AND legacySidecarFingerprint != ? AS hasOtherSidecar, \
                    folderPath = ? OR folderPath LIKE ? ESCAPE '\\' AS isDeleted \
                    FROM photo WHERE id IN (SELECT value FROM json_each(?))
                    """, arguments: [Schema.rescanMarker, deleted, Self.escapeLike(deleted) + "/%", Self.jsonList(ids)])
        }
        var kept: [Int64: KeepReason] = [:]
        for row in rows {
            let reason: KeepReason? =
                keeping.favorites && row["isFavorite"] ? .favorite
                : keeping.edited && row["isEdited"] ? .edited
                : row["hasOtherSidecar"] ? .otherApp
                : row["isDeleted"] ? .recentlyDeleted
                : row["keepLocal"] ? .markedKeep : nil
            if let reason { kept[row["id"]] = reason }
        }
        return kept
    }

    /// Of `ids`, those that aren't in the index (any more).
    public func missing(among ids: [Int64]) throws -> Set<Int64> {
        guard !ids.isEmpty else { return [] }
        let found = try dbPool.read {
            try Int64.fetchAll($0, sql: "SELECT id FROM photo WHERE id IN (SELECT value FROM json_each(?))", arguments: [Self.jsonList(ids)])
        }
        return Set(ids).subtracting(found)
    }

    /// The keys (`PhotoRecord.key`) of `ids`, to find the photos again in another index.
    public func keys(of ids: [Int64]) throws -> [String] {
        guard !ids.isEmpty else { return [] }
        return try dbPool.read {
            try String.fetchAll(
                $0, sql: "SELECT CASE WHEN folderPath = '' THEN stem ELSE folderPath || '/' || stem END FROM photo "
                    + "WHERE id IN (SELECT value FROM json_each(?)) ORDER BY id", arguments: [Self.jsonList(ids)])
        }
    }

    /// SQL: `photo` has an edited version.
    private static let hasEditVersion =
        "EXISTS (SELECT 1 FROM version e WHERE e.photoId = photo.id AND e.kind = '\(VersionKind.edit.rawValue)')"

    /// Of `ids`, the photos in connected folders that the library has too, and whether its files are on this Mac (going by
    /// their sizes).
    public func connectedInLibrary(among ids: [Int64]) throws -> [Int64: Bool] {
        guard !ids.isEmpty else { return [:] }
        return try dbPool.read { db in
            let rows = try GRDB.Row.fetchAll(db, sql: """
                SELECT id, NOT EXISTS (SELECT 1 FROM version c WHERE c.photoId = photo.id AND NOT EXISTS (
                    SELECT 1 FROM version l JOIN photo lp ON lp.id = l.photoId
                    WHERE l.size = c.size AND l.isCloudOnly = 0 AND lp.connectedFolder IS NULL)) AS isHere
                FROM photo WHERE connectedFolder IS NOT NULL AND isInLibrary = 1 AND id IN (SELECT value FROM json_each(?))
                """, arguments: [Self.jsonList(ids)])
            return Dictionary(rows.map { ($0["id"], $0["isHere"]) }, uniquingKeysWith: { a, _ in a })
        }
    }

    /// Of these library files, the ones with the content of a file in one of `folders` (connected cloud folders, by id),
    /// which is their copy in the cloud. Only files whose size matches one there are read.
    func coveredByConnected(_ files: [(path: String, size: Int64)], root: URL, folders: Set<String>) throws -> Set<String> {
        guard !folders.isEmpty else { return [] }
        let there = try dbPool.read { db in
            try GRDB.Row.fetchAll(db, sql: """
                SELECT DISTINCT c.size, c.sha256 FROM version c JOIN photo p ON p.id = c.photoId
                WHERE c.sha256 IS NOT NULL AND p.connectedFolder IN (SELECT value FROM json_each(?))
                """, arguments: [Self.jsonList(folders.sorted())])
        }
        let hashes = Dictionary(grouping: there, by: { $0["size"] as Int64 }).mapValues { Set($0.map { $0["sha256"] as String }) }
        var covered: Set<String> = []
        for file in files {
            guard let wanted = hashes[file.size],
                let sha = try cachedSHA256(of: Library.url(file.path, in: root), hasher: { try FileHash.sha256(of: $0) }),
                wanted.contains(sha)
            else { continue }
            covered.insert(file.path)
        }
        return covered
    }

    /// SQL: version `v` is a library file whose content is in one of the connected folders given as a JSON list (its hash
    /// must be known already).
    static let isCoveredByConnected = """
        EXISTS (SELECT 1 FROM file_hash h JOIN version c ON c.size = v.size AND c.sha256 = h.sha256 \
        JOIN photo cp ON cp.id = c.photoId AND cp.connectedFolder IN (SELECT value FROM json_each(?)) \
        WHERE h.path = (SELECT value FROM library_meta WHERE key = 'root') || '/' || v.path \
        AND h.size = v.size AND ABS(h.modified - v.modified) < 0.001)
        """

    /// Of `ids`, those with originals that aren't on this Mac; also ones in connected folders.
    public func cloudOnly(among ids: [Int64]) throws -> [Int64] {
        guard !ids.isEmpty else { return [] }
        return try dbPool.read {
            try Int64.fetchAll(
                $0, sql: "SELECT id FROM photo WHERE cloudID IS NOT NULL AND id IN (SELECT value FROM json_each(?))",
                arguments: [Self.jsonList(ids)])
        }
    }
}
