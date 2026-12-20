import Foundation
import LoupeCore
import LoupeFeatures
import LoupeIndex
import LoupeTestSupport
import Testing
@testable import LoupeUI

private final class MemoryPreferences: PreferenceStore, @unchecked Sendable {
    private var values: [String: Any] = [:]
    func string(forKey key: String) -> String? { values[key] as? String }
    func bool(forKey key: String) -> Bool? { values[key] as? Bool }
    func set(_ value: String?, forKey key: String) { values[key] = value }
    func set(_ value: Bool, forKey key: String) { values[key] = value }
}

/// A plain folder on a volume whose free space the test sets.
private final class FakeVolume: CloudProvider, @unchecked Sendable {
    private let lock = NSLock()
    private var isFull: Bool
    init(isFull: Bool) { self.isFull = isFull }
    func free() { lock.withLock { isFull = false } }
    func tracksUploads(_ folder: URL) -> Bool { false }
    func isUploaded(_ file: URL) -> Bool { false }
    func evict(_ file: URL) throws {}
    func freeSpace(at folder: URL) -> Int64? { lock.withLock { isFull ? 0 : .max } }
}

/// A cloud that confirms everything but IMG_1.jpg, which it can't upload, however often it is sent.
private final class StuckCloud: CloudProvider, @unchecked Sendable {
    func tracksUploads(_ folder: URL) -> Bool { true }
    func isUploaded(_ file: URL) -> Bool { file.lastPathComponent != "IMG_1.jpg" }
    func uploadError(_ file: URL) -> String? { file.lastPathComponent == "IMG_1.jpg" ? "Can't sync (Domain -2005)" : nil }
    func evict(_ file: URL) throws {}
    func freeSpace(at folder: URL) -> Int64? { .max }
}

/// Notices as they were posted, and the last one's click.
@MainActor private final class FakeNotifier: UploadNotifier {
    var posted: [(text: String, target: UploadNoticeTarget)] = []
    var click: ((UploadNoticeTarget) -> Void)?
    func post(_ text: String, opens target: UploadNoticeTarget, onClick: @escaping @MainActor @Sendable (UploadNoticeTarget) -> Void) {
        posted.append((text, target))
        click = onClick
    }
}

/// A connection the test plugs in and out.
@MainActor private final class FakeNetwork: NetworkConnection {
    private var onChange: (@MainActor @Sendable (Bool) -> Void)?
    var isOnline = true { didSet { onChange?(isOnline) } }
    func observe(_ onChange: @escaping @MainActor @Sendable (Bool) -> Void) {
        self.onChange = onChange
        onChange(isOnline)
    }
}

/// A paused upload goes on by itself.
@MainActor @Suite struct CloudUploadRetryTests {
    private let lib: TestLibrary
    private let dir: URL
    private let cloud: URL
    private let volume: FakeVolume

    init() throws {
        lib = try TestLibrary()
        try lib.addJPEG("IMG_1.jpg")
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("loupe-retry-\(UUID().uuidString)")
        cloud = dir.appendingPathComponent("cloud")
        try FileManager.default.createDirectory(at: cloud, withIntermediateDirectories: true)
        volume = FakeVolume(isFull: true)
    }

    /// A model whose library is open; `retry` is how long it waits after a pause.
    private func openModel(retry: Duration) async throws -> AppModel {
        let preferences = MemoryPreferences()
        preferences.set(
            String(decoding: try JSONEncoder().encode(LibrarySettings(rootPath: lib.root.path)), as: UTF8.self),
            forKey: AppModel.settingsKey)
        let model = AppModel(preferences: preferences, rootOverride: nil, supportDirectory: dir, cacheDirectory: dir)
        model.uploadProvider = volume
        model.uploadRetryDelay = retry
        model.uploadAwake = KeepAwake(power: FakePower(), reason: "test")
        var settings = model.settings
        settings.editMarkers.append("_test")  // opens the library, as `launch()` does
        model.updateSettings(settings)
        try await wait { model.library != nil && !model.isScanning }
        return model
    }

    private func wait(_ condition: () -> Bool) async throws {
        for _ in 0..<1500 where !condition() { try await Task.sleep(for: .milliseconds(10)) }
        try #require(condition())
    }

    private func report(_ model: AppModel) -> CloudUploadReport? {
        if case .finished(let report, _) = model.uploadStatus { report } else { nil }
    }

    private var isCopied: Bool { FileManager.default.fileExists(atPath: cloud.appendingPathComponent("IMG_1.jpg").path) }

