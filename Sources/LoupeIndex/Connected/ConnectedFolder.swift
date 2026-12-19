import Foundation
import GRDB
import LoupeCore

/// A cloud folder something else fills, such as a phone, whose photos Loupe shows without having them on this Mac. An
/// entry of `.loupe/connected/folders.json`; it stays there when the folder is disconnected, so its settings come back.
public struct ConnectedFolder: DurableRecord, Identifiable {
    /// A UUID. Its photos are known under it (`PhotoRecord.connectedFolder`).
    public var id: String
    /// The real path.
    public var path: String
    public var name: String
    /// Whether its photos are in Library, not only in its own sidebar item.
    public var showsInLibrary: Bool
    var isConnected = true
    /// macOS reported it as a cloud's folder. If it doesn't any more, the cloud is gone, not the photos.
    public internal(set) var isCloud: Bool
    /// Since when it looks as if most of its photos were gone (seconds since 1970). See `Library.scanConnectedFolder`.
    var doubtedSince: Double?
    /// The kinds of file (by extension) the cloud downloads just to make a preview: they get none.
    public internal(set) var costlyKinds: [String] = []
    /// The icon the user chose; nil: guessed from the name.
    public var icon: Icon?

    var recordID: String { id }
    /// Its icon's SF Symbol.
    public var symbol: String { (icon ?? Icon.guess(fromName: name)).symbol }
    public var url: URL { URL(fileURLWithPath: path, isDirectory: true) }

    /// What `photo.locationId` says for its photos.
    static func locationID(_ id: String) -> String { "connected:" + id }
}

extension ConnectedFolder {
    /// What a connected folder's photos come from, shown in the sidebar and on its photos.
    public enum Icon: String, Codable, CaseIterable, Sendable {
        case iphone, ipad, camera, mac, folder, cloud

        public var symbol: String { self == .mac ? "macbook" : rawValue }

        public var title: String {
            switch self {
            case .iphone: "iPhone"
            case .ipad: "iPad"
            case .camera: "Camera"
            case .mac: "Mac"
            case .folder: "Folder"
            case .cloud: "Cloud"
            }
        }

        /// The icon a folder's name suggests: "iPad Pro" an iPad, "GoPro" a camera, "Phone" an iPhone, "Mac mini" a Mac.
        public static func guess(fromName name: String) -> Icon {
            let name = name.lowercased()
            if name.contains("ipad") { return .ipad }
            if ["camera", "gopro", "dslr", "canon", "nikon", "sony", "fuji"].contains(where: name.contains) { return .camera }
            if name.contains("phone") { return .iphone }  // also "iphone"
            if name.contains(/\bmac\b/) { return .mac }
            return .folder
        }
    }
}

/// How a connected folder looked when Loupe last listed it.
public enum ConnectedFolderState: Equatable, Sendable {
    case notListedYet
    case available
    /// Not there, or it can't be listed: the photos known so far are shown.
    case unavailable
    /// It lists so much less than before that the photos are kept for a day.
    case doubted
}

public enum ConnectedFolderError: LocalizedError, Equatable {
    case notFound
    /// Inside, or around, a folder Loupe uses: its name in a sentence.
    case overlaps(String)
    case readOnly
    /// What can't be done to a photo in a connected folder.
    case notPossible(String)

    public var errorDescription: String? {
        switch self {
        case .notFound: "The folder isn't there."
        case .overlaps(let other): "The folder is inside \(other), or contains it. Choose a separate folder."
        case .readOnly:
            "The settings of connected folders can't be changed: a newer version of Loupe wrote them, or the file can't be read."
        case .notPossible(let name): "\(name) is in a connected folder, where Loupe changes nothing. Copy it to the library first."
        }
    }
}

/// What Loupe keeps about a photo in a connected folder: what the user gave it, and what downloading it taught.
struct ConnectedPhoto: DurableRecord {
    struct File: Codable, Equatable, Sendable {
        var name: String
        /// Of the file this was learned from. Only as long as both are the same is it still that one.
        var size: Int64
        var modified: Double
        var sha256: String
        var pixelWidth: Int?
        var pixelHeight: Int?
        var duration: Double?

        func isAbout(_ file: MediaFile) -> Bool {
            size == file.size && abs(modified - file.modified.timeIntervalSince1970) < 0.001
        }
    }

    /// Its path in the folder without extension (`Library.connectedKey`), so a photo that returns is the same one.
    var key: String
    var metadata = CloudOriginal.Metadata(PhotoMetadata())
    var files: [File] = []
    var captureDate: Double?
    var cameraModel: String?
    var lensModel: String?

    var recordID: String { key }
    var isEmpty: Bool { files.isEmpty && metadata == .init(PhotoMetadata()) }
}

