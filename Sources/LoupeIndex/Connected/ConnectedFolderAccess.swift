import CoreGraphics
import Foundation
import LoupeCore
import LoupeMedia

/// The only code that touches files in a connected folder, and the only one that knows where they are. It lists them,
/// asks for their pictures and copies them out. It writes and deletes nothing there. It makes a file online-only again
/// that Loupe's own reading downloaded, and moves a file out into a cloud album when asked (`moveOut`).
struct ConnectedFolderAccess: Sendable {
    let folder: ConnectedFolder
    var provider: any CloudProvider = SystemCloudProvider()

    func url(_ path: String) -> URL { Library.url(path, in: folder.url) }

    // MARK: - Listing

    struct Listing: Sendable {
        /// By folder, relative to the connected one; their URLs are `path`s under `base`, which isn't the connected folder.
        var files: [String: [MediaFile]] = [:]
        /// Folders that couldn't be listed (relative; everything below them is unknown too).
        var unreadable: [String] = []
        var count: Int { files.values.reduce(0) { $0 + $1.count } }
    }

    /// Every photo and video, by name, size and dates; no file is opened. Nil if the folder isn't available. `base`: what
    /// the listed files' URLs start with.
    func list(base: URL) -> Listing? {
        guard !folder.isCloud || provider.tracksUploads(folder.url) else { return nil }
        var listing = Listing()
        var waiting = [(url: folder.url, path: "", depth: 0)]
        while let (url, path, depth) = waiting.popLast() {
            if Task.isCancelled { return nil }
            guard let items = Self.contents(url), !isPlaceholder(url) else {
                if path.isEmpty { return nil }
                listing.unreadable.append(path)
                continue
            }
            var found: [MediaFile] = []
            for item in items {
                autoreleasepool {
                    guard let values = try? item.resourceValues(forKeys: Self.keys) else { return }
                    let relative = path.isEmpty ? item.lastPathComponent : path + "/" + item.lastPathComponent
                    if values.isDirectory == true {
                        if values.isPackage != true, depth < 32 { waiting.append((item, relative, depth + 1)) }
                    } else if values.isRegularFile == true, MediaClassifier.baseKind(forExtension: item.pathExtension) != nil,
                        let stamp = FileHash.stamp(item)
                    {
                        let modified = Date(timeIntervalSince1970: stamp.modified)
                        found.append(MediaFile(
                            url: Library.url(relative, in: base), size: stamp.size, modified: modified,
                            created: values.creationDate ?? modified))
                    }
                }
            }
            if !found.isEmpty { listing.files[path] = found }
        }
        return listing
    }

    private static let keys: Set<URLResourceKey> = [.isDirectoryKey, .isPackageKey, .isRegularFileKey, .creationDateKey]

    private static func contents(_ url: URL) -> [URL]? {
        try? FileManager.default.contentsOfDirectory(
            at: url, includingPropertiesForKeys: Array(keys), options: [.skipsHiddenFiles])
    }

    /// A folder whose content the cloud hasn't delivered: what it lists isn't all of it.
    private func isPlaceholder(_ url: URL) -> Bool { provider.isOnlineOnly(url) }

    // MARK: - Pictures and originals

    /// The cloud's picture of a file. `wasDownloaded`: it downloaded the original for it; the file is online-only again.
    func picture(
        of path: String, expected: MediaFile, source: any CloudPreviewSource, timeout: Duration
    ) async -> (image: CGImage?, wasDownloaded: Bool) {
        let file = url(path)
        guard isSame(file, as: expected) else { return (nil, false) }
        let wasOnlineOnly = provider.isOnlineOnly(file)
        if wasOnlineOnly { Self.activity.beginPicture(of: file.path) }
        let image = await Self.first(within: timeout) { await source.picture(of: file, maxPixelSize: Self.previewPixelSize) }
        // A download of Loupe's own meanwhile isn't the picture's doing, and cleans up after itself.
        let wasAlone = wasOnlineOnly && Self.activity.endPicture(of: file.path)
        let wasDownloaded = wasAlone && !provider.isOnlineOnly(file)
        if wasDownloaded { await makeOnlineOnlyAgain(file, expected: expected) }
        return (image, wasDownloaded)
    }

    /// As large as Nextcloud makes them.
    static let previewPixelSize = 2048

