import Foundation
import GRDB
import LoupeCore

/// What a grid cell shows for one photo.
public struct CellInfo: Hashable, Sendable {
    public var id: Int64
    public var displayFile: MediaFile
    public var displayKind: VersionKind
    public var rating: Int
    public var isFavorite: Bool
    /// Edited in LightCraft, or with an edited version.
    public var isEdited: Bool
    /// The photo's extra turn on top of the display file's own orientation (`PhotoRecord.rotation`).
    public var rotation: Int?
    /// Bottom-left labels: the photo's kinds ("RAW", "JPG", "LIVE") or a video's duration.
    public var badges: [String]
    /// Set when `displayFile` is only in the cloud: the preview to show instead. Its size is -1 when it is missing.
    public var preview: MediaFile?
    public var cloudState: CloudState
    /// The connected cloud folder it is in (`PhotoRecord.connectedFolder`).
    public var connectedFolder: String?
    /// That folder's icon (`ConnectedFolder.symbol`).
    public var connectedSymbol: String?

    /// What to make the picture from: `displayFile`, or the preview, which is a still even for a video.
    public var imageFile: MediaFile { preview ?? displayFile }
    public var imageKind: VersionKind { preview == nil ? displayKind : .image }
    /// For the preview of a video or Live Photo, which doesn't turn, nil.
    public var imageRotation: Int? { preview != nil && (displayKind == .video || displayKind == .live) ? nil : rotation }

    public init(
        id: Int64, displayFile: MediaFile, displayKind: VersionKind, rating: Int, isFavorite: Bool,
        isEdited: Bool, rotation: Int? = nil, badges: [String], preview: MediaFile? = nil,
        cloudState: CloudState = .none, connectedFolder: String? = nil, connectedSymbol: String? = nil
    ) {
        self.id = id
        self.displayFile = displayFile
        self.displayKind = displayKind
        self.rating = rating
        self.isFavorite = isFavorite
        self.isEdited = isEdited
        self.rotation = rotation
        self.badges = badges
        self.preview = preview
        self.cloudState = cloudState
        self.connectedFolder = connectedFolder
        self.connectedSymbol = connectedSymbol
    }

    /// A video shows its duration. Otherwise the kinds, except that a lone still format (just a JPEG) shows nothing
    /// and a Live Photo shows LIVE instead of its still's format.
    static func badges(versions: [VersionRecord], display: VersionRecord) -> [String] {
        if display.kind == .video { return display.duration.map { [formatDuration($0)] } ?? [] }
        let kinds = Set(versions.map(\.kind))
        var labels: [String] = []
        var stills = 0
        if kinds.contains(.raw) { labels.append("RAW") }
        if kinds.contains(.live) {
            labels.append("LIVE")
        } else {
            for kind in [VersionKind.jpeg, .heic, .image] {
                guard let v = versions.first(where: { $0.kind == kind }) else { continue }
                stills += 1
                switch kind {
                case .jpeg: labels.append("JPG")
                case .heic: labels.append("HEIC")
                default: labels.append((v.path as NSString).pathExtension.uppercased())
                }
            }
        }
        return labels.count == 1 && stills == 1 ? [] : labels
    }

    /// "0:12", "12:05", "1:02:03".
    static func formatDuration(_ seconds: Double) -> String {
        let total = max(0, Int(seconds.rounded()))
        let h = total / 3600, m = total % 3600 / 60, s = total % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%d:%02d", m, s)
    }
}

extension LibraryIndex {
    /// Cell contents for `ids` in one query. Ids without a photo (or without versions) are left out. `cloudFolder`: the
    /// upload folder's real path; `covering`: connected cloud folders, by id, whose files count as copies in the cloud.
    public func cellInfo(ids: [Int64], root: URL, cloudFolder: String? = nil, covering: [String] = []) throws -> [Int64: CellInfo] {
        guard !ids.isEmpty else { return [:] }
        let (photos, versions, states) = try dbPool.read { db in
            let list = Self.jsonList(ids)
            let photos = try GRDB.Row.fetchAll(db, sql: """
                SELECT id, rating, isFavorite, hasLightCraftEdits, rotation, cloudPreview, connectedFolder,
                    (SELECT symbol FROM connected_folder c WHERE c.id = photo.connectedFolder) AS connectedSymbol FROM photo
                WHERE id IN (SELECT value FROM json_each(?))
                """, arguments: [list])
            let versions = try VersionRecord.fetchAll(db, sql: """
                SELECT * FROM version WHERE photoId IN (SELECT value FROM json_each(?)) ORDER BY photoId, id
                """, arguments: [list])
            return (photos, versions, try Self.cloudStates(db, list: list, folder: cloudFolder, covering: covering))
        }
        let byPhoto = Dictionary(grouping: versions, by: \.photoId)
        var result: [Int64: CellInfo] = [:]
        result.reserveCapacity(photos.count)
        for row in photos {
            let id: Int64 = row["id"]
            guard let vs = byPhoto[id], let display = vs.first(where: \.isDisplay) ?? vs.first else { continue }
            result[id] = CellInfo(
                id: id,
                displayFile: MediaFile(url: display.url(in: root), size: display.size, modified: display.modified,
                                       created: display.modified),
                displayKind: display.kind, rating: row["rating"], isFavorite: row["isFavorite"],
                isEdited: row["hasLightCraftEdits"] || vs.contains { $0.kind == .edit }, rotation: row["rotation"], badges: CellInfo.badges(versions: vs, display: display),
                preview: display.isCloudOnly ? Self.preview(row["cloudPreview"], root: root) : nil, cloudState: states[id] ?? .none,
                connectedFolder: row["connectedFolder"], connectedSymbol: row["connectedSymbol"])
        }
        return result
    }

