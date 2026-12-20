import Foundation
import GRDB
import Testing
import LoupeCore
import LoupeTestSupport
@testable import LoupeIndex

/// A cloud in a temp folder whose answers the test sets. Online-only is only remembered, so the folder can be copied.
final class RemovalCloud: CloudProvider, @unchecked Sendable {
    private let lock = NSLock()
    private var online: Set<String> = []
    private var _notUploaded: Set<String> = []
    private var _downloads: [String] = []
    private var _tracks = true, _isOffline = false, _garbles = false, _sameCloud = true
    private var _free: Int64?

    /// Names of files it says aren't uploaded; "*": all.
    var notUploaded: Set<String> { get { lock.withLock { _notUploaded } } set { lock.withLock { _notUploaded = newValue } } }
    var downloads: [String] { lock.withLock { _downloads } }
    var tracks: Bool { get { lock.withLock { _tracks } } set { lock.withLock { _tracks = newValue } } }
    var isOffline: Bool { get { lock.withLock { _isOffline } } set { lock.withLock { _isOffline = newValue } } }
    /// Delivers something else than it has.
    var garbles: Bool { get { lock.withLock { _garbles } } set { lock.withLock { _garbles = newValue } } }
    var free: Int64? { get { lock.withLock { _free } } set { lock.withLock { _free = newValue } } }
    /// Whether a phone's folder and the upload folder are in the same cloud.
    var sameCloud: Bool { get { lock.withLock { _sameCloud } } set { lock.withLock { _sameCloud = newValue } } }
    func isSameCloud(_ a: URL, _ b: URL) -> Bool { sameCloud }

    func tracksUploads(_ folder: URL) -> Bool { tracks }
    func isUploaded(_ file: URL) -> Bool {
        notUploaded.isDisjoint(with: [file.lastPathComponent, "*"]) && FileManager.default.fileExists(atPath: file.path)
    }
    func evict(_ file: URL) throws { lock.withLock { _ = online.insert(file.path) } }
    func freeSpace(at folder: URL) -> Int64? { free }
    func isOnlineOnly(_ file: URL) -> Bool { lock.withLock { online.contains(file.path) } }
    func download(
        _ file: URL, to destination: URL, timeout: Duration, progress: @escaping @Sendable (Double) -> Void
    ) async throws {
        lock.withLock { _downloads.append(file.lastPathComponent) }
        if isOffline { throw CocoaError(.ubiquitousFileUnavailable) }
        lock.withLock { _ = online.remove(file.path) }
        if garbles { return try Data("garbled".utf8).write(to: destination) }
        try Self.copyContent(of: file, to: destination)
    }
}

/// Cloud Activity's events, as they were emitted.
final class CollectedActivity: @unchecked Sendable {
    private let lock = NSLock()
    private var collected: [CloudActivity.Event] = []

    var activity: CloudActivity { CloudActivity { event in self.lock.withLock { self.collected.append(event) } } }
    var events: [CloudActivity.Event] { lock.withLock { collected } }
    func clear() { lock.withLock { collected = [] } }

    /// "UPLOAD Copied Trip/IMG_1.jpg (…)".
    var lines: [String] { events.map { "\($0.category.label) \($0.message)" } }

    func contains(_ category: CloudActivity.Category, _ level: CloudActivity.Level? = nil, _ prefix: String) -> Bool {
        events.contains { $0.category == category && (level == nil || $0.level == level) && $0.message.hasPrefix(prefix) }
    }
}

/// A row of `upload_state`, for tests.
struct UploadRow: Codable, FetchableRecord, Sendable {
    var path: String
    var cloudPath: String
    var isOurs: Bool
    var confirmedAt: Double?
    var sha256: String?

    /// By library path.
    static func all(_ index: LibraryIndex) async throws -> [String: UploadRow] {
        try await index.dbPool.read { db in
            Dictionary(uniqueKeysWithValues: try UploadRow.fetchAll(db, sql: "SELECT * FROM upload_state").map { ($0.path, $0) })
        }
    }
}

