import Foundation
import GRDB
import Testing
import LoupeCore
import LoupeTestSupport
@testable import LoupeIndex

/// A cloud in a temp folder. Evicted files can't be opened, so a test fails if one is read.
private final class FakeCloud: CloudProvider, @unchecked Sendable {
    private let lock = NSLock()
    private var asked: [String: Int] = [:]
    private var uploaded = Set<String>()
    private var evictedPaths: [String] = []
    private var mostUnconfirmed = (files: 0, bytes: Int64(0))
    private let folder: URL

    var tracks = true
    /// How often a file is asked about before it counts as uploaded; nil: never (the sync app is closed).
    var confirmsAfter: Int? = 1
    var refusesEviction = false
    /// How often each file's eviction is refused before it is accepted.
    var refusalsPerFile = 0
    /// Names whose eviction is always refused.
    var stubborn = Set<String>()
    private var evictions: [String: Int] = [:]
    /// The volume's size; evicted files take no space.
    var capacity: Int64 = .max
    /// Called whenever the uploader asks something, to change files or cancel in the middle of a pass.
    var onAsk: (@Sendable () -> Void)?
    /// Called when the uploader asks for the free space, which is right before it copies a file.
    var onCopy: (@Sendable () -> Void)?
    private var errors: [String: String] = [:]
    private var neverConfirmed = Set<String>()
    private var listings: [String] = []
    /// Upload errors by name, as a sync app that gave up on a file reports them.
    var uploadErrors: [String: String] {
        get { lock.withLock { errors } }
        set { lock.withLock { errors = newValue } }
    }
    /// Names that are never confirmed, whatever `confirmsAfter` says.
    var unconfirmed: Set<String> {
        get { lock.withLock { neverConfirmed } }
        set { lock.withLock { neverConfirmed = newValue } }
    }

    init(folder: URL) { self.folder = folder }

    func evictionTries(_ name: String) -> Int { lock.withLock { evictions[name] ?? 0 } }
    /// The folders listed, relative to the cloud folder, in order: a File Provider may ask the server for each.
    var listed: [String] { lock.withLock { listings } }
    func forgetListings() { lock.withLock { listings = [] } }

    func contents(ofFolder url: URL) throws -> [String] {
        lock.withLock { listings.append(url.path == folder.path ? "" : String(url.path.dropFirst(folder.path.count + 1))) }
        return try FileManager.default.contentsOfDirectory(atPath: url.path)
    }
    var evicted: [String] { lock.withLock { evictedPaths.sorted() } }
    var most: (files: Int, bytes: Int64) { lock.withLock { mostUnconfirmed } }

    func tracksUploads(_ folder: URL) -> Bool { tracks }

    func isUploaded(_ file: URL) -> Bool {
        onAsk?()
        return lock.withLock {
            measure()
            asked[file.path, default: 0] += 1
            if neverConfirmed.contains(file.lastPathComponent) { return false }
            guard let confirmsAfter, asked[file.path]! > confirmsAfter else { return uploaded.contains(file.path) }
            uploaded.insert(file.path)
            return true
        }
    }

    func uploadError(_ file: URL) -> String? { lock.withLock { errors[file.lastPathComponent] } }

    func evict(_ file: URL) throws {
        try lock.withLock {
            #expect(uploaded.contains(file.path), "evicted before it was confirmed: \(file.lastPathComponent)")
            let name = file.lastPathComponent
            evictions[name, default: 0] += 1
            if refusesEviction || stubborn.contains(name) || evictions[name]! <= refusalsPerFile {
                throw NSError(domain: "FakeDomain", code: 7, userInfo: [
                    NSFilePathErrorKey: file.path, NSUnderlyingErrorKey: NSError(domain: "Inner", code: -3),
                ])
            }
            evictedPaths.append(String(file.path.dropFirst(folder.path.count + 1)))
            chmod(file.path, 0)
        }
    }

    func freeSpace(at folder: URL) -> Int64? {
        onAsk?()
        onCopy?()
        return lock.withLock {
            measure()
            return capacity - files().filter { !isOnlineOnly($0) }.reduce(0) { $0 + (FileHash.stamp($1)?.size ?? 0) }
        }
    }

    /// Makes a file that is already there online-only, as after an earlier upload.
    func makeOnlineOnly(_ file: URL) {
        lock.withLock { _ = uploaded.insert(file.path) }
        chmod(file.path, 0)
    }

    private func measure() {
        let waiting = files().filter { !uploaded.contains($0.path) && !$0.lastPathComponent.hasPrefix(".") }
        mostUnconfirmed.files = max(mostUnconfirmed.files, waiting.count)
        mostUnconfirmed.bytes = max(mostUnconfirmed.bytes, waiting.reduce(0) { $0 + (FileHash.stamp($1)?.size ?? 0) })
    }

    func isOnlineOnly(_ file: URL) -> Bool {
        var st = stat()
        return stat(file.path, &st) == 0 && st.st_mode & 0o777 == 0
    }

    private func files() -> [URL] {
        ((FileManager.default.enumerator(atPath: folder.path)?.allObjects as? [String]) ?? [])
            .map { folder.appendingPathComponent($0) }.filter { FileHash.stamp($0) != nil }
    }
}

/// Time that passes only while the uploader sleeps.
private final class FakeTime: @unchecked Sendable {
    private let lock = NSLock()
    private var current = Duration.zero
    var now: Duration { lock.withLock { current } }
    var seconds: Double { now / .seconds(1) }
    func pass(_ duration: Duration) { lock.withLock { current += duration } }
    /// Called before each sleep.
    var onSleep: (@Sendable () -> Void)?

    var time: CloudUploadTime {
        CloudUploadTime(now: { self.now }, sleep: {
            self.onSleep?()
            try Task.checkCancellation()
            self.pass($0)
        })
    }
}

@Suite struct CloudUploaderTests {
    private struct Env {
        let lib: TestLibrary
        let library: Library
        let cloud: URL
        let provider: FakeCloud

        init() throws {
            lib = try TestLibrary()
            let support = FileManager.default.temporaryDirectory.appendingPathComponent("loupe-support-\(UUID().uuidString)")
            library = try Library(
                location: LocalFolderLocation(rootURL: lib.root), settings: LibrarySettings(rootPath: lib.root.path),
                registry: FeatureRegistry(), supportDirectory: support,
                cacheDirectory: support.appendingPathComponent("cache"))
            cloud = FileManager.default.temporaryDirectory.appendingPathComponent("loupe-cloud-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: cloud, withIntermediateDirectories: true)
            provider = FakeCloud(folder: cloud)
        }

        /// Real limits would take minutes to reach, so waiting is short here.
        static var limits: CloudUploadLimits {
            var limits = CloudUploadLimits()
            limits.reserve = 0
            limits.pollInterval = .milliseconds(1)
            limits.evictionRetryDelay = .milliseconds(1)
            limits.stallTimeout = .seconds(30)  // only tests of the pause reach it
            return limits
        }

        func uploader(
            _ limits: CloudUploadLimits = Env.limits, to folder: URL? = nil, index: LibraryIndex? = nil
        ) -> CloudUploader {
            CloudUploader(
                index: index ?? library.index, root: lib.root, destination: folder ?? cloud, provider: provider, limits: limits)
        }

        func upload(_ limits: CloudUploadLimits = Env.limits) async throws -> CloudUploadReport {
            try await uploader(limits).run()
        }

        /// A file in the cloud folder that Loupe didn't put there.
        func addCloudFile(_ path: String, _ text: String, modified: Date? = nil) throws {
            let url = cloud.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(text.utf8).write(to: url)
            if let modified { try setModified(url, modified) }
        }

        func setModified(_ url: URL, _ date: Date) throws {
            try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
        }

        func cloudText(_ path: String) -> String? {
            chmod(cloud.appendingPathComponent(path).path, 0o644)
            return try? String(contentsOf: cloud.appendingPathComponent(path), encoding: .utf8)
        }

        /// A new index of the same library, as after the old one was deleted.
        func rebuiltIndex() async throws -> LibraryIndex {
            let support = FileManager.default.temporaryDirectory.appendingPathComponent("loupe-support-\(UUID().uuidString)")
            let library = try Library(
                location: LocalFolderLocation(rootURL: lib.root), settings: LibrarySettings(rootPath: lib.root.path),
                registry: FeatureRegistry(), supportDirectory: support,
                cacheDirectory: support.appendingPathComponent("cache"))
            _ = await library.initialSync()
            return library.index
        }

        func cloudPath(of path: String) async throws -> String? {
            try await library.index.dbPool.read {
                try String.fetchOne($0, sql: "SELECT cloudPath FROM upload_state WHERE path = ?", arguments: [path])
            }
        }

        /// Every file under the cloud folder, root-relative, hidden temp files included.
        func cloudFiles() -> [String] {
            ((FileManager.default.enumerator(atPath: cloud.path)?.allObjects as? [String]) ?? [])
                .filter { !$0.hasSuffix("/") && !isDirectory(cloud.appendingPathComponent($0)) }.sorted()
        }

        private func isDirectory(_ url: URL) -> Bool {
            var isDir: ObjCBool = false
            return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) && isDir.boolValue
        }
    }

