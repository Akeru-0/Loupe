import Foundation
import LoupeCore

/// A photo with files that are only in the cloud: an entry of `.loupe/cloud/manifest.json`. All Loupe knows about
/// those files until they are downloaded, so it has everything the grid, sorting and search need.
public struct CloudOriginal: Codable, Equatable, Sendable, Identifiable {
    public struct File: Codable, Equatable, Sendable {
        /// Where the file belongs in the library, root-relative.
        public var path: String
        public var kind: VersionKind
        public var size: Int64
        /// Seconds since 1970, as the file had them.
        public var modified: Double
        public var created: Double
        /// Empty if it isn't known: a phone's photo moved into a cloud album without being downloaded.
        public var sha256: String
        /// Where it is in the upload folder, and what that copy looks like there.
        public var cloudPath: String
        public var cloudSize: Int64
        public var cloudModified: Double
        /// Whether Loupe made the copy, and when the cloud confirmed it (as in `upload_state`).
        public var isOurs: Bool
        public var confirmedAt: Double?
        /// With the file's own orientation, without the photo's rotation.
        public var pixelWidth: Int?
        public var pixelHeight: Int?
        public var duration: Double?
        /// Where it was in the upload folder while Loupe moves it to `cloudPath`. Until the move is written down as done,
        /// the file is at one of the two.
        public var movedFrom: String?
    }

    /// The photo's metadata, for one without a sidecar.
    public struct Metadata: Codable, Equatable, Sendable {
        var rating = 0
        var tags: [String] = []
        var albums: [String] = []
        var isFavorite = false
        var isHidden = false
        var hasLightCraftEdits = false
        var keepsLocal = false
        var orientation: Int?

        init(_ m: PhotoMetadata) {
            (rating, tags, albums, isFavorite) = (m.rating, m.tags, m.albums, m.isFavorite)
            (isHidden, hasLightCraftEdits, keepsLocal, orientation) = (m.isHidden, m.hasLightCraftEdits, m.keepsLocal, m.orientation)
        }

        var value: PhotoMetadata {
            PhotoMetadata(
                rating: rating, tags: tags, albums: albums, isFavorite: isFavorite, isHidden: isHidden,
                hasLightCraftEdits: hasLightCraftEdits, orientation: orientation, keepsLocal: keepsLocal)
        }
    }

    /// A UUID. The preview is named after it.
    public var id: String
    /// The upload folder's real path.
    public var cloudFolder: String
    /// The preview's file name in `.loupe/cloud/previews`.
    public var preview: String
    public var captureDate: Double?
    public var cameraModel: String?
    public var lensModel: String?
    /// The own orientation of the file the sidecar describes (`PhotoGroup.orientationBase`).
    public var baseOrientation: Int?
    public var metadata: Metadata
    /// Every version of the photo, all in one folder.
    public var files: [File]

    /// The photo's folder, root-relative, as `photo.folderPath` has it.
    var folder: String {
        (files[0].path as NSString).deletingLastPathComponent.precomposedStringWithCanonicalMapping
    }

    /// Downloads write to the paths in here, so an entry that points out of the library (or the cloud folder) is none.
    var isValid: Bool {
        func isSafe(_ path: String) -> Bool {
            let parts = path.split(separator: "/", omittingEmptySubsequences: false)
            return !parts.isEmpty && parts.allSatisfy { !$0.isEmpty && !$0.hasPrefix(".") && !$0.contains("\0") }
        }
        return UUID(uuidString: id) != nil && cloudFolder.hasPrefix("/") && isSafe(preview) && !preview.contains("/")
            && !files.isEmpty
            && files.allSatisfy {
                isSafe($0.path) && isSafe($0.cloudPath) && $0.movedFrom.map(isSafe) ?? true && $0.size >= 0
                    && ($0.sha256.count == 64 || $0.sha256.isEmpty)
            }
            && Set(files.map { ($0.path as NSString).deletingLastPathComponent }).count == 1
    }
}

/// `manifest.json`. Entries that can't be read are left out one by one and counted.
struct CloudManifest {
    static let currentVersion = 1
    var version = currentVersion
    var photos: [CloudOriginal] = []
    var unreadable = 0

    init(photos: [CloudOriginal]) { self.photos = photos }

    init(data: Data) throws {
        struct Lossy: Decodable {
            var entry: CloudOriginal?
            init(from decoder: any Decoder) throws {
                entry = (try? CloudOriginal(from: decoder)).flatMap { $0.isValid ? $0 : nil }
            }
        }
        struct Stored: Decodable {
            var version: Int
            var photos: [Lossy]
        }
        let stored = try JSONDecoder().decode(Stored.self, from: data)
        version = stored.version
        photos = stored.photos.compactMap(\.entry)
        unreadable = stored.photos.count - photos.count
    }

    func encoded() throws -> Data {
        struct Stored: Encodable {
            var version: Int
            var photos: [CloudOriginal]
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(Stored(version: Self.currentVersion, photos: photos.sorted { $0.id < $1.id }))
    }
}