/// The Mac's uptime as the test says.
final class FakeUptime: @unchecked Sendable {
    private let lock = NSLock()
    private var reading = HoldingTime.Reading(boot: "boot-1", uptime: 1000)
    private var boots = 1
    func pass(days: Double) { lock.withLock { reading.uptime += days * 86400 } }
    /// Off for any time, then running for `days` before anything looks.
    func reboot(upFor days: Double = 0) {
        lock.withLock {
            boots += 1
            reading = .init(boot: "boot-\(boots)", uptime: days * 86400)
        }
    }
    var time: HoldingTime { HoldingTime { self.lock.withLock { self.reading } } }
}

/// A library with a backup, from which originals are removed.
final class RemovalEnv {
    let lib: TestLibrary
    let cloud: TestLibrary
    let support: URL
    private(set) var library: Library
    let provider = RemovalCloud()
    let uptime = FakeUptime()
    let registry: FeatureRegistry
    /// Days from today, so that photos made now are old.
    var day = 60.0
    /// Called when the backup has moved a copy and not written it down yet.
    var onMove: @Sendable (CloudMoveStep) -> Void = { _ in }
    /// What the library and the backup said in Cloud Activity.
    let activity = CollectedActivity()
    /// A phone's folder in the same cloud, once connected (`connectPhone`).
    private(set) var phone: TestLibrary?
    private(set) var phoneFolder: ConnectedFolder?

    init(registry: FeatureRegistry = FeatureRegistry()) async throws {
        (lib, cloud) = (try TestLibrary(), try TestLibrary())
        support = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("loupe-support-\(UUID().uuidString)")
        self.registry = registry
        library = try CloudEnv.open(lib, support, registry, activity: activity.activity)
        await prepare()
    }

    deinit { try? FileManager.default.removeItem(at: support) }

    private func prepare() async {
        library.holding.time = uptime.time
        await library.setSettleDelay(0)
        // Never the real Trash.
        let trash = support.appendingPathComponent("trash")
        await library.setTrashItem { url in
            try FileManager.default.createDirectory(at: trash, withIntermediateDirectories: true)
            let target = trash.appendingPathComponent(UUID().uuidString + "-" + url.lastPathComponent)
            try FileManager.default.moveItem(at: url, to: target)
            return target
        }
    }

    /// As after a relaunch. `newIndex`: the index was lost.
    func relaunch(newIndex: Bool = false) async throws {
        await close()
        if newIndex {
            for name in try FileManager.default.contentsOfDirectory(atPath: support.path) where name.hasPrefix("index-") {
                try FileManager.default.removeItem(at: support.appendingPathComponent(name))
            }
        }
        library = try CloudEnv.open(lib, support, registry, activity: activity.activity)
        await prepare()
        _ = await library.initialSync()
    }

    func close() async {
        await library.stop()
        await library.duplicateRefreshDone()
        try? library.index.dbPool.close()
    }