    @Test func uploadsEverythingOnceThenOnlyWhatChanged() async throws {
        let e = try Env()
        try e.lib.addJPEG("Trip/IMG_1.jpg")
        try e.lib.addSidecar("Trip/IMG_1.xmp")
        try e.lib.addJPEG("IMG_2.jpg")
        try e.lib.addJPEG("Recently Deleted/IMG_3.jpg")  // deleted photos stay local
        _ = await e.library.initialSync()

        let first = try await e.upload()
        #expect(first.total == 3 && first.uploaded == 3 && first.failed == 0 && first.paused == nil)
        chmod(e.cloud.appendingPathComponent("Trip/IMG_1.jpg").path, 0o644)
        #expect(e.cloudFiles() == ["IMG_2.jpg", "Trip/IMG_1.jpg", "Trip/IMG_1.xmp"])
        #expect(try Data(contentsOf: e.cloud.appendingPathComponent("Trip/IMG_1.jpg"))
                == Data(contentsOf: e.lib.url("Trip/IMG_1.jpg")))

        #expect(try await e.upload().uploaded == 0)  // nothing new

        try Data("changed".utf8).write(to: e.lib.url("Trip/IMG_1.xmp"))
        #expect(try await e.upload().uploaded == 1)
        #expect(e.cloudText("Trip/IMG_1.xmp") == "changed")
    }

    @Test func failuresAreListedUntilARetrySucceeds() async throws {
        let e = try Env()
        try e.lib.addJPEG("Trip/IMG_1.jpg")
        try e.lib.addJPEG("IMG_2.jpg")
        _ = await e.library.initialSync()
        // A file where the Trip folder should be: IMG_1 can't be uploaded.
        try Data().write(to: e.cloud.appendingPathComponent("Trip"))

        let report = try await e.upload()
        #expect(report.uploaded == 1 && report.failed == 1 && report.firstFailure?.hasPrefix("IMG_1.jpg") == true)
        let failing = try e.library.index.sections(for: PhotoQuery(scope: .unableToUpload)).flatMap(\.photoIDs)
        #expect(try failing.compactMap { try e.library.index.photo(id: $0)?.key } == ["Trip/IMG_1"])
        #expect(try e.library.index.uploadFailurePhotoCount() == 1)

        try FileManager.default.removeItem(at: e.cloud.appendingPathComponent("Trip"))
        #expect(try await e.upload().uploaded == 1)  // retried: the failed file had no upload yet
        #expect(try e.library.index.uploadFailurePhotoCount() == 0)
        #expect(!e.cloudFiles().contains { $0.contains(".loupe-upload-") })  // no temp files left
    }

    @Test func aFolderInsideTheLibraryOrMissingIsRefused() async throws {
        let e = try Env()
        try e.lib.addJPEG("IMG_1.jpg")
        _ = await e.library.initialSync()
        let inside = e.lib.url("Backup")
        try FileManager.default.createDirectory(at: inside, withIntermediateDirectories: true)
        await #expect(throws: CloudUploadError.self) {
            try await CloudUploader(index: e.library.index, root: e.lib.root, destination: inside).run()
        }
        await #expect(throws: CloudUploadError.self) {
            try await CloudUploader(
                index: e.library.index, root: e.lib.root, destination: e.cloud.appendingPathComponent("missing")
            ).run()
        }
        #expect(try e.library.index.uploadFailurePhotoCount() == 0)  // nothing recorded per photo
    }

    // MARK: - Batches

    @Test func aBatchIsNeverLargerThanItsLimits() async throws {
        let e = try Env()
        for i in 1...9 { try e.lib.addFile("IMG_\(i).jpg", bytes: Data(count: 100)) }
        _ = await e.library.initialSync()
        var byFiles = Env.limits
        byFiles.maxFiles = 3
        #expect(try await e.upload(byFiles).uploaded == 9)
        #expect(e.provider.most.files == 3)
        #expect(e.provider.evicted.count == 9)

        let f = try Env()
        for i in 1...6 { try f.lib.addFile("IMG_\(i).jpg", bytes: Data(count: 100)) }
        try f.lib.addFile("IMG_7.jpg", bytes: Data(count: 1000))  // larger than a batch: goes alone
        _ = await f.library.initialSync()
        var byBytes = Env.limits
        byBytes.maxBytes = 250
        let report = try await f.upload(byBytes)
        #expect(report.uploaded == 7 && report.paused == nil)
        #expect(f.provider.most.bytes == 1000)
        #expect(f.provider.evicted.count == 7)
    }

    @Test func nothingIsEvictedBeforeItIsConfirmedAndOriginalsStay() async throws {
        let e = try Env()
        try e.lib.addFile("IMG_1.jpg", bytes: Data("one".utf8))
        try e.addCloudFile("theirs.jpg", "theirs")
        _ = await e.library.initialSync()
        e.provider.confirmsAfter = 5  // FakeCloud.evict checks the order
        #expect(try await e.upload().uploaded == 1)
        #expect(e.provider.evicted == ["IMG_1.jpg"])
        #expect(try String(contentsOf: e.lib.url("IMG_1.jpg"), encoding: .utf8) == "one")
        #expect(e.cloudText("theirs.jpg") == "theirs")
    }

    @Test func aRefusedEvictionIsNoFailureAndIsTriedAgainWhenSpaceIsLow() async throws {
        let e = try Env()
        try e.lib.addFile("IMG_1.jpg", bytes: Data(count: 100))
        _ = await e.library.initialSync()
        e.provider.refusesEviction = true
        e.provider.capacity = 150
        let first = try await e.upload()
        #expect(first.uploaded == 1 && first.failed == 0 && first.paused == nil && e.provider.evicted.isEmpty)

        try e.lib.addFile("IMG_2.jpg", bytes: Data(count: 100))
        _ = await e.library.initialSync()
        let second = try await e.upload()  // the space wasn't freed
        #expect(second.uploaded == 0 && second.failed == 0 && second.paused == .lowDiskSpace)

        e.provider.refusesEviction = false
        let third = try await e.upload()
        #expect(third.uploaded == 1 && third.paused == nil)
        #expect(e.provider.evicted == ["IMG_1.jpg", "IMG_2.jpg"])
    }

    @Test(arguments: [1, 3]) func anEvictionRefusedForAMomentSucceedsInTheSamePass(refusals: Int) async throws {
        let e = try Env()
        for i in 1...3 { try e.lib.addFile("IMG_\(i).jpg", bytes: Data(count: 100)) }
        _ = await e.library.initialSync()
        e.provider.refusalsPerFile = refusals
        let report = try await e.upload()
        #expect(report.uploaded == 3 && report.failed == 0 && report.paused == nil)
        #expect(e.provider.evicted == ["IMG_1.jpg", "IMG_2.jpg", "IMG_3.jpg"])
        #expect(report.evictionRefusal == "FakeDomain 7 (Inner -3)" && report.notEvicted == 0)  // no path
    }

    @Test func refusedEvictionsAreTriedAgainWhileThePassGoesOn() async throws {
        let e = try Env()
        for i in 1...4 { try e.lib.addFile("IMG_\(i).jpg", bytes: Data(count: 100)) }
        _ = await e.library.initialSync()
        e.provider.refusalsPerFile = 1
        // Room for two copies: the others fit only once the refused ones are evicted.
        e.provider.capacity = 250
        var limits = Env.limits
        limits.maxFiles = 1
        let report = try await e.upload(limits)
        #expect(report.uploaded == 4 && report.paused == nil && e.provider.evicted.count == 4)
    }

    @Test func aFileThatAlwaysRefusesHoldsNothingUp() async throws {
        let e = try Env()
        for i in 1...6 { try e.lib.addFile("IMG_\(i).jpg", bytes: Data(count: 100)) }
        _ = await e.library.initialSync()
        e.provider.stubborn = ["IMG_1.jpg"]
        let report = try await e.upload()
        #expect(report.uploaded == 6 && report.failed == 0 && report.paused == nil && report.notEvicted == 1)
        #expect(e.provider.evicted.count == 5)
        #expect(try e.library.index.uploadFailurePhotoCount() == 0)

        // A later pass tries once more at its start, also with nothing to upload.
        let tries = e.provider.evictionTries("IMG_1.jpg")
        #expect(try await e.upload().notEvicted == 1)
        #expect(e.provider.evictionTries("IMG_1.jpg") == tries + 1)
        e.provider.stubborn = []
        let last = try await e.upload()
        #expect(last.uploaded == 0 && last.notEvicted == 0 && last.evictionRefusal == nil)
        #expect(e.provider.evicted.count == 6)
    }

    @Test func whenEverythingIsRefusedARoundStopsEarly() async throws {
        let e = try Env()
        for i in 1...50 { try e.lib.addFile("IMG_\(i).jpg", bytes: Data(count: 1)) }
        _ = await e.library.initialSync()
        e.provider.refusesEviction = true
        #expect(try await e.upload().notEvicted == 50)
        func tries() -> Int { (1...50).reduce(0) { $0 + e.provider.evictionTries("IMG_\($1).jpg") } }
        let before = tries()
        #expect(try await e.upload().uploaded == 0)
        #expect(tries() == before + 20)
    }

    @Test func onlyCopiesThatAreStillLoupesAreTriedAgain() async throws {
        let e = try Env()
        for name in ["opened", "changed"] { try e.lib.addFile("\(name).jpg", bytes: Data(name.utf8)) }
        _ = await e.library.initialSync()
        e.provider.stubborn = ["changed.jpg"]
        #expect(try await e.upload().notEvicted == 1)
        // One was opened by the user, so it is on this Mac again; the other was replaced in the cloud folder.
        chmod(e.cloud.appendingPathComponent("opened.jpg").path, 0o644)
        try e.addCloudFile("changed.jpg", "theirs")
        e.provider.stubborn = []
        let tries = e.provider.evictionTries("changed.jpg")
        #expect(try await e.upload().uploaded == 0)
        #expect(e.provider.evictionTries("opened.jpg") == 1 && e.provider.evictionTries("changed.jpg") == tries)
        #expect(e.cloudText("opened.jpg") == "opened" && e.cloudText("changed.jpg") == "theirs")
    }

    // MARK: - Speed limit

    /// Uploads with the limit, in bytes per second, and gives the second at which each copy began.
    private func copyTimes(
        _ e: Env, _ speed: CloudUploadSpeed, _ clock: FakeTime = FakeTime(), _ limits: CloudUploadLimits = Env.limits
    ) async throws -> (times: [Double], report: CloudUploadReport) {
        let times = Times()
        e.provider.onCopy = { times.add(clock.seconds) }
        let report = try await CloudUploader(
            index: e.library.index, root: e.lib.root, destination: e.cloud, provider: e.provider, limits: limits,
            speed: speed, time: clock.time
        ).run()
        return (times.all, report)
    }

    private final class Times: @unchecked Sendable {
        private let lock = NSLock()
        private var values: [Double] = []
        func add(_ value: Double) { lock.withLock { values.append(value) } }
        var all: [Double] { lock.withLock { values } }
    }

    private func env(sizes: [Int]) async throws -> Env {
        let e = try Env()
        for (i, size) in sizes.enumerated() { try e.lib.addFile("IMG_\(i + 1).jpg", bytes: Data(count: size)) }
        _ = await e.library.initialSync()
        return e
    }

    @Test(arguments: [true, false]) func theAverageStaysWithinTheLimit(confirming: Bool) async throws {
        let e = try await env(sizes: [100, 100, 300, 100, 100])
        e.provider.tracks = confirming  // a NAS is paced the same way
        let (times, report) = try await copyTimes(e, CloudUploadSpeed(bytesPerSecond: 100))
        #expect(report.uploaded == 5 && report.paused == nil)
        for (time, earliest) in zip(times, [0.0, 1, 2, 5, 6]) { #expect(time >= earliest && time < earliest + 0.5) }
    }

    @Test func aLimitKeepsLittleUnconfirmed() async throws {
        let e = try await env(sizes: Array(repeating: 100, count: 20))
        e.provider.confirmsAfter = 30
        let (_, report) = try await copyTimes(e, CloudUploadSpeed(bytesPerSecond: 50))  // ten seconds' worth: 500
        #expect(report.uploaded == 20 && report.paused == nil && e.provider.most.bytes <= 500)
    }

    @Test func aSlowSpellIsNotMadeUpFor() async throws {
        let e = try await env(sizes: Array(repeating: 100, count: 6))
        let clock = FakeTime()
        let count = Counter()
        e.provider.onAsk = { if count.next() == 3 { clock.pass(.seconds(60)) } }
        let (times, report) = try await copyTimes(e, CloudUploadSpeed(bytesPerSecond: 100), clock)
        #expect(report.uploaded == 6 && times.last! > 60)
        for (a, b) in zip(times, times.dropFirst()) { #expect(b - a >= 0.999) }
    }

    @Test func aLargeFileIsFollowedByAPauseOfItsSizeAndNoStall() async throws {
        let e = try await env(sizes: [5000, 100])
        var limits = Env.limits
        limits.stallTimeout = .seconds(5)
        e.provider.confirmsAfter = 3  // only just copied when asked at first
        let (times, report) = try await copyTimes(e, CloudUploadSpeed(bytesPerSecond: 100), FakeTime(), limits)
        #expect(report.uploaded == 2 && report.paused == nil)
        #expect(times.count == 2 && times[1] >= 50 && times[1] < 51)
    }

    @Test func waitingForTheLimitDoesNotCountAsNoConfirmation() async throws {
        let e = try await env(sizes: [90, 1])  // nine seconds, longer than the timeout
        var limits = Env.limits
        limits.stallTimeout = .seconds(5)
        e.provider.confirmsAfter = nil
        let clock = FakeTime()
        let provider = e.provider
        clock.onSleep = { if clock.seconds >= 9 { provider.confirmsAfter = 0 } }
        let (times, report) = try await copyTimes(e, CloudUploadSpeed(bytesPerSecond: 10), clock, limits)
        #expect(report.uploaded == 2 && report.paused == nil && times[1] >= 9)
        #expect(e.provider.evicted.count == 2)
    }

    @Test func changingTheLimitAppliesToTheRunningPass() async throws {
        let e = try await env(sizes: Array(repeating: 100, count: 5))
        let speed = CloudUploadSpeed(bytesPerSecond: 1)  // 100 seconds for each file
        let clock = FakeTime()
        clock.onSleep = { if clock.seconds >= 10 { speed.bytesPerSecond = 50 } }
        let (times, _) = try await copyTimes(e, speed, clock)
        #expect(times.count == 5 && times[1] >= 10 && times[1] < 12)
        #expect(times[4] >= times[1] + 5.99 && times[4] < times[1] + 7)

        let f = try await env(sizes: Array(repeating: 100, count: 5))
        let other = CloudUploadSpeed(bytesPerSecond: 1), otherClock = FakeTime()
        otherClock.onSleep = { if otherClock.seconds >= 10 { other.bytesPerSecond = nil } }
        #expect(try await copyTimes(f, other, otherClock).times.last! < 12)
    }

    @Test func noLimitAndUnchangedFilesAreNotPaced() async throws {
        let e = try await env(sizes: Array(repeating: 100, count: 5))
        #expect(try await copyTimes(e, CloudUploadSpeed(bytesPerSecond: nil)).times.last! < 0.1)
        // Nothing to copy, neither when the index knows the files nor after a rebuild.
        let speed = CloudUploadSpeed(bytesPerSecond: 1), clock = FakeTime()
        #expect(try await copyTimes(e, speed, clock).report.uploaded == 0)
        let index = try await e.rebuiltIndex()
        let report = try await CloudUploader(
            index: index, root: e.lib.root, destination: e.cloud, provider: e.provider, limits: Env.limits, speed: speed,
            time: clock.time
        ).run()
        #expect(report.uploaded == 0 && report.failed == 0 && clock.seconds < 0.1)
    }

    @Test func cancellingEndsAWaitForTheLimitAtOnce() async throws {
        let e = try await env(sizes: [100, 100])
        let uploader = CloudUploader(
            index: e.library.index, root: e.lib.root, destination: e.cloud, provider: e.provider, limits: Env.limits,
            speed: CloudUploadSpeed(bytesPerSecond: 0.01))  // hours, in real time
        let task = Task { try await uploader.run() }
        while !e.cloudFiles().contains("IMG_1.jpg") { try await Task.sleep(for: .milliseconds(5)) }
        try await Task.sleep(for: .milliseconds(100))
        let cancelled = ContinuousClock.now
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(ContinuousClock.now - cancelled < .milliseconds(900))
        #expect(e.cloudFiles() == ["IMG_1.jpg"])
    }

    // MARK: - Pausing

    @Test func lowSpaceWaitsForEvictionsThenPauses() async throws {
        let e = try Env()
        for i in 1...5 { try e.lib.addFile("IMG_\(i).jpg", bytes: Data(count: 100)) }
        _ = await e.library.initialSync()
        var limits = Env.limits
        limits.reserve = 1000
        e.provider.capacity = 1250  // two copies fit above the reserve
        let report = try await e.upload(limits)
        #expect(report.uploaded == 5 && report.paused == nil)
        #expect(e.provider.most.files == 2)

        try e.lib.addFile("IMG_6.jpg", bytes: Data(count: 100))
        _ = await e.library.initialSync()
        e.provider.capacity = 1050
        let paused = try await e.upload(limits)
        #expect(paused.paused == .lowDiskSpace && paused.uploaded == 0 && paused.failed == 0)
        #expect(try e.library.index.uploadFailurePhotoCount() == 0)
        e.provider.capacity = 1250
        #expect(try await e.upload(limits).uploaded == 1)
    }

    @Test func unconfirmedCopiesPauseAndAreCheckedAgainAfterARelaunch() async throws {
        let e = try Env()
        for i in 1...4 { try e.lib.addFile("IMG_\(i).jpg", bytes: Data(count: 100)) }
        _ = await e.library.initialSync()
        e.provider.confirmsAfter = nil
        var limits = Env.limits
        limits.maxFiles = 2
        var impatient = limits
        impatient.stallTimeout = .milliseconds(50)
        let first = try await e.upload(impatient)
        #expect(first.uploaded == 2 && first.failed == 0 && first.paused == .noConfirmation)
        #expect(e.provider.evicted.isEmpty)

        // Another uploader on the same index is what a relaunch has.
        #expect(try await e.upload(impatient).uploaded == 0)  // still not confirmed, and the batch is full
        e.provider.confirmsAfter = 0
        let last = try await e.upload(limits)
        #expect(last.uploaded == 2 && last.paused == nil)
        #expect(e.provider.evicted.count == 4 && e.provider.most.files == 2)
    }

    @Test func aLargeFileGetsTheTimeItNeeds() async throws {
        let e = try Env()
        try e.lib.addFile("clip.mov", bytes: Data(count: 1000))
        _ = await e.library.initialSync()
        e.provider.confirmsAfter = 5
        var limits = Env.limits
        limits.stallTimeout = .zero
        limits.slowestUpload = 100  // ten seconds for this file
        #expect(try await e.upload(limits).paused == nil)
        #expect(e.provider.evicted == ["clip.mov"])
    }

    @Test func anUnconfirmedCopyThatIsGoneIsMadeAgain() async throws {
        let e = try Env()
        try e.lib.addFile("IMG_1.jpg", bytes: Data("one".utf8))
        _ = await e.library.initialSync()
        e.provider.confirmsAfter = nil
        var impatient = Env.limits
        impatient.stallTimeout = .milliseconds(50)
        #expect(try await e.upload(impatient).paused == .noConfirmation)
        try FileManager.default.removeItem(at: e.cloud.appendingPathComponent("IMG_1.jpg"))
        e.provider.confirmsAfter = 0
        let report = try await e.upload()
        #expect(report.uploaded == 1 && report.paused == nil)
    }

    @Test func aFolderWithoutConfirmationsOnlyChecksTheSpace() async throws {
        let e = try Env()
        for i in 1...3 { try e.lib.addFile("IMG_\(i).jpg", bytes: Data(count: 100)) }
        _ = await e.library.initialSync()
        e.provider.tracks = false
        e.provider.confirmsAfter = nil
        e.provider.capacity = 250
        var limits = Env.limits
        limits.maxFiles = 1
        let report = try await e.upload(limits)
        #expect(report.uploaded == 2 && report.paused == .lowDiskSpace && report.failed == 0)
        #expect(e.provider.evicted.isEmpty)
        #expect(!SystemCloudProvider().tracksUploads(e.cloud))
        #expect(SystemCloudProvider().freeSpace(at: e.cloud) ?? 0 > 0)
    }

    // MARK: - Files that are already there

    @Test func aForeignFileKeepsItsBytesAndLaterUpdatesGoToOurs() async throws {
        let e = try Env()
        try e.lib.addFile("Trip/IMG_1.jpg", bytes: Data("mine".utf8))
        try e.lib.addSidecar("Trip/IMG_1.xmp")
        try e.addCloudFile("Trip/img_1.JPG", "somebody else's")  // the same name on most volumes
        e.provider.makeOnlineOnly(e.cloud.appendingPathComponent("Trip/img_1.JPG"))  // another size: never read
        _ = await e.library.initialSync()

        let first = try await e.upload()
        #expect(first.uploaded == 2 && first.failed == 0)
        #expect(e.cloudFiles() == ["Trip/IMG_1 (2).jpg", "Trip/IMG_1 (2).xmp", "Trip/img_1.JPG"])
        #expect(try await e.cloudPath(of: "Trip/IMG_1.jpg") == "Trip/IMG_1 (2).jpg")

        try Data("mine, edited".utf8).write(to: e.lib.url("Trip/IMG_1.jpg"))
        #expect(try await e.upload().uploaded == 1)
        #expect(e.cloudFiles().count == 3)
        #expect(e.cloudText("Trip/IMG_1 (2).jpg") == "mine, edited")
        #expect(e.cloudText("Trip/img_1.JPG") == "somebody else's")
    }

    @Test func aPhotosFilesShareTheirNumber() async throws {
        let e = try Env()
        try e.lib.addFakeRaw("IMG_1.CR2")
        try e.lib.addFile("IMG_1.jpg", bytes: Data("mine".utf8))
        try e.addCloudFile("IMG_1.jpg", "somebody else's")
        _ = await e.library.initialSync()
        #expect(try await e.upload().uploaded == 2)
        #expect(e.cloudFiles() == ["IMG_1 (2).CR2", "IMG_1 (2).jpg", "IMG_1.jpg"])
        try e.lib.addSidecar("IMG_1.xmp")
        _ = await e.library.initialSync()
        #expect(try await e.upload().uploaded == 1)
        #expect(e.cloudFiles().contains("IMG_1 (2).xmp"))
    }

    @Test func aCopyChangedInTheCloudIsKeptAndTheSidecarMovesWithThePhoto() async throws {
        let e = try Env()
        try e.lib.addFile("IMG_1.jpg", bytes: Data("mine".utf8))
        try e.lib.addSidecar("IMG_1.xmp")
        _ = await e.library.initialSync()
        #expect(try await e.upload().uploaded == 2)
        chmod(e.cloud.appendingPathComponent("IMG_1.jpg").path, 0o644)
        try e.addCloudFile("IMG_1.jpg", "edited in the cloud")

        try Data("edited here".utf8).write(to: e.lib.url("IMG_1.jpg"))
        #expect(try await e.upload().uploaded == 2)
        #expect(e.cloudText("IMG_1.jpg") == "edited in the cloud")
        #expect(e.cloudText("IMG_1 (2).jpg") == "edited here")
        #expect(e.cloudFiles().contains("IMG_1 (2).xmp"))
        #expect(try await e.upload().uploaded == 0)
    }

    @Test func sameSizeButAnotherTimeIsComparedByContent() async throws {
        let e = try Env()
        try e.lib.addFile("IMG_1.jpg", bytes: Data("same".utf8))
        try e.lib.addFile("IMG_2.jpg", bytes: Data("mine".utf8))
        try e.addCloudFile("IMG_1.jpg", "same", modified: Date(timeIntervalSince1970: 1000))
        try e.addCloudFile("IMG_2.jpg", "else", modified: Date(timeIntervalSince1970: 1000))
        _ = await e.library.initialSync()
        #expect(try await e.upload().uploaded == 1)
        #expect(e.cloudFiles() == ["IMG_1.jpg", "IMG_2 (2).jpg", "IMG_2.jpg"])
        #expect(e.cloudText("IMG_2.jpg") == "else")
        #expect(e.provider.evicted == ["IMG_2 (2).jpg"])  // a file only found there stays as it is

        // Found, not uploaded: a later edit goes next to it.
        try Data("edited".utf8).write(to: e.lib.url("IMG_1.jpg"))
        #expect(try await e.upload().uploaded == 1)
        #expect(e.cloudText("IMG_1.jpg") == "same" && e.cloudText("IMG_1 (2).jpg") == "edited")
    }

    @Test func aFileThatAppearsDuringTheCopyIsKept() async throws {
        let e = try Env()
        try e.lib.addFile("IMG_1.jpg", bytes: Data("mine".utf8))
        _ = await e.library.initialSync()
        let theirs = e.cloud.appendingPathComponent("IMG_1.jpg")
        e.provider.onAsk = {  // asked for the free space after the name was found free
            if !FileManager.default.fileExists(atPath: theirs.path) { try? Data("theirs!".utf8).write(to: theirs) }
        }
        #expect(try await e.upload().uploaded == 1)
        #expect(e.cloudText("IMG_1.jpg") == "theirs!" && e.cloudText("IMG_1 (2).jpg") == "mine")
    }

    @Test func anIndexRebuildReadsNothingOnline() async throws {
        let e = try Env()
        try e.lib.addFile("Trip/IMG_1.jpg", bytes: Data("one".utf8))
        try e.lib.addSidecar("Trip/IMG_1.xmp")
        try e.lib.addFile("IMG_2.jpg", bytes: Data("two".utf8))
        try e.lib.addFile("IMG_3.jpg", bytes: Data("three".utf8))
        try e.addCloudFile("IMG_3.jpg", "not three")
        // The server kept whole seconds only.
        try e.setModified(e.lib.url("IMG_2.jpg"), Date(timeIntervalSince1970: 1_700_000_000.7))
        _ = await e.library.initialSync()
        #expect(try await e.upload().uploaded == 4)
        try e.setModified(e.cloud.appendingPathComponent("IMG_2.jpg"), Date(timeIntervalSince1970: 1_700_000_000))
        try e.lib.addSidecar("Trip/IMG_1.xmp", rating: 3, tags: ["changed since"])
        let before = e.cloudFiles()

        let index = try await e.rebuiltIndex()
        let report = try await e.uploader(index: index).run()
        // Evicted files can't be opened here, so reading one would have failed. The photo isn't sent again for its
        // sidecar's sake.
        #expect(report.uploaded == 1 && report.failed == 0 && report.paused == nil)
        #expect(e.cloudFiles() == (before + ["Trip/IMG_1 (2).xmp"]).sorted())
    }

    // MARK: - Moves

    private func uploadState(_ e: Env) async throws -> [String: UploadRow] { try await UploadRow.all(e.library.index) }

    private func isFolder(_ e: Env, _ path: String) -> Bool {
        var isDir: ObjCBool = false
        return FileManager.default.fileExists(atPath: e.cloud.appendingPathComponent(path).path, isDirectory: &isDir) && isDir.boolValue
    }

    @Test(arguments: ["Loupe", "Finder"]) func aMovedPhotoTakesItsCopyAlong(by mover: String) async throws {
        let e = try Env()
        try e.lib.addFile("Trip/IMG_1.jpg", bytes: Data("one".utf8))
        try e.lib.addSidecar("Trip/IMG_1.xmp", rating: 2)
        try e.lib.addFile("Trip/IMG_2.jpg", bytes: Data("two".utf8))
        try FileManager.default.createDirectory(at: e.lib.url("Sea"), withIntermediateDirectories: true)
        _ = await e.library.initialSync()
        #expect(try await e.upload().uploaded == 3)

        if mover == "Loupe" {
            #expect(await e.library.move([try #require(try e.library.index.photo(key: "Trip/IMG_1")?.id)], toFolder: "Sea").isEmpty)
        } else {
            for name in ["IMG_1.jpg", "IMG_1.xmp"] {
                try FileManager.default.moveItem(at: e.lib.url("Trip/" + name), to: e.lib.url("Sea/" + name))
            }
            _ = await e.library.initialSync()
        }
        let report = try await e.upload()
        #expect(report.uploaded == 0 && report.failed == 0 && report.paused == nil)
        #expect(e.cloudFiles() == ["Sea/IMG_1.jpg", "Sea/IMG_1.xmp", "Trip/IMG_2.jpg"])
        let records = try await uploadState(e)
        #expect(records.keys.sorted() == ["Sea/IMG_1.jpg", "Sea/IMG_1.xmp", "Trip/IMG_2.jpg"])
        #expect(records["Sea/IMG_1.jpg"]?.cloudPath == "Sea/IMG_1.jpg" && records["Sea/IMG_1.jpg"]?.isOurs == true)
        // Confirmed again at its new place, then made online-only there.
        #expect(records["Sea/IMG_1.jpg"]?.confirmedAt != nil)
        #expect(e.provider.evicted.filter { $0.hasPrefix("Sea/") } == ["Sea/IMG_1.jpg", "Sea/IMG_1.xmp"])
        #expect(e.cloudText("Sea/IMG_1.jpg") == "one")
        #expect(try await e.upload().uploaded == 0)
    }

    @Test(arguments: ["Loupe", "Finder"]) func aRenamedFolderIsRenamedInTheCloudAndTheEmptyOneGoes(by mover: String) async throws {
        let e = try Env()
        try e.lib.addFile("Trip/IMG_1.jpg", bytes: Data("one".utf8))
        try e.lib.addSidecar("Trip/IMG_1.xmp")
        try e.lib.addFile("Trip/Day 2/IMG_2.jpg", bytes: Data("two".utf8))
        _ = await e.library.initialSync()
        #expect(try await e.upload().uploaded == 3)

        if mover == "Loupe" {
            #expect(try await e.library.renameFolder("Trip", to: "Iceland") == "Iceland")
        } else {
            try FileManager.default.moveItem(at: e.lib.url("Trip"), to: e.lib.url("Iceland"))
            _ = await e.library.initialSync()
        }
        #expect(try await e.upload().uploaded == 0)
        #expect(e.cloudFiles() == ["Iceland/Day 2/IMG_2.jpg", "Iceland/IMG_1.jpg", "Iceland/IMG_1.xmp"])
        #expect(!isFolder(e, "Trip"))
    }

    @Test func aFolderWithAnythingElseInItStays() async throws {
        let e = try Env()
        try e.lib.addFile("Trip/IMG_1.jpg", bytes: Data("one".utf8))
        try FileManager.default.createDirectory(at: e.lib.url("Sea"), withIntermediateDirectories: true)
        _ = await e.library.initialSync()
        #expect(try await e.upload().uploaded == 1)
        try e.addCloudFile("Trip/.DS_Store", "theirs")
        try FileManager.default.moveItem(at: e.lib.url("Trip/IMG_1.jpg"), to: e.lib.url("Sea/IMG_1.jpg"))
        _ = await e.library.initialSync()
        #expect(try await e.upload().uploaded == 0)
        #expect(e.cloudFiles() == ["Sea/IMG_1.jpg", "Trip/.DS_Store"])
        // Nor the upload folder itself.
        try FileManager.default.moveItem(at: e.lib.url("Sea/IMG_1.jpg"), to: e.lib.url("IMG_1.jpg"))
        try e.lib.remove("Sea")
        try FileManager.default.removeItem(at: e.cloud.appendingPathComponent("Trip"))
        _ = await e.library.initialSync()
        #expect(try await e.upload().uploaded == 0)
        #expect(e.cloudFiles() == ["IMG_1.jpg"] && !isFolder(e, "Sea"))
        try FileManager.default.moveItem(at: e.lib.url("IMG_1.jpg"), to: e.lib.url("Trip/IMG_1.jpg"))
        _ = await e.library.initialSync()
        #expect(try await e.upload().uploaded == 0)
        #expect(e.cloudFiles() == ["Trip/IMG_1.jpg"] && isFolder(e, ""))
    }

    @Test func aMovedCopyNeverReplacesAFileAndGetsTheNextName() async throws {
        let e = try Env()
        try e.lib.addFile("Trip/IMG_1.jpg", bytes: Data("one".utf8))
        try e.lib.addSidecar("Trip/IMG_1.xmp")
        try FileManager.default.createDirectory(at: e.lib.url("Sea"), withIntermediateDirectories: true)
        _ = await e.library.initialSync()
        #expect(try await e.upload().uploaded == 2)
        try e.addCloudFile("Sea/IMG_1.jpg", "somebody else's")

        #expect(await e.library.move([try #require(try e.library.index.photo(key: "Trip/IMG_1")?.id)], toFolder: "Sea").isEmpty)
        #expect(try await e.upload().uploaded == 0)
        #expect(e.cloudFiles() == ["Sea/IMG_1 (2).jpg", "Sea/IMG_1 (2).xmp", "Sea/IMG_1.jpg"])
        #expect(e.cloudText("Sea/IMG_1.jpg") == "somebody else's" && e.cloudText("Sea/IMG_1 (2).jpg") == "one")
        #expect(try await e.cloudPath(of: "Sea/IMG_1.jpg") == "Sea/IMG_1 (2).jpg")
    }

    @Test func aChangedFileIsUploadedAndTheOldCopyStays() async throws {
        let e = try Env()
        try e.lib.addFile("Trip/IMG_1.jpg", bytes: Data("one".utf8))
        try FileManager.default.createDirectory(at: e.lib.url("Sea"), withIntermediateDirectories: true)
        _ = await e.library.initialSync()
        #expect(try await e.upload().uploaded == 1)
        try FileManager.default.moveItem(at: e.lib.url("Trip/IMG_1.jpg"), to: e.lib.url("Sea/IMG_1.jpg"))
        try Data("two".utf8).write(to: e.lib.url("Sea/IMG_1.jpg"))  // the same size
        _ = await e.library.initialSync()
        #expect(try await e.upload().uploaded == 1)
        #expect(e.cloudFiles() == ["Sea/IMG_1.jpg", "Trip/IMG_1.jpg"])
        #expect(e.cloudText("Trip/IMG_1.jpg") == "one" && e.cloudText("Sea/IMG_1.jpg") == "two")
    }

    @Test func onlyLoupesCopyAsItLeftItIsMoved() async throws {
        let e = try Env()
        try e.lib.addFile("Trip/IMG_1.jpg", bytes: Data("one".utf8))
        try e.lib.addFile("Trip/IMG_2.jpg", bytes: Data("two".utf8))
        try e.addCloudFile("Trip/IMG_2.jpg", "two")  // found there, not uploaded
        try FileManager.default.createDirectory(at: e.lib.url("Sea"), withIntermediateDirectories: true)
        _ = await e.library.initialSync()
        #expect(try await e.upload().uploaded == 1)
        let ours = e.cloud.appendingPathComponent("Trip/IMG_1.jpg")
        chmod(ours.path, 0o644)
        try e.setModified(ours, Date(timeIntervalSince1970: 1000))  // touched in the cloud since
        for name in ["IMG_1.jpg", "IMG_2.jpg"] {
            try FileManager.default.moveItem(at: e.lib.url("Trip/" + name), to: e.lib.url("Sea/" + name))
        }
        _ = await e.library.initialSync()
        #expect(try await e.upload().uploaded == 2)
        #expect(e.cloudFiles() == ["Sea/IMG_1.jpg", "Sea/IMG_2.jpg", "Trip/IMG_1.jpg", "Trip/IMG_2.jpg"])
    }

    @Test func twoFilesWithTheSameContentShareNoCopy() async throws {
        let e = try Env()
        try e.lib.addFile("Trip/IMG_1.jpg", bytes: Data("one".utf8))
        _ = await e.library.initialSync()
        #expect(try await e.upload().uploaded == 1)
        try FileManager.default.createDirectory(at: e.lib.url("Sea"), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: e.lib.url("Trip/IMG_1.jpg"), to: e.lib.url("Sea/IMG_1.jpg"))
        try FileManager.default.moveItem(at: e.lib.url("Trip/IMG_1.jpg"), to: e.lib.url("Hill.jpg"))
        _ = await e.library.initialSync()
        #expect(try await e.upload().uploaded == 1)
        #expect(e.cloudFiles() == ["Hill.jpg", "Sea/IMG_1.jpg"])
        let records = try await uploadState(e)
        #expect(Set(records.values.map(\.cloudPath)) == ["Hill.jpg", "Sea/IMG_1.jpg"])
    }

    @Test func aMoveCutOffBeforeItWasWrittenDownIsStillLoupes() async throws {
        let e = try Env()
        try e.lib.addFile("Trip/IMG_1.jpg", bytes: Data("one".utf8))
        _ = await e.library.initialSync()
        #expect(try await e.upload().uploaded == 1)
        try FileManager.default.moveItem(at: e.lib.url("Trip"), to: e.lib.url("Sea"))
        _ = await e.library.initialSync()
        // As a pass leaves it when it stops right after moving the copy.
        try FileManager.default.moveItem(at: e.cloud.appendingPathComponent("Trip"), to: e.cloud.appendingPathComponent("Sea"))
        #expect(try await e.upload().uploaded == 0)
        let records = try await uploadState(e)
        #expect(records.keys.sorted() == ["Sea/IMG_1.jpg"])
        let record = try #require(records["Sea/IMG_1.jpg"])
        #expect(record.isOurs && record.sha256 != nil && record.confirmedAt != nil)
        #expect(e.provider.evicted == ["Sea/IMG_1.jpg", "Trip/IMG_1.jpg"])
    }

    @Test func aCopyOfADeletedFileStaysForItsTwin() async throws {
        let e = try Env()
        try e.lib.addFile("Trip/IMG_1.jpg", bytes: Data("one".utf8))
        _ = await e.library.initialSync()
        #expect(try await e.upload().uploaded == 1)
        #expect(await e.library.delete([try #require(try e.library.index.photo(key: "Trip/IMG_1")?.id)]).isEmpty)
        try e.lib.addFile("Sea/IMG_1.jpg", bytes: Data("one".utf8))  // the same file, imported again
        _ = await e.library.initialSync()
        #expect(try await e.upload().uploaded == 1)
        #expect(e.cloudFiles() == ["Sea/IMG_1.jpg", "Trip/IMG_1.jpg"])
    }

    @Test func aDeletedPhotosCopyStays() async throws {
        let e = try Env()
        try e.lib.addFile("Trip/IMG_1.jpg", bytes: Data("one".utf8))
        _ = await e.library.initialSync()
        #expect(try await e.upload().uploaded == 1)
        #expect(await e.library.delete([try #require(try e.library.index.photo(key: "Trip/IMG_1")?.id)]).isEmpty)
        #expect(try await e.upload().uploaded == 0)
        #expect(e.cloudFiles() == ["Trip/IMG_1.jpg"])
    }

    @Test func aMovedCopyIsConfirmedAgainBeforeItCounts() async throws {
        let e = try Env()
        try e.lib.addFile("Trip/IMG_1.jpg", bytes: Data("one".utf8))
        _ = await e.library.initialSync()
        #expect(try await e.upload().uploaded == 1)
        try FileManager.default.moveItem(at: e.lib.url("Trip"), to: e.lib.url("Sea"))
        _ = await e.library.initialSync()
        e.provider.confirmsAfter = nil  // the sync app is closed
        var limits = Env.limits
        limits.stallTimeout = .milliseconds(50)
        let report = try await e.upload(limits)
        #expect(report.uploaded == 0 && report.paused == .noConfirmation)
        #expect(e.cloudFiles() == ["Sea/IMG_1.jpg"])
        let record = try #require(try await uploadState(e)["Sea/IMG_1.jpg"])
        #expect(record.confirmedAt == nil && record.isOurs && record.sha256 != nil)
        func removable() throws -> Int {
            try e.library.index.removable(
                folder: CloudUploader.recordedPath(of: e.cloud), days: 30, root: e.lib.root, now: Date(), ignoringAge: true
            ).free.count
        }
        #expect(try removable() == 0)

        e.provider.confirmsAfter = 1
        #expect(try await e.upload().paused == nil)
        #expect(try await uploadState(e)["Sea/IMG_1.jpg"]?.confirmedAt != nil)
        #expect(try removable() == 1)
    }

    // MARK: - Locked originals, temp files, cancelling

    @Test func lockedOriginalsUploadAndStayLocked() async throws {
        let e = try Env()
        let original = try e.lib.addFile("IMG_1.jpg", bytes: Data("locked".utf8))
        _ = await e.library.initialSync()
        try FileManager.default.setAttributes([.immutable: true], ofItemAtPath: original.path)
        defer { try? FileManager.default.setAttributes([.immutable: false], ofItemAtPath: original.path) }
        let report = try await e.upload()
        #expect(report.uploaded == 1 && report.failed == 0)
        #expect(e.cloudFiles() == ["IMG_1.jpg"])
        #expect(try FileManager.default.attributesOfItem(atPath: original.path)[.immutable] as? Bool == true)
        #expect(try FileManager.default.attributesOfItem(
            atPath: e.cloud.appendingPathComponent("IMG_1.jpg").path)[.immutable] as? Bool == false)
    }

    @Test func onlyOldTempFilesOfOursAreRemoved() async throws {
        let e = try Env()
        try e.lib.addFile("Trip/IMG_1.jpg", bytes: Data("one".utf8))
        _ = await e.library.initialSync()
        let temp = "Trip/.loupe-upload-\(UUID().uuidString)"
        // A copy keeps its original's old dates, so those don't say how old the temp file is.
        try e.addCloudFile(temp, "partial", modified: Date(timeIntervalSince1970: 1000))
        try e.addCloudFile("Trip/.loupe-upload-notes", "theirs")
        try FileManager.default.setAttributes(
            [.immutable: true], ofItemAtPath: e.cloud.appendingPathComponent(temp).path)
        _ = try await e.upload()
        #expect(e.cloudFiles().contains(temp))  // made just now: maybe another pass's

        var limits = Env.limits
        limits.staleTempAge = -1
        _ = try await e.upload(limits)
        #expect(e.cloudFiles().contains(temp))  // only a full check looks for them
        limits.fullCheckInterval = 0
        _ = try await e.upload(limits)
        #expect(e.cloudFiles() == ["Trip/.loupe-upload-notes", "Trip/IMG_1.jpg"])
    }

    // MARK: - Asking the cloud little

    /// Photos in three folders, uploaded and confirmed; the first pass was a full check.
    private func backedUp() async throws -> Env {
        let e = try Env()
        for path in ["IMG_1.jpg", "Trip/IMG_2.jpg", "Trip/Day 2/IMG_3.jpg", "Home/IMG_4.jpg"] {
            try e.lib.addFile(path, bytes: Data(path.utf8))
        }
        _ = await e.library.initialSync()
        #expect(try await e.upload().uploaded == 4)
        #expect(Set(e.provider.listed) == ["", "Trip", "Trip/Day 2", "Home"] && e.provider.listed.count == 4)
        e.provider.forgetListings()
        return e
    }

    private func lastFullCheck(_ e: Env) throws -> Date? {
        try e.library.index.lastFullCheck(ofFolder: CloudUploader.recordedPath(of: e.cloud))
    }

    private func fullCheck(_ e: Env, daysAgo days: Double) throws {
        try e.library.index.setLastFullCheck(
            Date().addingTimeInterval(-days * 86_400), ofFolder: CloudUploader.recordedPath(of: e.cloud))
    }

    @Test func aPassWithNothingNewListsNoFolder() async throws {
        let e = try await backedUp()
        #expect(try await e.upload().uploaded == 0)
        #expect(e.provider.listed == [])
    }

    @Test func aNewFileListsOnlyItsOwnFolder() async throws {
        let e = try await backedUp()
        try e.lib.addFile("Trip/IMG_5.jpg", bytes: Data("five".utf8))
        try Data("changed".utf8).write(to: e.lib.url("Trip/IMG_2.jpg"))
        _ = await e.library.initialSync()
        #expect(try await e.upload().uploaded == 2)
        #expect(e.provider.listed == ["Trip"])
    }

    @Test func aFullCheckListsEveryFolderOnceItIsDue() async throws {
        let e = try await backedUp()
        let first = try #require(try lastFullCheck(e))
        try fullCheck(e, daysAgo: 2.9)
        _ = try await e.upload()
        #expect(e.provider.listed == [])  // every 3 days unless chosen otherwise

        try fullCheck(e, daysAgo: 3.1)
        _ = try await e.upload()
        #expect(Set(e.provider.listed) == ["", "Trip", "Trip/Day 2", "Home"] && e.provider.listed.count == 4)
        #expect(try #require(try lastFullCheck(e)) >= first)
        e.provider.forgetListings()
        _ = try await e.upload()
        #expect(e.provider.listed == [])

        var daily = Env.limits
        daily.fullCheckInterval = 86_400
        try fullCheck(e, daysAgo: 1.1)
        _ = try await e.upload(daily)
        #expect(e.provider.listed.count == 4)
    }

    @Test func aForgottenFullCheckIsDue() async throws {
        let e = try await backedUp()
        try e.library.index.setLastFullCheck(nil, ofFolder: CloudUploader.recordedPath(of: e.cloud))
        let lines = Lines()
        _ = try await CloudUploader(
            index: e.library.index, root: e.lib.root, destination: e.cloud, provider: e.provider, limits: Env.limits,
            speed: CloudUploadSpeed(bytesPerSecond: nil), time: FakeTime().time, activity: lines.activity
        ).run()
        #expect(e.provider.listed.count == 4)
        #expect(lines.count(.info, .upload, "Full check started (4 folders)") == 1)
        #expect(lines.count(.success, .upload, "Full check finished (4 folders, 4 copies checked, none missing or changed); next one ") == 1)
    }

    @Test func aCopyDeletedInTheCloudIsUploadedAgainAtTheNextFullCheck() async throws {
        let e = try await backedUp()
        try FileManager.default.removeItem(at: e.cloud.appendingPathComponent("Trip/IMG_2.jpg"))
        #expect(try await e.upload().uploaded == 0)  // not looked at until the full check
        try fullCheck(e, daysAgo: 4)
        #expect(try await e.upload().uploaded == 1)
        #expect(e.cloudText("Trip/IMG_2.jpg") == "Trip/IMG_2.jpg")
        #expect(try await e.upload().uploaded == 0)
    }

    @Test func aCopyChangedInTheCloudIsFoundAtTheNextFullCheck() async throws {
        let e = try await backedUp()
        // Another size: the photo goes next to it. The same size at another time: no longer Loupe's, nothing read.
        let resized = e.cloud.appendingPathComponent("Trip/IMG_2.jpg"), touched = e.cloud.appendingPathComponent("Home/IMG_4.jpg")
        chmod(resized.path, 0o644)
        try Data("someone else's copy".utf8).write(to: resized)
        try e.setModified(touched, Date(timeIntervalSince1970: 1_000_000))
        try fullCheck(e, daysAgo: 4)
        #expect(try await e.upload().uploaded == 1)
        #expect(e.cloudText("Trip/IMG_2.jpg") == "someone else's copy")
        #expect(e.cloudText("Trip/IMG_2 (2).jpg") == "Trip/IMG_2.jpg")
        let rows = try await uploadState(e)
        #expect(rows["Home/IMG_4.jpg"]?.isOurs == false && rows["Trip/IMG_2.jpg"]?.cloudPath == "Trip/IMG_2 (2).jpg")
    }

    @Test func cancellingAtAnyPointLosesNothing() async throws {
        for stop in 1...12 {
            let e = try Env()
            for i in 1...4 { try e.lib.addFile("IMG_\(i).jpg", bytes: Data("photo \(i)".utf8)) }
            _ = await e.library.initialSync()
            var limits = Env.limits
            limits.maxFiles = 2
            let count = Counter()
            e.provider.onAsk = { if count.next() == stop { withUnsafeCurrentTask { $0?.cancel() } } }
            let uploader = e.uploader(limits)
            let task = Task { try await uploader.run() }
            do {
                _ = try await task.value
                #expect(count.next() <= stop + 1)  // cancelled by its very last question, or not at all
            } catch { #expect(error is CancellationError) }
            for path in e.cloudFiles() {  // whole files under their own names, and no temp files
                #expect(try e.cloudText(path) == String(contentsOf: e.lib.url(path), encoding: .utf8))
            }
            e.provider.onAsk = nil
            let copied = e.cloudFiles().count
            let report = try await e.upload(limits)
            #expect(report.uploaded == 4 - copied && report.failed == 0 && report.paused == nil)
            #expect(Set(e.provider.evicted).count == 4)  // what was copied before still counts as Loupe's
        }
    }

    private final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0
        func next() -> Int { lock.withLock { value += 1; return value } }
    }

    // MARK: - The record

    @Test func anotherFolderGetsEverything() async throws {
        let e = try Env()
        try e.lib.addFile("IMG_1.jpg", bytes: Data("one".utf8))
        _ = await e.library.initialSync()
        #expect(try await e.upload().uploaded == 1)
        let other = FileManager.default.temporaryDirectory.appendingPathComponent("loupe-cloud-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        e.provider.tracks = false
        #expect(try await e.uploader(to: other).run().uploaded == 1)
        #expect(try String(contentsOf: other.appendingPathComponent("IMG_1.jpg"), encoding: .utf8) == "one")
        // Both folders are remembered.
        #expect(try await e.upload().uploaded == 0)
        #expect(try await e.uploader(to: other).run().uploaded == 0)
    }

    @Test func recordsFromOlderVersionsKeepWorking() async throws {
        let e = try Env()
        for name in ["kept", "edited", "missing"] { try e.lib.addFile("\(name).jpg", bytes: Data(name.utf8)) }
        _ = await e.library.initialSync()
        // As v11 left them: copied, but one is missing in this folder (it was uploaded to an earlier one).
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("loupe-v11-\(UUID().uuidString).sqlite")
        let pool = try DatabasePool(path: url.path)
        try Schema.migrator().migrate(pool, upTo: "v11")
        try await pool.write { db in
            for name in ["kept", "edited", "missing"] {
                let path = "\(name).jpg"
                let stamp = try #require(FileHash.stamp(e.lib.url(path)))
                try db.execute(
                    sql: "INSERT INTO photo(locationId, folderPath, stem, stemKey, addedDate) VALUES ('l', '', ?, ?, 0)",
                    arguments: [name, name])
                try db.execute(
                    sql: "INSERT INTO version(photoId, path, kind, size, modified) VALUES (?, ?, 'jpeg', ?, ?)",
                    arguments: [db.lastInsertedRowID, path, stamp.size, stamp.modified])
                try db.execute(
                    sql: "INSERT INTO upload_state(path, size, modified, uploadedAt) VALUES (?, ?, ?, 5)",
                    arguments: [path, stamp.size, stamp.modified])
                if name != "missing" {
                    try FileManager.default.copyItem(at: e.lib.url(path), to: e.cloud.appendingPathComponent(path))
                }
            }
        }
        try pool.close()
        let index = try LibraryIndex(databaseURL: url)
        let migrated = try await index.dbPool.read {
            try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM upload_state WHERE cloudPath = path AND uploadedAt = 5")
        }
        #expect(migrated == 3)

        try Data("edited later".utf8).write(to: e.lib.url("edited.jpg"))
        #expect(try await e.uploader(index: index).run().uploaded == 2)  // the edited and the missing one
        #expect(e.cloudFiles() == ["edited.jpg", "kept.jpg", "missing.jpg"])  // replaced, not numbered
        #expect(e.cloudText("edited.jpg") == "edited later")
        #expect(e.provider.evicted == ["edited.jpg", "kept.jpg", "missing.jpg"])
    }

    @Test func progressSaysWhenItWaits() async throws {
        let e = try Env()
        for i in 1...3 { try e.lib.addFile("IMG_\(i).jpg", bytes: Data(count: 10)) }
        _ = await e.library.initialSync()
        let seen = Seen()
        _ = try await e.uploader().run { seen.add($0) }
        #expect(seen.all.contains { $0.done == 3 && $0.total == 3 && $0.isWaiting })
        #expect(seen.all.last.map { $0.done == 3 && !$0.isWaiting && $0.lastProgress != nil } == true)

        let again = Seen()
        _ = try await e.uploader().run { again.add($0) }  // nothing to do is no progress
        #expect(again.all.last?.done == 3 && again.all.allSatisfy { $0.lastProgress == nil })
    }

    // MARK: - Stuck copies

    /// On fake time a poll takes a second, and a copy with an error is stuck after ten.
    private static var stuckLimits: CloudUploadLimits {
        var limits = Env.limits
        limits.pollInterval = .seconds(1)
        limits.stuckAfter = .seconds(10)
        limits.stallTimeout = .seconds(30)
        return limits
    }

    private static let syncError = "The file couldn't be synchronized. (NSFileProviderErrorDomain -2005)"

    /// Cloud Activity's lines; `onLine` sees each as it comes, on the pass's thread.
    private final class Lines: @unchecked Sendable {
        private let lock = NSLock()
        private var events: [CloudActivity.Event] = []
        var onLine: (@Sendable (CloudActivity.Event) -> Void)?

        var activity: CloudActivity {
            CloudActivity { event in
                self.lock.withLock { self.events.append(event) }
                self.onLine?(event)
            }
        }

        func count(_ level: CloudActivity.Level, _ category: CloudActivity.Category, _ prefix: String) -> Int {
            lock.withLock { events.count { $0.level == level && $0.category == category && $0.message.hasPrefix(prefix) } }
        }
    }

    private func stuckUploader(
        _ e: Env, _ limits: CloudUploadLimits = stuckLimits, clock: FakeTime = FakeTime(), lines: Lines = Lines(),
        speed: CloudUploadSpeed = CloudUploadSpeed(bytesPerSecond: nil)
    ) -> CloudUploader {
        CloudUploader(
            index: e.library.index, root: e.lib.root, destination: e.cloud, provider: e.provider, limits: limits,
            speed: speed, time: clock.time, activity: lines.activity)
    }

    /// Photos with their own content, "photo 1"…
    private func photos(_ count: Int) async throws -> Env {
        let e = try Env()
        for i in 1...count { try e.lib.addFile("IMG_\(i).jpg", bytes: Data("photo \(i)".utf8)) }
        _ = await e.library.initialSync()
        return e
    }

    private func resends(_ e: Env, _ path: String) async throws -> Int? {
        try await e.library.index.dbPool.read {
            try Int.fetchOne($0, sql: "SELECT resends FROM upload_state WHERE path = ?", arguments: [path])
        }
    }

    private func failureMessage(_ e: Env, _ path: String) async throws -> String? {
        try await e.library.index.dbPool.read {
            try String.fetchOne($0, sql: "SELECT message FROM upload_failure WHERE path = ?", arguments: [path])
        }
    }

    @Test func aLastingUploadErrorSendsTheCopyAgain() async throws {
        let e = try await photos(2)
        e.provider.uploadErrors = ["IMG_1.jpg": Self.syncError]
        e.provider.unconfirmed = ["IMG_1.jpg"]
        let provider = e.provider, lines = Lines(), seen = Seen()
        lines.onLine = { event in
            guard event.message.hasPrefix("Sending IMG_1.jpg again") else { return }
            provider.uploadErrors = [:]  // a new file to the cloud, which it takes
            provider.unconfirmed = []
        }
        let report = try await stuckUploader(e, lines: lines).run { seen.add($0) }
        #expect(report.paused == nil && report.failed == 0 && report.givenUp == 0)
        #expect(lines.count(.warning, .confirm, "IMG_1.jpg is stuck: \(Self.syncError)") == 1)
        #expect(lines.count(.info, .upload, "Sending IMG_1.jpg again (1 of 3)") == 1)
        #expect(e.provider.evicted == ["IMG_1.jpg", "IMG_2.jpg"])
        #expect(e.cloudFiles() == ["IMG_1.jpg", "IMG_2.jpg"])  // the same name, and no temp file
        #expect(e.cloudText("IMG_1.jpg") == "photo 1")
        #expect(try await resends(e, "IMG_1.jpg") == 1)
        #expect(seen.all.contains { $0.stuck == 1 } && seen.all.last?.stuck == 0)
    }

    @Test func aMomentaryErrorChangesNothing() async throws {
        let e = try await photos(2)
        e.provider.uploadErrors = ["IMG_1.jpg": Self.syncError]
        e.provider.unconfirmed = ["IMG_1.jpg"]
        let provider = e.provider, clock = FakeTime(), lines = Lines()
        clock.onSleep = {
            if clock.seconds >= 5 { provider.uploadErrors = [:] }  // as iCloud right after a copy, if a little longer
            if clock.seconds >= 20 { provider.unconfirmed = [] }
        }
        let report = try await stuckUploader(e, clock: clock, lines: lines).run()
        #expect(report.paused == nil && report.failed == 0)
        #expect(lines.count(.warning, .confirm, "IMG_1.jpg is stuck") == 0 && lines.count(.info, .upload, "Sending") == 0)
        #expect(try await resends(e, "IMG_1.jpg") == 0)
        #expect(e.provider.evicted == ["IMG_1.jpg", "IMG_2.jpg"])
    }

    @Test func afterTheLastTryTheFileIsListedAndThePassEnds() async throws {
        let e = try await photos(2)
        e.provider.uploadErrors = ["IMG_1.jpg": Self.syncError]
        e.provider.unconfirmed = ["IMG_1.jpg"]
        var limits = Self.stuckLimits
        limits.maxResends = 2
        let lines = Lines()
        let report = try await stuckUploader(e, limits, lines: lines).run()
        #expect(report.paused == nil && report.failed == 1 && report.givenUp == 1)
        #expect(lines.count(.info, .upload, "Sending IMG_1.jpg again") == 2)
        #expect(lines.count(.error, .upload, "Couldn't upload IMG_1.jpg") == 1)
        #expect(try await failureMessage(e, "IMG_1.jpg")?.contains(Self.syncError) == true)
        let failing = try e.library.index.sections(for: PhotoQuery(scope: .unableToUpload)).flatMap(\.photoIDs)
        #expect(try failing.compactMap { try e.library.index.photo(id: $0)?.key } == ["IMG_1"])
        #expect(e.cloudText("IMG_1.jpg") == "photo 1")  // Loupe's copy stays
        #expect(e.provider.evicted == ["IMG_2.jpg"])

        // The next pass doesn't wait for it, and it stays listed.
        let clock = FakeTime(), later = Lines()
        let again = try await stuckUploader(e, limits, clock: clock, lines: later).run()
        #expect(again.paused == nil && again.failed == 1 && again.givenUp == 0 && clock.seconds < 10)
        #expect(later.count(.info, .upload, "Sending") == 0)
        #expect(try e.library.index.uploadFailurePhotoCount() == 1)

        // Retry Upload gives it its tries again.
        try e.library.index.retryGivenUpUploads()
        e.provider.uploadErrors = [:]
        e.provider.unconfirmed = []
        let last = try await stuckUploader(e, limits).run()
        #expect(last.failed == 0 && last.paused == nil)
        #expect(try e.library.index.uploadFailurePhotoCount() == 0)
        #expect(e.provider.evicted == ["IMG_1.jpg", "IMG_2.jpg"])
    }

    @Test func onlyLoupesOwnUnconfirmedCopyIsSentAgain() async throws {
        let e = try await photos(3)
        try e.addCloudFile("IMG_3.jpg", "photo 3")  // there already: not Loupe's
        // All three report errors; IMG_2 is confirmed all the same.
        e.provider.uploadErrors = ["IMG_1.jpg": Self.syncError, "IMG_2.jpg": Self.syncError, "IMG_3.jpg": Self.syncError]
        e.provider.unconfirmed = ["IMG_1.jpg", "IMG_3.jpg"]
        let clock = FakeTime(), lines = Lines(), cloud = e.cloud
        clock.onSleep = {  // someone changes Loupe's copy while it waits
            if clock.seconds >= 3 { try? Data("someone else's".utf8).write(to: cloud.appendingPathComponent("IMG_1.jpg")) }
        }
        let report = try await stuckUploader(e, clock: clock, lines: lines).run()
        #expect(report.paused == nil && report.failed == 0)
        #expect(lines.count(.info, .upload, "Sending") == 0 && lines.count(.warning, .confirm, "IMG_1.jpg is stuck") == 0)
        #expect(e.cloudText("IMG_1.jpg") == "someone else's" && e.cloudText("IMG_3.jpg") == "photo 3")
        #expect(e.provider.evicted == ["IMG_2.jpg"])
    }

    @Test func triesAreCountedAcrossARelaunch() async throws {
        let e = try await photos(2)
        e.provider.uploadErrors = ["IMG_1.jpg": Self.syncError]
        e.provider.unconfirmed = ["IMG_1.jpg"]
        var limits = Self.stuckLimits
        limits.maxResends = 2
        let first = Lines(), copies = Counter()
        first.onLine = { event in  // quit right after the first try
            if event.message.hasPrefix("Copied IMG_1.jpg"), copies.next() == 2 { withUnsafeCurrentTask { $0?.cancel() } }
        }
        let uploader = stuckUploader(e, limits, lines: first)
        await #expect(throws: CancellationError.self) { try await Task { try await uploader.run() }.value }
        #expect(first.count(.info, .upload, "Sending IMG_1.jpg again (1 of 2)") == 1)
        #expect(try await resends(e, "IMG_1.jpg") == 1)

        // Another uploader on the same index is what a relaunch has.
        let second = Lines()
        let report = try await stuckUploader(e, limits, lines: second).run()
        #expect(second.count(.info, .upload, "Sending IMG_1.jpg again (2 of 2)") == 1)
        #expect(second.count(.info, .upload, "Sending") == 1)
        #expect(report.givenUp == 1 && report.paused == nil)
        #expect(try await resends(e, "IMG_1.jpg") == 2)
    }

    /// A crash after the stuck copy was removed and before it was copied again: the next pass finds it gone.
    @Test func aCrashBetweenRemovingAndCopyingLosesNothing() async throws {
        let e = try await photos(2)
        e.provider.uploadErrors = ["IMG_1.jpg": Self.syncError]
        e.provider.unconfirmed = ["IMG_1.jpg"]
        let first = Lines(), index = e.library.index, copy = e.cloud.appendingPathComponent("IMG_1.jpg")
        let before = Times()  // the try as written down, and whether the copy is still there, right before the removal
        first.onLine = { event in
            guard event.message.hasPrefix("Sending IMG_1.jpg again") else { return }
            let count = try? index.dbPool.read { try Int.fetchOne($0, sql: "SELECT resends FROM upload_state WHERE path = 'IMG_1.jpg'") }
            before.add(Double(count ?? -1))
            before.add(FileManager.default.fileExists(atPath: copy.path) ? 1 : 0)
            withUnsafeCurrentTask { $0?.cancel() }
        }
        let uploader = stuckUploader(e, lines: first)
        _ = try? await Task { try await uploader.run() }.value
        #expect(before.all == [1, 1])
        try? FileManager.default.removeItem(at: copy)  // as a crash right after the removal leaves it

        e.provider.uploadErrors = [:]
        e.provider.unconfirmed = []
        let second = Lines()
        let report = try await stuckUploader(e, lines: second).run()
        #expect(second.count(.warning, .confirm, "IMG_1.jpg was removed before the cloud confirmed it") == 1)
        #expect(report.uploaded == 1 && report.failed == 0 && report.paused == nil)
        #expect(e.cloudText("IMG_1.jpg") == "photo 1")
        #expect(try String(contentsOf: e.lib.url("IMG_1.jpg"), encoding: .utf8) == "photo 1")
        #expect(e.provider.evicted == ["IMG_1.jpg", "IMG_2.jpg"])
    }

    @Test func aCopyNeverConfirmedWhileOthersAreIsSentAgain() async throws {
        let e = try Env()
        for i in 1...45 { try e.lib.addFile("IMG_\(i).jpg", bytes: Data(repeating: UInt8(i), count: 100)) }
        _ = await e.library.initialSync()
        e.provider.unconfirmed = ["IMG_1.jpg"]  // and no error
        let provider = e.provider, lines = Lines()
        lines.onLine = { event in if event.message.hasPrefix("Sending IMG_1.jpg again") { provider.unconfirmed = [] } }
        // A copy a second, each confirmed: IMG_1 has waited 30 seconds, three times `stuckAfter`, by the 31st.
        let report = try await stuckUploader(e, lines: lines, speed: CloudUploadSpeed(bytesPerSecond: 100)).run()
        #expect(report.paused == nil && report.failed == 0)
        #expect(lines.count(.warning, .confirm, "IMG_1.jpg is stuck: the cloud hasn't confirmed it") == 1)
        #expect(lines.count(.info, .upload, "Sending IMG_1.jpg again") == 1)
        #expect(e.provider.evicted.count == 45)
    }

    private final class Seen: @unchecked Sendable {
        private let lock = NSLock()
        private var values: [CloudUploadProgress] = []
        func add(_ value: CloudUploadProgress) { lock.withLock { values.append(value) } }
        var all: [CloudUploadProgress] { lock.withLock { values } }
    }
}