/// The date in names like `19-10-16 11-16-34 0188` or `2019-10-16 11.16.34`, as phones name their uploads; also
/// `IMG_20191016_111634`. Taken as this Mac's time. Nil unless it is a real date that isn't in the future.
func captureDate(fromName stem: String, now: Date = Date(), calendar: Calendar = Calendar(identifier: .gregorian)) -> Date? {
    let patterns = [
        /^(\d{4}|\d{2})-(\d{2})-(\d{2})[ _](\d{2})[-.](\d{2})[-.](\d{2})(?!\d)/,
        /^(?:[A-Za-z]+_)?(\d{4})(\d{2})(\d{2})_(\d{2})(\d{2})(\d{2})(?!\d)/,
    ]
    for pattern in patterns {
        guard let match = stem.firstMatch(of: pattern)?.output else { continue }
        let parts = [match.1, match.2, match.3, match.4, match.5, match.6].compactMap { Int($0) }
        let wanted = DateComponents(
            year: match.1.count == 2 ? 2000 + parts[0] : parts[0], month: parts[1], day: parts[2], hour: parts[3],
            minute: parts[4], second: parts[5])
        // `isValidDate` is false for a time skipped in spring; such a photo is from just after it.
        guard (1...12).contains(parts[1]), parts[3] < 24, parts[4] < 60, parts[5] < 60, parts[2] >= 1,
            let month = calendar.date(from: DateComponents(year: wanted.year, month: wanted.month)),
            let days = calendar.range(of: .day, in: .month, for: month), days.contains(parts[2]),
            let date = calendar.date(from: wanted), date < now.addingTimeInterval(86400), wanted.year! >= 1970
        else { continue }
        return date
    }
    return nil
}

/// The files in `.loupe/connected`.
final class ConnectedStore: @unchecked Sendable {
    let folders: DurableRecords<ConnectedFolder>
    private let index: LibraryIndex
    private let root: URL
    private let lock = NSLock()
    private var photos: [String: DurableRecords<ConnectedPhoto>] = [:]

    init(index: LibraryIndex, root: URL) {
        (self.index, self.root) = (index, root)
        folders = DurableRecords(
            url: Self.directory(in: root).appendingPathComponent("folders.json"), index: index, store: "connected")
    }

    static let path = ".loupe/connected"
    static func directory(in root: URL) -> URL { Library.url(path, in: root) }

    /// Where the copies of a folder's originals are, root-relative. Its photos' `version.path`s start with it.
    static func originals(_ id: String) -> String { "\(path)/\(id)/originals" }

    func connected() -> [ConnectedFolder] { folders.all().filter(\.isConnected) }

    func photos(of id: String) -> DurableRecords<ConnectedPhoto> {
        lock.withLock {
            if let known = photos[id] { return known }
            let new = DurableRecords<ConnectedPhoto>(
                url: Self.directory(in: root).appendingPathComponent(id, isDirectory: true).appendingPathComponent("photos.json"),
                index: index, store: "connected:" + id)
            photos[id] = new
            return new
        }
    }

    /// Queries read the folders from the index; photos of a folder that isn't connected go.
    func updateIndex() throws {
        let folders = connected()
        try index.dbPool.write { db in
            let known = try Row.fetchAll(db, sql: "SELECT id, name, showsInLibrary, symbol FROM connected_folder ORDER BY rowid")
                .map { [$0["id"] as String, $0["name"] as String, String($0["showsInLibrary"] as Bool), $0["symbol"] as String? ?? ""] }
            guard known != folders.map({ [$0.id, $0.name, String($0.showsInLibrary), $0.symbol] }) else { return }
            try db.execute(sql: "DELETE FROM connected_folder")
            for folder in folders {
                try db.execute(
                    sql: "INSERT INTO connected_folder(id, name, showsInLibrary, symbol) VALUES (?, ?, ?, ?)",
                    arguments: [folder.id, folder.name, folder.showsInLibrary, folder.symbol])
            }
            try db.execute(
                sql: "DELETE FROM photo WHERE connectedFolder IS NOT NULL AND connectedFolder NOT IN (SELECT id FROM connected_folder)")
        }
    }
}

extension LibraryIndex {
    /// The connected folders, in the order they were added, with their icons' SF Symbols.
    public func connectedFolders() throws -> [(id: String, name: String, symbol: String)] {
        try dbPool.read {
            try GRDB.Row.fetchAll($0, sql: "SELECT id, name, symbol FROM connected_folder ORDER BY rowid")
                .map { ($0["id"], $0["name"], $0["symbol"] ?? ConnectedFolder.Icon.folder.symbol) }
        }
    }

    /// Of `ids`, the photos in connected folders.
    public func connected(among ids: [Int64]) throws -> Set<Int64> {
        guard !ids.isEmpty else { return [] }
        return try dbPool.read {
            try Set(Int64.fetchAll(
                $0, sql: "SELECT id FROM photo WHERE connectedFolder IS NOT NULL AND id IN (SELECT value FROM json_each(?))",
                arguments: [Self.jsonList(ids)]))
        }
    }
}