    var index: LibraryIndex { library.index }
    var folder: String { CloudUploader.recordedPath(of: cloud.root) }
    var removed: URL { lib.url(".loupe").appendingPathComponent("cloud/removed") }
    var manifest: URL { lib.url(".loupe/cloud/manifest.json") }
    func id(_ key: String) throws -> Int64 { try #require(try index.photo(key: key)?.id, "no photo \(key)") }
    func exists(_ path: String) -> Bool { FileManager.default.fileExists(atPath: lib.url(path).path) }
    func bytes(_ path: String) -> Data? { try? Data(contentsOf: lib.url(path)) }
    func isCloudOnly(_ key: String) throws -> Bool { try index.photo(id: id(key))?.cloudID != nil }

    /// Scans and backs up what the test has added.
    func backUp() async throws {
        _ = await library.initialSync()
        var limits = CloudUploadLimits()
        (limits.stallTimeout, limits.pollInterval, limits.slowestUpload) = (.milliseconds(20), .milliseconds(5), 1e12)
        _ = try await CloudUploader(
            index: index, root: lib.root, destination: cloud.root, provider: provider, limits: limits,
            speed: CloudUploadSpeed(bytesPerSecond: nil), time: .system(), onMove: onMove, activity: activity.activity
        ).run()
    }

    @discardableResult
    func remove(
        only ids: [Int64]? = nil, days: Int = 30, keeping: KeepRule.Choices = KeepRule.Choices(), removingOld: Bool = true,
        finished: Bool = true, limits: RemovalLimits = RemovalLimits(), inUse: @escaping @Sendable () async -> Set<Int64>? = { [] }
    ) async -> RemovalReport {
        await library.removeOriginals(
            inCloudFolder: cloud.root, days: days, keeping: keeping, only: ids, removingOld: removingOld, backupFinished: finished,
            provider: provider, limits: limits, now: Date().addingTimeInterval(day * 86400), inUse: inUse)
    }

    /// An hour later, so that the next run may start.
    func nextHour() { uptime.pass(days: 1.0 / 24 + 0.001) }

    /// The originals in the holding folder, by their path in the library.
    func held() -> [String: Data] {
        var found: [String: Data] = [:]
        for day in (try? FileManager.default.contentsOfDirectory(atPath: removed.path)) ?? [] where !day.hasPrefix(".") && day != "README.txt" {
            let url = removed.appendingPathComponent(day)
            for path in FileManager.default.enumerator(atPath: url.path)?.compactMap({ $0 as? String }) ?? []
            where !path.hasPrefix(".") && HoldingFolder.isFile(url.appendingPathComponent(path)) {
                found[path] = try? Data(contentsOf: url.appendingPathComponent(path))
            }
        }
        return found
    }

    /// The same, also when two folders in it have a file with the same path.
    func heldContents() -> Set<Data> { Set(Self.contents(of: removed)) }

    /// Writes other content of the same size and keeps the time, as a failing disk would.
    static func corrupt(_ url: URL) throws {
        var before = stat()
        stat(url.path, &before)
        var data = try Data(contentsOf: url)
        data[data.count - 1] ^= 0xff
        let handle = try FileHandle(forWritingTo: url)
        try handle.write(contentsOf: data)
        try handle.close()
        var times = [timespec](repeating: timespec(), count: 2)
        times[0].tv_nsec = Int(UTIME_OMIT)
        times[1] = before.st_mtimespec
        utimensat(AT_FDCWD, url.path, times, 0)
    }
}

// MARK: - Crashes, and what must be true after everything

extension RemovalEnv {
    /// A copy of everything on the disk, taken while a removal stands still: what a crash at that moment would leave.
    final class Snapshot: @unchecked Sendable {
        let url: URL
        init() { url = FileManager.default.temporaryDirectory.appendingPathComponent("loupe-crash-\(UUID().uuidString)") }
        var exists: Bool { FileManager.default.fileExists(atPath: url.path) }
        deinit { try? FileManager.default.removeItem(at: url) }

        func take(_ places: [URL], _ index: LibraryIndex) throws {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            try index.dbPool.writeWithoutTransaction { _ in  // nothing writes to the index meanwhile
                for (i, place) in places.enumerated() { try Self.copy(place, to: url.appendingPathComponent("\(i)")) }
            }
        }

        static func copy(_ from: URL, to: URL) throws {
            guard copyfile(from.path, to.path, nil, copyfile_flags_t(COPYFILE_ALL | COPYFILE_RECURSIVE | COPYFILE_CLONE)) == 0
            else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        }
    }

    var places: [URL] { [lib.root, cloud.root, support] + (phone.map { [$0.root] } ?? []) }

    /// Connects a phone's folder, whose files are online-only.
    @discardableResult
    func connectPhone() async throws -> ConnectedFolder {
        let phone = try TestLibrary()
        self.phone = phone
        let folder = try await library.connect(phone.root, provider: provider)
        phoneFolder = folder
        return folder
    }

    /// A photo the phone uploads, then listed.
    @discardableResult
    func addToPhone(_ name: String, bytes: Data) async throws -> URL {
        let phone = try #require(phone), folder = try #require(phoneFolder)
        try phone.addFile(name, bytes: bytes)
        try provider.evict(phone.url(name))
        await library.scanConnectedFolder(folder.id, provider: provider)
        return phone.url(name)
    }

