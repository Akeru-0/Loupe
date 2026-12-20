import Foundation
import GRDB
import LoupeCore

public struct CloudUploadReport: Sendable, Equatable {
    /// Files copied this pass (new or changed since their last upload).
    public var uploaded = 0
    /// Files whose upload failed this pass; they are listed in Unable to Upload.
    public var failed = 0
    /// Files in the library (versions and sidecars, Recently Deleted left out).
    public var total = 0
    /// The first failure's reason, for the settings.
    public var firstFailure: String?
    /// Why the pass stopped early; the next one continues where it stopped.
    public var paused: CloudUploadPause?
    /// Files the cloud couldn't upload even when sent again (`CloudUploadLimits.maxResends`); counted in `failed` too.
    public var givenUp = 0
    /// The first refusal to make a copy online-only: error domains and codes, no path. Not a failure.
    public var evictionRefusal: String?
    /// Loupe's confirmed copies that are still on this Mac; later passes try them again.
    public var notEvicted = 0

    public init() {}
}

public enum CloudUploadPause: Error, Sendable {
    case lowDiskSpace
    /// The folder's app hasn't confirmed an upload for a long time: closed, offline, or the cloud is full.
    case noConfirmation
}

public struct CloudUploadProgress: Sendable, Equatable {
    public var done: Int
    public var total: Int
    /// Waiting for the folder's app to confirm what was copied.
    public var isWaiting: Bool
    /// When this pass last copied a file or had one confirmed.
    public var lastProgress: Date?
    /// Copies the cloud can't upload that are being sent again.
    public var stuck = 0

    public init(done: Int, total: Int, isWaiting: Bool = false) {
        self.done = done
        self.total = total
        self.isWaiting = isWaiting
    }
}

public struct CloudUploadLimits: Sendable {
    /// At most this much is copied but not yet confirmed; one larger file may go alone.
    public var maxBytes: Int64 = 1_000_000_000
    public var maxFiles = 200
    /// Kept free on the upload folder's volume.
    public var reserve: Int64 = 10_000_000_000
    /// Without a confirmation for this long, the pass pauses. A large file gets the time it needs at `slowestUpload`.
    public var stallTimeout: Duration = .seconds(600)
    /// Bytes per second.
    public var slowestUpload: Double = 250_000
    /// A copy the cloud reports an upload error for this long is stuck, and is sent again: removed and copied anew.
    /// One without an error is stuck after three times this, plus three times what its size needs at `slowestUpload`,
    /// while the cloud confirms other files.
    public var stuckAfter: Duration = .seconds(600)
    /// How often a stuck copy is sent again before it is listed under Unable to Upload.
    public var maxResends = 3
    public var pollInterval: Duration = .seconds(2)
    /// Between tries to make copies online-only that were refused.
    public var evictionRetryDelay: Duration = .seconds(5)
    /// Temp files an interrupted pass left are removed after this many seconds.
    public var staleTempAge: TimeInterval = 86_400
    /// Seconds between full checks of the upload folder (`CloudUploadPass.checkEverything`); other passes look only at
    /// the folders of files that are new or changed.
    public var fullCheckInterval: TimeInterval = 3 * 86_400

    public init() {}
}

public enum CloudUploadError: LocalizedError {
    case folderUnavailable(URL)
    case folderOverlapsLibrary(URL)
    case copyMismatch(String)

    /// The folder may come back: its drive isn't connected, or its app isn't running.
    public var isFolderUnavailable: Bool { if case .folderUnavailable = self { true } else { false } }

    public var errorDescription: String? {
        switch self {
        case .folderUnavailable(let url):
            return "The upload folder \(url.path) isn't available. Is the drive connected and the sync app installed?"
        case .folderOverlapsLibrary(let url):
            return "The upload folder \(url.path) can't be inside the library, or contain it."
        case .copyMismatch(let name):
            return "The uploaded copy of \(name) didn't match the original."
        }
    }
}

/// The upload speed the user allows. It may change during a pass.
public final class CloudUploadSpeed: @unchecked Sendable {
    private let lock = NSLock()
    private var limit: Double?

    public init(bytesPerSecond: Double?) { limit = bytesPerSecond }

    /// nil: no limit.
    public var bytesPerSecond: Double? {
        get { lock.withLock { limit } }
        set { lock.withLock { limit = newValue } }
    }
}

/// The time a pass goes by. It doesn't run while the Mac sleeps. Tests use a fake one.
struct CloudUploadTime: Sendable {
    var now: @Sendable () -> Duration
    var sleep: @Sendable (Duration) async throws -> Void

    static func system() -> CloudUploadTime {
        let clock = SuspendingClock(), start = clock.now
        return CloudUploadTime(now: { clock.now - start }, sleep: { try await Task.sleep(for: $0) })
    }
}

