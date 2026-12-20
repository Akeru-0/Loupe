import Foundation

/// What a cloud upload asks about the folder it copies to. Tests use a fake one.
public protocol CloudProvider: Sendable {
    /// Whether the folder's own app reports uploads and can make files online-only. Not so for a NAS or plain folder.
    func tracksUploads(_ folder: URL) -> Bool
    func isUploaded(_ file: URL) -> Bool
    /// Why the folder's app can't upload the file now, as it says; nil if it reports nothing.
    func uploadError(_ file: URL) -> String?
    /// Makes the file online-only: its space is freed, and reading it downloads it again.
    func evict(_ file: URL) throws
    /// Free bytes on the folder's volume; nil if the volume doesn't say.
    func freeSpace(at folder: URL) -> Int64?
    /// Whether reading the file would download it.
    func isOnlineOnly(_ file: URL) -> Bool
    /// Copies the file's content to `destination`, where nothing is yet, downloading it first if it is online-only.
    /// `progress` gets the part downloaded (0...1), and only if the cloud really tells. Throws if it isn't done in time.
    func download(
        _ file: URL, to destination: URL, timeout: Duration, progress: @escaping @Sendable (Double) -> Void
    ) async throws
    /// Whether both folders are in the same cloud (one File Provider domain on one volume), so that renaming a file from
    /// one into the other is a move on the server: nothing is uploaded or downloaded.
    func isSameCloud(_ a: URL, _ b: URL) -> Bool
    /// The names in a folder of the upload folder. In a File Provider folder each listing may ask the server, so a
    /// backup pass lists as few as it can (`CloudUploadPass`).
    func contents(ofFolder folder: URL) throws -> [String]
}

extension CloudProvider {
    public func isOnlineOnly(_ file: URL) -> Bool { false }

    public func uploadError(_ file: URL) -> String? { nil }

    public func contents(ofFolder folder: URL) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: folder.path)
    }

    public func isSameCloud(_ a: URL, _ b: URL) -> Bool {
        guard let domain = Self.cloudDomain(of: a), domain == Self.cloudDomain(of: b) else { return false }
        var sa = stat(), sb = stat()
        return stat(a.path, &sa) == 0 && stat(b.path, &sb) == 0 && sa.st_dev == sb.st_dev
    }

    /// The folder a File Provider domain keeps on this Mac (`~/Library/CloudStorage/<domain>`, or an iCloud Drive
    /// container in `~/Library/Mobile Documents`), by the real path; nil for a folder in none.
    static func cloudDomain(of url: URL) -> String? {
        guard let real = realpath(url.path, nil) else { return nil }
        defer { free(real) }
        let parts = URL(fileURLWithPath: String(cString: real)).pathComponents
        for (i, part) in parts.enumerated() where i > 0 && i + 1 < parts.count && parts[i - 1] == "Library" {
            if part == "CloudStorage" || part == "Mobile Documents" { return parts[...(i + 1)].joined(separator: "/") }
        }
        return nil
    }

    public func download(
        _ file: URL, to destination: URL, timeout: Duration, progress: @escaping @Sendable (Double) -> Void
    ) async throws { try Self.copyContent(of: file, to: destination) }

    /// Only the bytes: tags and other attributes of the cloud's copy are from when it was made.
    static func copyContent(of file: URL, to destination: URL) throws {
        guard copyfile(file.path, destination.path, nil, copyfile_flags_t(COPYFILE_DATA | COPYFILE_EXCL)) == 0
        else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
    }
}

/// iCloud Drive and File Provider folders (Nextcloud, Proton Drive, Dropbox…), as macOS reports them.
public struct SystemCloudProvider: CloudProvider {
    public init() {}

    public func tracksUploads(_ folder: URL) -> Bool { values(folder, .isUbiquitousItemKey)?.isUbiquitousItem == true }

    /// An upload error doesn't count either way: iCloud reports one for a moment after every copy.
    public func isUploaded(_ file: URL) -> Bool {
        values(file, .ubiquitousItemIsUploadedKey)?.ubiquitousItemIsUploaded == true
    }

    /// The error's text with its domain and code: "… (NSFileProviderErrorDomain -2005)".
    public func uploadError(_ file: URL) -> String? {
        guard let error = values(file, .ubiquitousItemUploadingErrorKey)?.ubiquitousItemUploadingError else { return nil }
        let nsError = error as NSError
        return "\(nsError.localizedDescription) (\(nsError.domain) \(nsError.code))"
    }