    /// Copies a file's content out to `destination`.
    func download(
        _ path: String, expected: MediaFile, to destination: URL, progress: @escaping @Sendable (Double) -> Void
    ) async throws {
        let file = url(path)
        guard isSame(file, as: expected) else { throw CloudOriginalError.unavailable }
        let wasOnlineOnly = Self.activity.beginDownload(of: file.path) || provider.isOnlineOnly(file)
        defer { Self.activity.endDownload(of: file.path) }
        let copied: Result<Void, any Error>
        do {
            try await provider.download(file, to: destination, timeout: .seconds(30 + Double(expected.size) / CloudUploadLimits().slowestUpload),
                progress: progress)
            copied = .success(())
        } catch { copied = .failure(error) }
        // Cancelled or failed, it may be here all the same.
        if wasOnlineOnly, !provider.isOnlineOnly(file) { await makeOnlineOnlyAgain(file, expected: expected) }
        try copied.get()
        guard isSame(file, as: expected), FileHash.stamp(destination)?.size == expected.size
        else { throw CloudOriginalError.unavailable }
    }

    /// Whether files can be moved out into `folder`: both are in the same cloud, so a move is a rename on the server.
    func canMoveOut(to folder: URL) -> Bool {
        self.folder.isCloud && provider.tracksUploads(folder) && provider.isSameCloud(self.folder.url, folder)
    }

    /// Moves a file out of the folder to `target`, in the same cloud (`canMoveOut`): only a rename, never a copy, never
    /// over another file, and only if it is still the file that was listed. Its content isn't read.
    func moveOut(_ path: String, expected: MediaFile, to target: URL) throws {
        let file = url(path)
        guard isSame(file, as: expected) else { throw CloudOriginalError.unavailable }
        guard renamex_np(file.path, target.path, UInt32(RENAME_EXCL)) == 0 else {
            if errno == EEXIST { throw CloudOriginalError.nameTaken(target.lastPathComponent) }
            throw POSIXError(.init(rawValue: errno) ?? .EIO)
        }
    }

    private static let activity = Activity()

    /// What Loupe is doing with files right now, by path: a picture and a download of one file can overlap when its photo
    /// is opened.
    private final class Activity: @unchecked Sendable {
        private let lock = NSLock()
        /// Pictures being asked for of files that were online-only, and those a download overlapped.
        private var pictures: [String: Int] = [:]
        private var overlapped: Set<String> = []
        private var downloads: [String: Int] = [:]

        func beginPicture(of path: String) {
            lock.withLock {
                pictures[path, default: 0] += 1
                if downloads[path] != nil { overlapped.insert(path) }
            }
        }

        /// Whether no download of the file overlapped.
        func endPicture(of path: String) -> Bool {
            lock.withLock {
                let wasAlone = !overlapped.contains(path)
                pictures[path] = pictures[path].flatMap { $0 > 1 ? $0 - 1 : nil }
                if pictures[path] == nil { overlapped.remove(path) }
                return wasAlone
            }
        }

        /// Whether the file was online-only when a picture still being made was asked for.
        func beginDownload(of path: String) -> Bool {
            lock.withLock {
                downloads[path, default: 0] += 1
                guard pictures[path] != nil else { return false }
                overlapped.insert(path)
                return true
            }
        }

        func endDownload(of path: String) {
            lock.withLock { downloads[path] = downloads[path].flatMap { $0 > 1 ? $0 - 1 : nil } }
        }
    }

    private func isSame(_ file: URL, as expected: MediaFile) -> Bool {
        guard let stamp = FileHash.stamp(file) else { return false }
        return stamp.size == expected.size && CloudUploadPass.sameTime(stamp.modified, expected.modified.timeIntervalSince1970)
    }

    /// The only change Loupe makes in a connected folder. Only called for a file that was online-only before Loupe read it;
    /// only if it is still the same file, and the cloud has it.
    private func makeOnlineOnlyAgain(_ file: URL, expected: MediaFile) async {
        for attempt in 1...3 {
            guard isSame(file, as: expected), provider.isUploaded(file) else { return }
            if (try? provider.evict(file)) != nil { return }
            if attempt < 3 { try? await Task.sleep(for: .seconds(1)) }
        }
    }

    /// The picture, or nil after `timeout`, even if what makes it never returns.
    private static func first(within timeout: Duration, _ make: @escaping @Sendable () async -> CGImage?) async -> CGImage? {
        let (results, continuation) = AsyncStream.makeStream(of: CGImage?.self)
        let work = Task { continuation.yield(await make()) }
        let timer = Task {
            try await Task.sleep(for: timeout)
            continuation.yield(nil)
        }
        defer {
            work.cancel()
            timer.cancel()
        }
        for await result in results { return result }
        return nil
    }
}