/// Uploads the library to the cloud through a folder a sync app uploads (iCloud Drive, Nextcloud, Dropbox, a mounted
/// NAS share): every file, sidecars too, is copied there under the same root-relative path, via a temp name and
/// verified by SHA-256 before it gets its own. What was copied is remembered per upload folder by size and modification
/// time (`upload_state`), so a pass copies only new and changed files; failures are recorded per file
/// (`upload_failure`, which Unable to Upload lists) and retried by the next pass.
///
/// Where the folder's app confirms uploads, only a batch is copied ahead of them, and Loupe's confirmed copies are made
/// online-only, so a library larger than the free space fits. A file Loupe didn't put there is never replaced: the photo
/// goes next to it as "IMG_1 (2).jpg". A photo kept from a connected cloud folder (the phone's) isn't
/// copied while that folder has it: it is in the cloud already. Its sidecar is. Nothing is ever deleted from the folder: removing a photo here leaves its upload
/// in place. A file moved in the library takes Loupe's copy of it along (`CloudUploadPass.takeCopyAlong`).
///
/// The folder's app does the uploading, so a speed limit spaces out the copies.
public final class CloudUploader: Sendable {
    private let index: LibraryIndex
    private let root: URL
    private let destination: URL
    private let provider: any CloudProvider
    private let limits: CloudUploadLimits
    private let speed: CloudUploadSpeed
    private let time: CloudUploadTime
    /// Connected cloud folders, by id: a library file with the content of one of their files isn't copied again.
    private let covering: Set<String>
    /// Called when a copy was moved and isn't recorded yet (tests).
    private let onMove: @Sendable (CloudMoveStep) -> Void
    private let activity: CloudActivity

    public convenience init(
        index: LibraryIndex, root: URL, destination: URL, provider: any CloudProvider = SystemCloudProvider(),
        limits: CloudUploadLimits = CloudUploadLimits(), speed: CloudUploadSpeed = CloudUploadSpeed(bytesPerSecond: nil),
        covering: Set<String> = [], activity: CloudActivity = .none
    ) {
        self.init(
            index: index, root: root, destination: destination, provider: provider, limits: limits, speed: speed,
            time: .system(), covering: covering, activity: activity)
    }

    init(
        index: LibraryIndex, root: URL, destination: URL, provider: any CloudProvider, limits: CloudUploadLimits,
        speed: CloudUploadSpeed, time: CloudUploadTime, covering: Set<String> = [],
        onMove: @escaping @Sendable (CloudMoveStep) -> Void = { _ in }, activity: CloudActivity = .none
    ) {
        self.activity = activity
        self.onMove = onMove
        self.covering = covering
        self.speed = speed
        self.time = time
        self.index = index
        self.root = root
        self.destination = destination
        self.provider = provider
        self.limits = limits
    }

    /// Throws only for an unusable folder (nothing is recorded per file then) or cancellation. Runs off the caller's
    /// actor.
    @concurrent public func run(
        progress: @escaping @Sendable (CloudUploadProgress) -> Void = { _ in }
    ) async throws -> CloudUploadReport {
        do {
            let folder = try checkDestination()
            return try await CloudUploadPass(
                index: index, root: root, destination: destination, folder: folder, provider: provider, limits: limits,
                speed: speed, time: time, covering: covering, onMove: onMove, activity: activity, progress: progress
            ).run()
        } catch {
            switch error {
            case is CancellationError: activity.info(.upload, "Pass stopped")
            case CloudUploadError.folderUnavailable: activity.error(.upload, "Pass ended: the upload folder isn't available")
            case CloudUploadError.folderOverlapsLibrary:
                activity.error(.upload, "Pass ended: the upload folder can't be inside the library, or contain it")
            default: activity.error(.upload, "Pass ended: \(error.localizedDescription)")
            }
            throw error
        }
    }

    /// The folder's real path.
    private func checkDestination() throws -> String {
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: destination.path, isDirectory: &isDir), isDir.boolValue,
            let dest = Self.realPath(destination), let lib = Self.realPath(root)
        else { throw CloudUploadError.folderUnavailable(destination) }
        // Copies inside the library would be indexed (and uploaded again); a library inside it would upload itself.
        if dest == lib || dest.hasPrefix(lib + "/") || lib.hasPrefix(dest + "/") {
            throw CloudUploadError.folderOverlapsLibrary(destination)
        }
        return dest
    }

    /// What `upload_state` calls an upload folder: its real path, or its path while it isn't there.
    public static func recordedPath(of folder: URL) -> String { realPath(folder) ?? folder.path }

    private static func realPath(_ url: URL) -> String? {
        guard let p = realpath(url.path, nil) else { return nil }
        defer { free(p) }
        return String(cString: p)
    }
}

extension LibraryIndex {
    /// When the upload folder (as `CloudUploader.recordedPath`) last had a full check; nil if it never had one.
    public func lastFullCheck(ofFolder folder: String) throws -> Date? {
        try dbPool.read {
            try String.fetchOne($0, sql: "SELECT value FROM library_meta WHERE key = ?", arguments: ["fullCheck:" + folder])
        }.flatMap(Double.init).map(Date.init(timeIntervalSince1970:))
    }

    /// nil: the next pass to that folder is a full check.
    public func setLastFullCheck(_ date: Date?, ofFolder folder: String) throws {
        try dbPool.write { db in
            if let date {
                try db.execute(
                    sql: "INSERT OR REPLACE INTO library_meta(key, value) VALUES (?, ?)",
                    arguments: ["fullCheck:" + folder, String(date.timeIntervalSince1970)])
            } else {
                try db.execute(sql: "DELETE FROM library_meta WHERE key = ?", arguments: ["fullCheck:" + folder])
            }
        }
    }

    /// Retry Upload: copies the cloud couldn't upload even when sent again, and that Unable to Upload lists, get their
    /// tries again.
    public func retryGivenUpUploads() throws {
        try dbPool.write {
            try $0.execute(sql: "UPDATE upload_state SET resends = 0 WHERE resends > 0 AND path IN (SELECT path FROM upload_failure)")
        }
    }
}