    @Test func aPausedPassTriesAgainAndFinishes() async throws {
        let model = try await openModel(retry: .milliseconds(300))
        model.setUploadFolder(cloud)
        try await wait { report(model)?.paused == .lowDiskSpace }
        #expect(model.uploadRetry != nil && !isCopied)
        volume.free()
        try await wait { report(model)?.uploaded == 1 }
        #expect(report(model)?.paused == nil && isCopied)
        #expect(model.uploadRetry == nil)  // a finished pass schedules none
        await model.library?.stop()
    }

    /// The line at the bottom of the sidebar (`UploadStatusBar`).
    @Test func failedFilesAreOneClickAway() async throws {
        let model = try await openModel(retry: .seconds(60))
        let photo = lib.root.appendingPathComponent("IMG_1.jpg").path
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: photo)  // can't be read
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: photo) }
        volume.free()
        model.setUploadFolder(cloud)
        try await wait { report(model)?.failed == 1 && model.sidebar.flatMap(\.items).contains { $0.scope == .unableToUpload } }
        #expect(model.uploadSummary?.text == "1 file not uploaded")
        let requests = model.settingsRequests
        model.showUploadDetails()
        #expect(model.query.scope == .unableToUpload && model.settingsRequests == requests)
        await model.library?.stop()
    }

    /// Utilities ▸ Not Backed Up comes and goes with the upload folder; Settings ▸ Sidebar can hide it.
    @Test func notBackedUpFollowsTheUploadFolder() async throws {
        let model = try await openModel(retry: .seconds(60))
        func notBackedUp() -> SidebarItem? { model.sidebarGroups.flatMap(\.items).first { $0.id == "not-backed-up" } }
        try await wait { !model.sidebar.isEmpty }
        #expect(notBackedUp() == nil)
        model.setUploadFolder(cloud)
        try await wait { notBackedUp() != nil }
        let backup = CloudBackup(folder: CloudUploader.recordedPath(of: cloud))
        #expect(notBackedUp()?.badge == 1 && notBackedUp()?.scope == .notBackedUp(backup))
        model.selectedItemID = "not-backed-up"
        try await wait { model.query.scope == .notBackedUp(backup) }
        model.setShownInSidebar("not-backed-up", false)
        #expect(notBackedUp() == nil && model.selectedItemID == "library")
        model.setShownInSidebar("not-backed-up", true)
        model.setUploadFolder(nil)
        try await wait { model.sidebar.flatMap(\.items).allSatisfy { $0.id != "not-backed-up" } }
        await model.library?.stop()
    }

    @Test func theSpeedLimitIsSavedForAllLibraries() throws {
        let preferences = MemoryPreferences()
        func makeModel(_ root: String) -> AppModel {
            AppModel(preferences: preferences, rootOverride: root, supportDirectory: dir, cacheDirectory: dir)
        }
        let model = makeModel("/a")
        #expect(model.uploadSpeed == 5 && model.uploadSpeedLimit.bytesPerSecond == 5_000_000)
        model.setUploadSpeed(2)
        #expect(model.uploadSpeedLimit.bytesPerSecond == 2_000_000)  // what a running pass reads
        #expect(makeModel("/b").uploadSpeedLimit.bytesPerSecond == 2_000_000)
        model.setUploadSpeed(0)
        let next = makeModel("/b")
        #expect(next.uploadSpeed == 0 && next.uploadSpeedLimit.bytesPerSecond == nil)
    }

    @Test func howOftenTheWholeBackupIsCheckedIsSavedForAllLibraries() throws {
        let preferences = MemoryPreferences()
        let model = AppModel(preferences: preferences, rootOverride: "/a", supportDirectory: dir, cacheDirectory: dir)
        #expect(model.fullCheckDays == 3)
        model.setFullCheckDays(7)
        #expect(AppModel(preferences: preferences, rootOverride: "/b", supportDirectory: dir, cacheDirectory: dir).fullCheckDays == 7)
    }

    @Test func checkNowAndTheChosenIntervalStartAFullCheck() async throws {
        volume.free()
        let model = try await openModel(retry: .seconds(60))
        let index = try #require(model.library?.index)
        let folder = CloudUploader.recordedPath(of: cloud)
        let long = Date(timeIntervalSinceNow: -100_000)
        try index.setLastFullCheck(long, ofFolder: folder)  // from an earlier time with this folder
        model.setUploadFolder(cloud)
        try await wait { report(model)?.uploaded == 1 }
        #expect(try #require(try index.lastFullCheck(ofFolder: folder)) > long)  // a newly chosen folder's first pass

        try index.setLastFullCheck(long, ofFolder: folder)
        model.tryUploadNow()
        try await wait { report(model) != nil && model.uploadTask == nil }
        #expect(abs(try #require(try index.lastFullCheck(ofFolder: folder)).timeIntervalSince(long)) < 0.01)  // not due for 3 days
        model.setFullCheckDays(1)
        model.tryUploadNow()
        try await wait { ((try? index.lastFullCheck(ofFolder: folder)) ?? nil).map { $0 > Date(timeIntervalSinceNow: -60) } == true }

        let recent = Date(timeIntervalSinceNow: -60)
        try index.setLastFullCheck(recent, ofFolder: folder)
        model.checkWholeBackupNow()
        try await wait { ((try? index.lastFullCheck(ofFolder: folder)) ?? nil).map { $0 > recent.addingTimeInterval(1) } == true }
        await model.library?.stop()
    }

    @Test func aMissingFolderIsTriedAgain() async throws {
        volume.free()
        try FileManager.default.removeItem(at: cloud)
        let model = try await openModel(retry: .milliseconds(300))
        model.setUploadFolder(cloud)
        try await wait { if case .unavailable = model.uploadStatus { true } else { false } }
        #expect(model.uploadStatusText.contains("tries again in 15 minutes"))
        try FileManager.default.createDirectory(at: cloud, withIntermediateDirectories: true)
        try await wait { report(model)?.uploaded == 1 }
        #expect(model.uploadRetry == nil)

        // A folder inside the library stays wrong, however often it is tried.
        let inside = lib.url("Backup")
        try FileManager.default.createDirectory(at: inside, withIntermediateDirectories: true)
        model.setUploadFolder(inside)
        try await wait { if case .unavailable = model.uploadStatus { true } else { false } }
        #expect(model.uploadRetry == nil && !model.uploadStatusText.contains("tries again"))
        await model.library?.stop()
    }

    @Test func turningOffCancelsTheRetry() async throws {
        let model = try await openModel(retry: .seconds(1))
        model.setUploadFolder(cloud)
        try await wait { model.uploadRetry != nil }
        let retry = try #require(model.uploadRetry)
        model.setUploadFolder(nil)
        #expect(retry.isCancelled && model.uploadRetry == nil && model.uploadRetryWait == nil)
        await retry.value
        #expect(model.uploadTask == nil && model.uploadStatus == .off)
        await model.library?.stop()
    }

    @Test func anotherLibraryCancelsTheRetry() async throws {
        let model = try await openModel(retry: .seconds(1))
        model.setUploadFolder(cloud)
        try await wait { model.uploadRetry != nil }
        let retry = try #require(model.uploadRetry)
        let other = try TestLibrary()
        model.updateSettings(LibrarySettings(rootPath: other.root.path))
        #expect(retry.isCancelled && model.uploadRetry == nil)
        await retry.value
        #expect(model.uploadTask == nil)
        try await wait { model.library != nil && !model.isScanning }
        await model.library?.stop()
    }

    @Test func anEarlierPassReplacesTheRetry() async throws {
        let model = try await openModel(retry: .seconds(60))
        model.setUploadFolder(cloud)
        try await wait { model.uploadRetry != nil }
        let retry = try #require(model.uploadRetry)
        let waiting = try #require(model.uploadRetryWait)
        #expect(abs(waiting.duration - 60) < 0.01 && abs(waiting.start.timeIntervalSinceNow) < 5)
        #expect(model.uploadSummary?.retry == waiting)
        volume.free()
        model.scheduleUpload()  // Upload Now, or Try Now
        #expect(retry.isCancelled && model.uploadRetry == nil && model.uploadRetryWait == nil)
        try await wait { report(model)?.uploaded == 1 }
        #expect(model.uploadRetry == nil)
        await model.library?.stop()
    }

    /// No connection: the next try waits; when it comes back, Loupe tries again within seconds.
    @Test func theConnectionComingBackTriesAgainSoon() async throws {
        volume.free()
        try FileManager.default.removeItem(at: cloud)
        let model = try await openModel(retry: .seconds(60))
        let network = FakeNetwork()
        model.network = network
        model.uploadReconnectDelay = .milliseconds(100)
        model.watchNetwork()
        network.isOnline = false
        model.setUploadFolder(cloud)
        try await wait { model.uploadRetry != nil }
        let retry = try #require(model.uploadRetry)
        #expect(model.uploadSummary?.text.hasPrefix("Offline · trying again at ") == true)
        try FileManager.default.createDirectory(at: cloud, withIntermediateDirectories: true)
        network.isOnline = false  // no news isn't a reason to try
        try await Task.sleep(for: .milliseconds(500))
        #expect(model.uploadRetry == retry && model.uploadTask == nil && !isCopied)
        network.isOnline = true
        #expect(retry.isCancelled && model.uploadRetryWait.map { $0.duration < 1 } == true)
        try await wait { report(model)?.uploaded == 1 }
        #expect(model.uploadRetry == nil && model.uploadRetryWait == nil)
        await model.library?.stop()
    }

    /// Cloud Activity has the pass, the wait for the next try, the connection, and Try Now.
    @Test func cloudActivitySaysWhenItTriesAgainAndWhy() async throws {
        let model = try await openModel(retry: .seconds(60))
        let network = FakeNetwork()
        model.network = network
        model.watchNetwork()
        model.setUploadFolder(cloud)
        try await wait { report(model)?.paused == .lowDiskSpace && model.uploadRetry != nil }
        network.isOnline = false
        network.isOnline = true
        model.tryUploadNow()
        func lines() -> [String] { model.cloudActivityLog.lines.map { "\($0.event.category.label) \($0.event.message)" } }
        try await wait { lines().contains("RETRY Try Now") }
        let all = lines()
        #expect(all.contains { $0.hasPrefix("UPLOAD Pass started: 1 file in the library") })
        #expect(all.contains { $0.hasPrefix("UPLOAD Paused: low disk space") })
        #expect(all.contains { $0.hasPrefix("RETRY Next try at ") && $0.hasSuffix("(in 1 min)") })
        #expect(all.contains("NETWORK Offline") && all.contains("NETWORK Back online"))
        #expect(all.firstIndex(of: "NETWORK Offline")! < all.firstIndex(of: "NETWORK Back online")!)
        await model.library?.stop()
    }

    /// Low disk space doesn't come back with the connection; nor does anything happen without a waiting retry.
    @Test func theConnectionAloneStartsNoPass() async throws {
        let model = try await openModel(retry: .seconds(60))
        let network = FakeNetwork()
        model.network = network
        model.uploadReconnectDelay = .milliseconds(10)
        model.watchNetwork()
        model.setUploadFolder(cloud)
        try await wait { report(model)?.paused == .lowDiskSpace && model.uploadRetry != nil }
        let retry = try #require(model.uploadRetry)
        network.isOnline = false
        network.isOnline = true
        try await Task.sleep(for: .milliseconds(300))
        #expect(model.uploadRetry == retry && !retry.isCancelled && model.uploadTask == nil)
        model.setUploadFolder(nil)
        network.isOnline = false
        network.isOnline = true
        try await Task.sleep(for: .milliseconds(300))
        #expect(model.uploadTask == nil && model.uploadStatus == .off)
        await model.library?.stop()
    }

    /// A pass where IMG_1 is stuck, sent again once and given up on.
    private func stuckPass(appIsActive: Bool) async throws -> (AppModel, FakeNotifier) {
        try lib.addJPEG("IMG_2.jpg")
        let model = try await openModel(retry: .seconds(60))
        let notifier = FakeNotifier()
        model.uploadNotifier = notifier
        model.appIsActive = { appIsActive }
        model.uploadProvider = StuckCloud()
        model.uploadSpeed = 0
        var limits = CloudUploadLimits()
        limits.reserve = 0
        limits.pollInterval = .milliseconds(20)
        limits.stuckAfter = .milliseconds(200)
        limits.maxResends = 1
        model.uploadLimits = limits
        model.setUploadFolder(cloud)
        try await wait { report(model)?.givenUp == 1 && model.sidebar.flatMap(\.items).contains { $0.scope == .unableToUpload } }
        return (model, notifier)
    }

    @Test func aStuckFileInTheBackgroundAndGivingUpPostOneNoticeEach() async throws {
        let (model, notifier) = try await stuckPass(appIsActive: false)
        #expect(notifier.posted.map(\.target) == [.cloudActivity, .unableToUpload])  // stuck twice, posted once
        #expect(notifier.posted.first?.text == "\(model.cloudName) can't upload 1 file. Loupe is sending it again.")
        #expect(model.uploadSummary?.text == "1 file not uploaded")
        let requests = model.cloudActivityRequests
        notifier.click?(.cloudActivity)
        #expect(model.cloudActivityRequests == requests + 1)
        notifier.click?(.unableToUpload)
        #expect(model.query.scope == .unableToUpload)
        await model.library?.stop()
    }

    @Test func inFrontOnlyGivingUpIsPosted() async throws {
        let (model, notifier) = try await stuckPass(appIsActive: true)
        #expect(notifier.posted.map(\.target) == [.unableToUpload])
        await model.library?.stop()
    }
}