    /// The file to draw for a version: its own, or the photo's preview if it is only in the cloud, which is a still even
    /// for a video. With it the rotation to draw it with.
    public static func picture(of version: VersionRecord, in photo: PhotoRecord, root: URL) -> (file: MediaFile, kind: VersionKind, rotation: Int?) {
        guard version.isCloudOnly else {
            let file = MediaFile(url: version.url(in: root), size: version.size, modified: version.modified, created: version.modified)
            return (file, version.kind, photo.rotation)
        }
        let isMotion = version.kind == .video || version.kind == .live
        return (preview(photo.cloudPreview, root: root), .image, isMotion ? nil : photo.rotation)
    }

    private static func preview(_ name: String?, root: URL) -> MediaFile {
        let url = cloudPreviewURL(name ?? "none", root: root)
        let stamp = FileHash.stamp(url)
        let modified = Date(timeIntervalSince1970: stamp?.modified ?? 0)
        return MediaFile(url: url, size: stamp?.size ?? -1, modified: modified, created: modified)
    }

    /// Where the originals of `ids` are; photos that are only here are left out.
    public func cloudStates(ids: [Int64], folder: String?, covering: [String] = []) throws -> [Int64: CloudState] {
        try dbPool.read { try Self.cloudStates($0, list: Self.jsonList(ids), folder: folder, covering: covering) }
    }

    private static func cloudStates(_ db: Database, list: String, folder: String?, covering: [String]) throws -> [Int64: CloudState] {
        let rows = try GRDB.Row.fetchAll(db, sql: """
            SELECT v.photoId, MAX(v.isCloudOnly) AS isOnly, MIN(IFNULL(\(isInCloud), 0) OR \(isCoveredByConnected)) AS isIn FROM version v \
            LEFT JOIN upload_state u ON u.folder = ? AND u.path = v.path \
            WHERE v.photoId IN (SELECT value FROM json_each(?)) GROUP BY v.photoId
            """, arguments: [jsonList(covering), folder, list])
        return rows.reduce(into: [:]) { states, row in
            if row["isOnly"] { states[row["photoId"]] = .onlyInCloud } else if row["isIn"] { states[row["photoId"]] = .inCloud }
        }
    }

    /// The photos (in `ids` order) and their versions, for running actions on a selection.
    public func actionSelection(ids: [Int64], root: URL) throws -> ActionSelection {
        guard !ids.isEmpty else { return ActionSelection(photos: [], versions: [:], root: root) }
        let (photos, versions) = try dbPool.read { db in
            let list = Self.jsonList(ids)
            let photos = try PhotoRecord.fetchAll(
                db, sql: "SELECT * FROM photo WHERE id IN (SELECT value FROM json_each(?))", arguments: [list])
            let versions = try VersionRecord.fetchAll(db, sql: """
                SELECT * FROM version WHERE photoId IN (SELECT value FROM json_each(?)) ORDER BY photoId, id
                """, arguments: [list])
            return (photos, versions)
        }
        let byID = Dictionary(photos.compactMap { p in p.id.map { ($0, p) } }, uniquingKeysWith: { a, _ in a })
        var seen: Set<Int64> = []
        let ordered = ids.compactMap { id in seen.insert(id).inserted ? byID[id] : nil }
        return ActionSelection(photos: ordered, versions: Dictionary(grouping: versions, by: \.photoId), root: root)
    }

    /// One bound JSON array instead of one parameter per id (no SQLite variable limit, one statement).
    static func jsonList(_ ids: [Int64]) -> String {
        "[" + ids.map(String.init).joined(separator: ",") + "]"
    }

    static func jsonList(_ strings: [String]) -> String {
        String(decoding: (try? JSONEncoder().encode(strings)) ?? Data("[]".utf8), as: UTF8.self)
    }
}

/// What the toolbar's action buttons need to know about a photo: whether it is a favorite and what it shows.
public struct ActionFlags: Hashable, Sendable {
    public var isFavorite: Bool
    /// The display version's kind (the first version's without one); nil when the photo has no versions.
    public var displayKind: VersionKind?

    public init(isFavorite: Bool, displayKind: VersionKind?) {
        self.isFavorite = isFavorite
        self.displayKind = displayKind
    }
}

extension LibraryIndex {
    /// `ActionFlags` for `ids` in one query; unknown ids are left out.
    public func actionFlags(ids: [Int64]) throws -> [Int64: ActionFlags] {
        guard !ids.isEmpty else { return [:] }
        let rows = try dbPool.read { db in
            try GRDB.Row.fetchAll(db, sql: """
                SELECT p.id, p.isFavorite,
                    (SELECT v.kind FROM version v WHERE v.photoId = p.id ORDER BY v.isDisplay DESC, v.id LIMIT 1) AS kind
                FROM photo p WHERE p.id IN (SELECT value FROM json_each(?))
                """, arguments: [Self.jsonList(ids)])
        }
        var result: [Int64: ActionFlags] = [:]
        result.reserveCapacity(rows.count)
        for row in rows {
            let kind: String? = row["kind"]
            result[row["id"]] = ActionFlags(isFavorite: row["isFavorite"], displayKind: kind.flatMap(VersionKind.init))
        }
        return result
    }
}