    public func evict(_ file: URL) throws { try FileManager.default.evictUbiquitousItem(at: file) }

    public func freeSpace(at folder: URL) -> Int64? {
        values(folder, .volumeAvailableCapacityKey)?.volumeAvailableCapacity.map(Int64.init)
    }

    public func isOnlineOnly(_ file: URL) -> Bool {
        var st = stat()
        return stat(file.path, &st) == 0 && st.st_flags & UInt32(SF_DATALESS) != 0
    }

    /// A coordinated read: the folder's app downloads the file, and nothing writes it meanwhile.
    public func download(
        _ file: URL, to destination: URL, timeout: Duration, progress: @escaping @Sendable (Double) -> Void
    ) async throws {
        let read = CoordinatedCopy(file: file, destination: destination)
        let watch = await DownloadWatch(file: file, progress: progress)
        let timer = Task {
            try await Task.sleep(for: timeout)
            read.finish(.failure(CocoaError(.ubiquitousFileUnavailable)))
        }
        defer {
            timer.cancel()
            Task { @MainActor in watch.stop() }
        }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { read.start($0) }
        } onCancel: {
            read.finish(.failure(CancellationError()))
        }
    }

    /// A URL keeps the values it has read, so each question uses a new one.
    private func values(_ url: URL, _ key: URLResourceKey) -> URLResourceValues? {
        try? URL(fileURLWithPath: url.path).resourceValues(forKeys: [key])
    }
}

/// One coordinated read that copies the file. It ends once: copied, failed, timed out or cancelled.
private final class CoordinatedCopy: @unchecked Sendable {
    private let file: URL, destination: URL
    private let coordinator = NSFileCoordinator()
    private let queue = OperationQueue()
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Void, any Error>?
    private var result: Result<Void, any Error>?

    init(file: URL, destination: URL) {
        self.file = file
        self.destination = destination
    }

    func start(_ continuation: CheckedContinuation<Void, any Error>) {
        let early: Result<Void, any Error>? = lock.withLock {
            if result == nil { self.continuation = continuation }
            return result
        }
        if let early { return continuation.resume(with: early) }
        let intent = NSFileAccessIntent.readingIntent(with: file)
        coordinator.coordinate(with: [intent], queue: queue) { [self] error in
            if let error {
                finish(.failure(error))
                return
            }
            guard lock.withLock({ result == nil }) else { return }
            let copied = Result { try SystemCloudProvider.copyContent(of: intent.url, to: destination) }
            // Too late: nobody waits for it, or removes it.
            if !finish(copied) { try? FileManager.default.removeItem(at: destination) }
        }
    }

    @discardableResult func finish(_ result: Result<Void, any Error>) -> Bool {
        let waiting: CheckedContinuation<Void, any Error>?? = lock.withLock {
            guard self.result == nil else { return nil }
            self.result = result
            defer { continuation = nil }
            return .some(continuation)
        }
        guard let waiting else { return false }
        if case .failure = result { coordinator.cancel() }
        waiting?.resume(with: result)
        return true
    }
}

/// Follows the progress another process publishes for a file, as Finder does. Whether a cloud's app (or macOS for it)
/// publishes one for its downloads isn't documented; without one nothing is reported.
@MainActor private final class DownloadWatch {
    private var subscriber: Any?
    private let observed = Observed()

    private final class Observed: @unchecked Sendable {
        private let lock = NSLock()
        private var observation: NSKeyValueObservation?
        func set(_ new: NSKeyValueObservation?) { lock.withLock { observation = new } }
    }

    init(file: URL, progress: @escaping @Sendable (Double) -> Void) {
        let observed = observed
        subscriber = Progress.addSubscriber(forFileURL: file) { published in
            guard published.fileOperationKind != .uploading else { return nil }
            observed.set(published.observe(\.fractionCompleted, options: [.initial, .new]) { published, _ in
                guard !published.isIndeterminate, published.totalUnitCount > 0 else { return }
                progress(min(max(published.fractionCompleted, 0), 1))
            })
            return { observed.set(nil) }
        }
    }

    func stop() {
        if let subscriber { Progress.removeSubscriber(subscriber) }
        subscriber = nil
        observed.set(nil)
    }
}