    func keys() throws -> [String] { try index.allPhotos().map(\.key).sorted() }

    /// The files in the upload folder, without folders.
    func cloudFiles() -> [String] {
        ((try? FileManager.default.subpathsOfDirectory(atPath: cloud.root.path)) ?? [])
            .filter { HoldingFolder.isFile(cloud.url($0)) }.sorted()
    }

    /// The phone's photo with this stem.
    func phoneID(_ stem: String) throws -> Int64 {
        try #require(try index.allPhotos().first { $0.stem == stem && $0.connectedFolder != nil }?.id, "no phone photo \(stem)")
    }

    /// The disk as it was at the crash, and Loupe opened again.
    func crash(to snapshot: Snapshot, newIndex: Bool = false, beforeRelaunch: () async throws -> Void = {}) async throws {
        await close()
        for (i, place) in places.enumerated() {
            try FileManager.default.removeItem(at: place)
            try Snapshot.copy(snapshot.url.appendingPathComponent("\(i)"), to: place)
        }
        try await beforeRelaunch()
        try await relaunch(newIndex: newIndex)
    }

    /// The contents of all files in a folder, hidden ones too.
    private static func contents(of folder: URL) -> [Data] {
        (FileManager.default.enumerator(atPath: folder.path)?.compactMap { $0 as? String } ?? [])
            .map { folder.appendingPathComponent($0) }.filter(HoldingFolder.isFile).compactMap { try? Data(contentsOf: $0) }
    }

    /// In the library itself, where the user sees it.
    func inLibrary() -> Set<Data> {
        Set(((try? FileManager.default.contentsOfDirectory(atPath: lib.root.path)) ?? []).filter { !$0.hasPrefix(".") }.flatMap { name in
            let url = lib.root.appendingPathComponent(name)
            return HoldingFolder.isFile(url) ? [(try? Data(contentsOf: url)) ?? Data()] : Self.contents(of: url)
        })
    }

    /// In the cloud, with an entry in the manifest on the disk that leads to it and has its SHA-256, or in the list of phone
    /// photos being moved (written before they are).
    func inCloud() -> Set<Data> {
        let listed = (try? Data(contentsOf: manifest)).flatMap { try? CloudManifest(data: $0) }?.photos ?? []
        let moving = (try? PhoneMoves(root: lib.root).all())?.map(\.entry) ?? []
        return Set((listed + moving).flatMap { entry in
            entry.files.compactMap { file in
                let url = Library.MissingOriginal(cloudFolder: entry.cloudFolder, file: file).cloudURL
                // A phone's photo moved there has no SHA-256 yet.
                guard let sha = try? FileHash.sha256(of: url), sha == file.sha256 || file.sha256.isEmpty && FileHash.stamp(url)?.size == file.size
                else { return nil }
                return try? Data(contentsOf: url)
            }
        })
    }

    /// In the phone's folder, if one is connected.
    func phoneContents() -> Set<Data> { Set(phone.map { Self.contents(of: $0.root) } ?? []) }

    /// The originals that are nowhere.
    func lost(_ originals: some Sequence<Data>) -> Int {
        let found = inLibrary().union(heldContents()).union(phoneContents())
        let missing = originals.filter { !found.contains($0) }
        return missing.isEmpty ? 0 : missing.filter { !inCloud().contains($0) }.count
    }
}

/// Runs `body` the first time a removal reaches `step` (after `skipping` of them).
final class AtStep: @unchecked Sendable {
    private let lock = NSLock()
    private var left: Int
    init(_ library: Library, _ step: RemovalStep, skipping: Int = 0, _ body: @escaping @Sendable () async -> Void) async {
        left = skipping
        await library.setOnRemovalStep { [self] reached in
            guard reached == step else { return }
            let isNow = lock.withLock {
                left -= 1
                return left == -1
            }
            if isNow { await body() }
        }
    }
}
