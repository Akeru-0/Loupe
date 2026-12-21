import CoreGraphics
import Foundation
import GRDB
import LoupeCore

extension LibraryIndex {
    public func sections(
        for query: PhotoQuery, calendar: Calendar = .current, locale: Locale = .current, now: Date = .now
    ) throws -> [PhotoSection] {
        let rows = try dbPool.read { try Self.fetchRows(db: $0, query: query, now: now) }
        return Self.group(rows, by: query.scope == .imports ? .day : query.grouping, calendar: calendar, locale: locale)
    }

    /// Emits the current sections, then again after every change to the underlying tables.
    public func observeSections(for query: PhotoQuery) -> AsyncThrowingStream<[PhotoSection], Error> {
        let pool = dbPool
        let calendar = Calendar.current
        let locale = Locale.current
        return AsyncThrowingStream { continuation in
            let observation = ValueObservation.tracking { db in
                try Self.fetchRows(db: db, query: query, now: .now)
            }.removeDuplicates()
            let task = Task {
                do {
                    for try await rows in observation.values(in: pool) {
                        continuation.yield(Self.group(rows, by: query.scope == .imports ? .day : query.grouping, calendar: calendar, locale: locale))
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    public func allTags() throws -> [String] { try distinct("SELECT DISTINCT name FROM photo_tag ORDER BY name") }
    public func albumNames() throws -> Set<String> {
        Set(try distinct("SELECT DISTINCT name FROM photo_album"))
    }
    public func folderPaths() throws -> [String] { try distinct("SELECT DISTINCT folderPath FROM photo WHERE connectedFolder IS NULL ORDER BY folderPath") }
    /// Photos per folder path (NFC), counting only each folder's own photos.
    public func directMediaCounts() throws -> [String: Int] {
        try dbPool.read { db in
            var counts: [String: Int] = [:]
            for row in try GRDB.Row.fetchAll(db, sql: "SELECT folderPath, COUNT(*) AS n FROM photo WHERE connectedFolder IS NULL GROUP BY folderPath") {
                counts[row["folderPath"]] = row["n"]
            }
            return counts
        }
    }

    /// The album tree: the real folders under `root` (empty ones too; hidden, package and excluded folders
    /// skipped, as the scanner skips them) with this index's photo counts. Reads the disk: call off the main thread.
    public func albumTree(root: URL, settings: LibrarySettings) throws -> [AlbumNode] {
        let counts = try directMediaCounts()
        var folders: [FolderInfo] = []
        func walk(_ folder: URL, path: [String]) -> Bool {
            let urls = (try? FileManager.default.contentsOfDirectory(
                at: folder, includingPropertiesForKeys: [.isDirectoryKey, .isPackageKey], options: [.skipsHiddenFiles])) ?? []
            let subfolders = urls
                .filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true }
                .filter { !LoupeIndex.Scanner.ignores(folder: $0, settings: settings) }
            for url in subfolders {
                let components = path + [url.lastPathComponent]
                let key = components.joined(separator: "/").precomposedStringWithCanonicalMapping
                let hasSubfolders = walk(url, path: components)
                let isInCloud = FileManager.default.fileExists(atPath: url.appendingPathComponent(Library.cloudAlbumMarker).path)
                folders.append(FolderInfo(
                    path: key, directMediaCount: counts[key] ?? 0, hasSubfolders: hasSubfolders, isInCloud: isInCloud))
            }
            return !subfolders.isEmpty
        }
        _ = walk(root, path: [])
        return AlbumTree.build(folders)
    }

    public func cameras() throws -> [String] {
        try distinct("SELECT DISTINCT cameraModel FROM photo WHERE cameraModel IS NOT NULL ORDER BY cameraModel")
    }
    public func lenses() throws -> [String] {
        try distinct("SELECT DISTINCT lensModel FROM photo WHERE lensModel IS NOT NULL ORDER BY lensModel")
    }

    private func distinct(_ sql: String) throws -> [String] {
        try dbPool.read { try String.fetchAll($0, sql: sql) }
    }

    // MARK: SQL

    struct Row: Sendable, Equatable {
        var id: Int64
        var captureDate: Date?
        /// Imports: when the photo was imported, which its sections are by.
        var importedAt: Date? = nil
    }

    public static func escapeLike(_ s: String) -> String {
        s.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "%", with: "\\%")
            .replacingOccurrences(of: "_", with: "\\_")
    }

    /// WHERE condition on `p` for a media type. Videos and panoramas read the display version (Live Photos have a
    /// video version but their display version is an image); version pixel sizes are orientation-corrected.
    static func mediaTypeSQL(_ type: MediaType) -> String {
        switch type {
        case .raw: return "p.hasRaw = 1"
        case .videos:
            return "EXISTS (SELECT 1 FROM version v WHERE v.photoId = p.id AND v.isDisplay = 1 AND v.kind = 'video')"
        case .panoramas:
            return """
                EXISTS (SELECT 1 FROM version v WHERE v.photoId = p.id AND v.isDisplay = 1 AND v.kind != 'video' \
                AND v.pixelWidth > 0 AND v.pixelHeight > 0 \
                AND (v.pixelWidth >= 2 * v.pixelHeight OR v.pixelHeight >= 2 * v.pixelWidth))
                """
        }
    }

    /// A person or pet found in the library: a face group, how many photos show it, and its clearest face (the
    /// photo and where in it, 0…1 from the top left) for its picture.
    public struct FaceGroup: Equatable, Sendable, Identifiable {
        public var id: Int64
        /// `person`, `cat` or `dog`.
        public var kind: String
        public var photoCount: Int
        public var coverFaceID: Int64
        public var coverPhotoID: Int64
        public var coverBox: CGRect
        /// Given in People; nil until then.
        public var name: String?

        public init(
            id: Int64, kind: String, photoCount: Int, coverFaceID: Int64, coverPhotoID: Int64, coverBox: CGRect,
            name: String? = nil
        ) {
            self.name = name
            self.id = id
            self.kind = kind
            self.photoCount = photoCount
            self.coverFaceID = coverFaceID
            self.coverPhotoID = coverPhotoID
            self.coverBox = coverBox
        }
    }

    /// The groups People shows: seen in at least this many photos.
    public static let peopleMinPhotos = 2

    /// The face groups seen in at least `minPhotos` photos, the most photographed first.
    public func faceGroups(minPhotos: Int = LibraryIndex.peopleMinPhotos) throws -> [FaceGroup] {
        try dbPool.read { db in
            try GRDB.Row.fetchAll(
                db,
                sql: """
                    SELECT g.id, g.kind, g.photoCount, g.coverFaceId, g.name, f.photoId, f.x, f.y, f.w, f.h
                    FROM face_group g JOIN face f ON f.id = g.coverFaceId
                    WHERE g.photoCount >= ? ORDER BY g.photoCount DESC, g.id
                    """,
                arguments: [minPhotos]
            ).map {
                FaceGroup(
                    id: $0["id"], kind: $0["kind"], photoCount: $0["photoCount"], coverFaceID: $0["coverFaceId"],
                    coverPhotoID: $0["photoId"],
                    coverBox: CGRect(x: $0["x"] as Double, y: $0["y"] as Double, width: $0["w"] as Double, height: $0["h"] as Double),
                    name: $0["name"])
            }
        }
    }

    /// Photos whose last cloud upload failed (Unable to Upload is listed only while there are any).
    public func uploadFailurePhotoCount() throws -> Int {
        try dbPool.read { try Int.fetchOne($0, sql: "SELECT COUNT(DISTINCT photoId) FROM upload_failure") ?? 0 }
    }

    /// Whether any photo matches the media type (cheap: stops at the first).
    public func hasMedia(_ type: MediaType) throws -> Bool {
        try dbPool.read {
            try Bool.fetchOne(
                $0, sql: "SELECT EXISTS (SELECT 1 FROM photo p WHERE \(Self.mediaTypeSQL(type)) AND \(Self.inTimeline))") ?? false
        }
    }

    /// Whether each scope has any photo (cheap: stops at the first).
    public func hasPhotos(in scopes: [PhotoQuery.Scope]) throws -> [Bool] {
        try dbPool.read { db in
            try scopes.map { scope in
                let (sql, args) = Self.conditions(PhotoQuery(scope: scope), now: .now)
                return try Bool.fetchOne(
                    db, sql: "SELECT EXISTS (SELECT 1 FROM photo p WHERE \(sql))", arguments: StatementArguments(args)) ?? false
            }
        }
    }

    /// Imports: a version whose content was recorded as imported (matched through the hash cache, which keeps
    /// absolute paths; `library_meta` has the root).
    static let importedAt = """
        (SELECT MAX(r.importedAt) FROM version v \
        JOIN file_hash h ON h.path = (SELECT value FROM library_meta WHERE key = 'root') || '/' || v.path \
        JOIN import_record r ON r.sha256 = h.sha256 WHERE v.photoId = p.id)
        """

    /// Not a photo the library has too, or one of a connected folder that isn't shown in Library.
    private static let inTimeline = """
        (p.connectedFolder IS NULL OR (p.isInLibrary = 0 \
        AND p.connectedFolder IN (SELECT id FROM connected_folder WHERE showsInLibrary = 1)))
        """

    /// Which photos of connected folders a view may show. What the user marked shows wherever it is from; views about files
    /// in the library show none.
    private static func connectedSQL(_ scope: PhotoQuery.Scope) -> String {
        switch scope {
        case .all, .recentlyAdded, .mediaType, .edited, .people, .faceGroup, .smartAlbum: inTimeline
        case .favorites, .tag, .album, .hidden: "(p.connectedFolder IS NULL OR p.isInLibrary = 0)"
        case .connectedFolder: "p.connectedFolder IS NOT NULL"
        case .folder, .folderTree, .unsorted, .duplicates, .imports, .recentlyDeleted, .unableToUpload, .notInAlbum, .backedUp,
            .notBackedUp, .onlyInCloud, .keptOnThisMac, .leavingSoon: "p.connectedFolder IS NULL"
        }
    }

    /// Backed Up, as the grid's filled cloud says (`cloudStates`): originals only in the cloud, or every file confirmed in the
    /// upload folder as it is now, or found in a connected cloud folder. Arguments: the folder, the connected folders' ids.
    private static let isBackedUp = """
        (p.cloudID IS NOT NULL OR (EXISTS (SELECT 1 FROM version v WHERE v.photoId = p.id) \
        AND NOT EXISTS (SELECT 1 FROM version v LEFT JOIN upload_state u ON u.folder = ? AND u.path = v.path \
        WHERE v.photoId = p.id AND NOT (IFNULL(\(isInCloud), 0) OR \(isCoveredByConnected)))))
        """

    /// How many photos a scope has.
    public func photoCount(in scope: PhotoQuery.Scope) throws -> Int {
        try dbPool.read { db in
            let (sql, args) = Self.conditions(PhotoQuery(scope: scope), now: .now)
            return try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM photo p WHERE \(sql)", arguments: StatementArguments(args)) ?? 0
        }
    }

    /// The WHERE conditions on `p` for a query, and their arguments.
    private static func conditions(_ q: PhotoQuery, now: Date) -> (sql: String, args: [any DatabaseValueConvertible]) {
        var clauses: [String] = []
        var args: [any DatabaseValueConvertible] = []

        // Recently Deleted holds deleted photos, hidden ones too; everything else leaves them out, and hidden photos.
        let deleted = LibrarySettings.recentlyDeletedFolderName
        let inDeleted = "(p.folderPath = ? OR p.folderPath LIKE ? ESCAPE '\\')"
        clauses.append(q.scope == .recentlyDeleted ? inDeleted : "NOT " + inDeleted)
        args.append(contentsOf: [deleted, escapeLike(deleted) + "/%"])
        if q.scope != .recentlyDeleted { clauses.append(q.scope == .hidden ? "p.isHidden = 1" : "p.isHidden = 0") }
        clauses.append(connectedSQL(q.scope))
        switch q.scope {
        case .all, .hidden, .recentlyDeleted: break
        case .connectedFolder(let id):
            clauses.append("p.connectedFolder = ?")
            args.append(id)
        case .imports: clauses.append("\(importedAt) IS NOT NULL")
        case .unableToUpload: clauses.append("EXISTS (SELECT 1 FROM upload_failure f WHERE f.photoId = p.id)")
        case .people:
            clauses.append("""
                EXISTS (SELECT 1 FROM face f JOIN face_group g ON g.id = f.groupId \
                WHERE f.photoId = p.id AND g.photoCount >= ?)
                """)
            args.append(LibraryIndex.peopleMinPhotos)
        case .smartAlbum(let album):
            let (sql, smartArgs) = smartAlbumSQL(album, now: now)
            clauses.append(sql)
            args += smartArgs
        case .faceGroup(let id):
            clauses.append("EXISTS (SELECT 1 FROM face f WHERE f.photoId = p.id AND f.groupId = ?)")
            args.append(id)
        case .favorites: clauses.append("p.isFavorite = 1")
        case .recentlyAdded(let days):
            clauses.append("p.addedDate >= ?")
            args.append(now.addingTimeInterval(-Double(days) * 86400).timeIntervalSince1970)
        case .album(let name):
            clauses.append("EXISTS (SELECT 1 FROM photo_album a WHERE a.photoId = p.id AND a.name = ?)")
            args.append(name)
        case .tag(let name):
            clauses.append("EXISTS (SELECT 1 FROM photo_tag t WHERE t.photoId = p.id AND t.name = ?)")
            args.append(name)
        case .folder(let path):
            clauses.append("p.folderPath = ?")
            args.append(path.precomposedStringWithCanonicalMapping)
        case .unsorted:
            clauses.append("p.folderPath = ''")
        case .mediaType(let type):
            clauses.append(mediaTypeSQL(type))
        case .edited:
            clauses.append("p.lastEditedAt IS NOT NULL")
        case .duplicates:
            clauses.append("EXISTS (SELECT 1 FROM duplicate_member d WHERE d.photoId = p.id)")
        case .notInAlbum:
            let photos = LibrarySettings.photosFolderName
            clauses.append("(p.folderPath = '' OR p.folderPath = ? OR p.folderPath LIKE ? ESCAPE '\\')")
            args.append(contentsOf: [photos, escapeLike(photos) + "/%"])
        case .backedUp(let backup):
            clauses.append(isBackedUp)
            args.append(contentsOf: [backup.folder, jsonList(backup.covering)])
        case .notBackedUp(let backup):
            clauses.append("NOT " + isBackedUp)
            args.append(contentsOf: [backup.folder, jsonList(backup.covering)])
        case .onlyInCloud:
            clauses.append("p.cloudID IS NOT NULL")
        case .keptOnThisMac(let keeping):
            var kept = ["p.keepLocal = 1"]
            if keeping.favorites { kept.append("p.isFavorite = 1") }
            if keeping.edited {
                kept.append("p.hasLightCraftEdits = 1")
                kept.append("EXISTS (SELECT 1 FROM version e WHERE e.photoId = p.id AND e.kind = '\(VersionKind.edit.rawValue)')")
            }
            clauses.append("(" + kept.joined(separator: " OR ") + ")")
        case .leavingSoon(let entries):
            clauses.append("p.cloudID IN (SELECT value FROM json_each(?))")
            args.append(jsonList(entries))
        case .folderTree(let path):
            let key = path.precomposedStringWithCanonicalMapping
            clauses.append("(p.folderPath = ? OR p.folderPath LIKE ? ESCAPE '\\')")
            args.append(contentsOf: [key, escapeLike(key) + "/%"])
        }

        // Search: its filters as a smart album's rules, and each plain word anywhere below; with `|`, any one group.
        let groups = SearchFilters.groups(q.searchText).map { searchClauses($0, now: now) }
        if groups.count == 1 {
            clauses += groups[0].clauses
            args += groups[0].args
        } else if groups.count > 1 {
            let either = groups.map { "(" + $0.clauses.joined(separator: " AND ") + ")" }
            clauses.append("(" + either.joined(separator: " OR ") + ")")
            args += groups.flatMap(\.args)
        }
        if q.minRating > 0 {
            clauses.append("p.rating >= ?")
            args.append(q.minRating)
        }
        switch q.kind {
        case .any: break
        case .hasRaw: clauses.append("p.hasRaw = 1")
        case .withoutRaw: clauses.append("p.hasRaw = 0")
        case .videos: clauses.append("p.hasVideo = 1")
        case .lightCraftEdited: clauses.append("p.hasLightCraftEdits = 1")
        }
        if let camera = q.camera { clauses.append("p.cameraModel = ?"); args.append(camera) }
        if let lens = q.lens { clauses.append("p.lensModel = ?"); args.append(lens) }
        return (clauses.joined(separator: " AND "), args)
    }

    /// One search group: its filters as a smart album's rules, and each plain word anywhere it could be. All must match.
    private static func searchClauses(
        _ search: SearchFilters, now: Date
    ) -> (clauses: [String], args: [any DatabaseValueConvertible]) {
        var clauses: [String] = []
        var args: [any DatabaseValueConvertible] = []
        if !search.rules.isEmpty {
            let (sql, searchArgs) = smartAlbumSQL(SmartAlbum(name: "", rules: search.rules), now: now)
            clauses.append(sql)
            args += searchArgs
        }
        for text in search.words {
            let pattern = "%" + escapeLike(text.precomposedStringWithCanonicalMapping) + "%"
            clauses.append("""
                (p.stem LIKE ? ESCAPE '\\' OR (p.connectedFolder IS NULL AND p.folderPath LIKE ? ESCAPE '\\') \
                OR p.connectedFolder IN (SELECT id FROM connected_folder WHERE name LIKE ? ESCAPE '\\') \
                OR p.cameraModel LIKE ? ESCAPE '\\' OR p.lensModel LIKE ? ESCAPE '\\' \
                OR EXISTS (SELECT 1 FROM photo_tag t WHERE t.photoId = p.id AND t.name LIKE ? ESCAPE '\\') \
                OR EXISTS (SELECT 1 FROM photo_album a WHERE a.photoId = p.id AND a.name LIKE ? ESCAPE '\\'))
                """)
            args.append(contentsOf: Array(repeating: pattern, count: 7))
        }
        return (clauses, args)
    }

    static func fetchRows(db: Database, query q: PhotoQuery, now: Date) throws -> [Row] {
        let (conditions, args) = conditions(q, now: now)
        let dir = q.ascending ? "ASC" : "DESC"
        var order: String
        switch q.sort {
        case .captureDate: order = "p.captureDate IS NULL, p.captureDate \(dir)"
        case .added: order = "p.addedDate \(dir)"
        case .name: order = "p.stem COLLATE NOCASE \(dir), p.folderPath \(dir)"
        case .rating: order = "p.rating \(dir)"
        case .edited: order = "p.lastEditedAt IS NULL, p.lastEditedAt \(dir)"
        }
        let imports = q.scope == .imports
        if imports { order = "importedAt DESC, " + order }  // newest import first, then the chosen sort
        let columns = imports ? "p.id, p.captureDate, \(importedAt) AS importedAt" : "p.id, p.captureDate"
        let sql = "SELECT \(columns) FROM photo p WHERE \(conditions) ORDER BY \(order), p.id ASC"
        return try GRDB.Row.fetchAll(db, sql: sql, arguments: StatementArguments(args)).map {
            let t: Double? = $0["captureDate"]
            let imported: Double? = imports ? $0["importedAt"] : nil
            return Row(id: $0["id"], captureDate: t.map(Date.init(timeIntervalSince1970:)),
                       importedAt: imported.map(Date.init(timeIntervalSince1970:)))
        }
    }

    // MARK: Sections

    static func group(_ rows: [Row], by grouping: PhotoQuery.Grouping, calendar: Calendar, locale: Locale) -> [PhotoSection] {
        let ids = rows.map(\.id)
        if grouping == .none {
            return ids.isEmpty ? [] : [PhotoSection(id: "all", title: "", photoIDs: ids, captureDates: rows.map(\.captureDate))]
        }

        let formatter = DateFormatter()
        formatter.locale = locale
        formatter.calendar = calendar
        formatter.timeZone = calendar.timeZone
        switch grouping {
        case .day: formatter.setLocalizedDateFormatFromTemplate("EEEEdMMMMyyyy")
        case .month: formatter.setLocalizedDateFormatFromTemplate("MMMMyyyy")
        default: formatter.setLocalizedDateFormatFromTemplate("yyyy")
        }

        var sections: [PhotoSection] = []
        var indexByID: [String: Int] = [:]
        var undated: [Int64] = []
        for row in rows {
            // Imports are grouped by import day; everything else by capture date.
            guard let date = row.importedAt ?? row.captureDate else { undated.append(row.id); continue }
            let c = calendar.dateComponents([.year, .month, .day], from: date)
            let y = c.year ?? 0, m = c.month ?? 0, d = c.day ?? 0
            let id: String
            switch grouping {
            case .day: id = String(format: "%04d-%02d-%02d", y, m, d)
            case .month: id = String(format: "%04d-%02d", y, m)
            default: id = String(format: "%04d", y)
            }
            if let i = indexByID[id] {
                sections[i].photoIDs.append(row.id)
                sections[i].captureDates.append(row.captureDate)
            } else {
                indexByID[id] = sections.count
                sections.append(PhotoSection(
                    id: id, title: formatter.string(from: date), photoIDs: [row.id], captureDates: [row.captureDate]))
            }
        }
        if !undated.isEmpty {
            sections.append(PhotoSection(
                id: "undated", title: "Undated", photoIDs: undated, captureDates: Array(repeating: nil, count: undated.count)))
        }
        return sections
    }
}
