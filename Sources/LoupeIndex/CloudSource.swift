import Foundation
import GRDB
import LoupeCore

/// Where an original is that isn't on this Mac.
public struct CloudSource: Sendable {
    /// In the cloud's folder on this Mac, where it is online-only.
    public var url: URL
    /// What the file there must have to be the original.
    public var size: Int64
    public var modified: Date
    /// A smaller picture of it, with the file's own orientation and without its location. Nil if there can't be one.
    public var preview: URL?
    /// Of the original's long side. Nil while unknown.
    public var pixels: Int?

    public init(url: URL, size: Int64, modified: Date, preview: URL? = nil, pixels: Int? = nil) {
        (self.url, self.size, self.modified, self.preview, self.pixels) = (url, size, modified, preview, pixels)
    }
}

extension Library {
    /// For those of the library's `files` that are only in the cloud, or in a connected folder: where they are there.
    public nonisolated func cloudSources(of files: [URL]) throws -> [URL: CloudSource] {
        let root = location.rootURL
        let urls = Dictionary(files.map { (LoupeIndex.Scanner.relative($0, root: root), $0) }) { first, _ in first }
        let found: [(version: VersionRecord, photo: PhotoRecord)] = try index.dbPool.read { db in
            try urls.keys.compactMap { path in
                guard let version = try VersionRecord.fetchOne(
                    db, sql: "SELECT * FROM version WHERE path = ? AND isCloudOnly = 1", arguments: [path]),
                    let photo = try PhotoRecord.fetchOne(db, sql: "SELECT * FROM photo WHERE id = ?", arguments: [version.photoId])
                else { return nil }
                return (version, photo)
            }
        }
        let recorded = Dictionary(cloud.entries(withFiles: found.map(\.version.path)).flatMap { entry in
            entry.files.map { (CloudRecords.key($0.path), MissingOriginal(cloudFolder: entry.cloudFolder, file: $0)) }
        }) { first, _ in first }
        var sources: [URL: CloudSource] = [:]
        for (version, photo) in found {
            var source: CloudSource
            if let id = photo.connectedFolder {
                guard let folder = connected.folders.entry(id), folder.isConnected else { continue }
                source = CloudSource(
                    url: Self.url(Self.pathInFolder(version.path, id), in: folder.url), size: version.size, modified: version.modified)
            } else if let original = recorded[CloudRecords.key(version.path)] {
                source = CloudSource(
                    url: original.cloudURL, size: original.file.size,
                    modified: Date(timeIntervalSince1970: original.file.cloudModified))
            } else { continue }
            if version.isDisplay { source.preview = photo.cloudPreview.map { CloudRecords.previewURL($0, root: root) } }
            if let width = version.pixelWidth, let height = version.pixelHeight { source.pixels = max(width, height) }
            sources[urls[version.path]!] = source
        }
        return sources
    }
}

extension LibraryIndex {
    public func photoID(of file: URL, root: URL) throws -> Int64? {
        let path = LoupeIndex.Scanner.relative(file, root: root)
        return try dbPool.read { try Int64.fetchOne($0, sql: "SELECT photoId FROM version WHERE path = ?", arguments: [path]) }
    }
}
