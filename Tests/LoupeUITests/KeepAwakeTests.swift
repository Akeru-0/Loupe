import Foundation
import LoupeCore
import LoupeFeatures
import LoupeIndex
import LoupeTestSupport
import Testing
@testable import LoupeUI

/// A Mac whose plug the test pulls. Nothing real is kept awake.
@MainActor final class FakePower: SystemPower {
    private var onChange: (@MainActor @Sendable () -> Void)?
    private(set) var held = Set<UInt32>()
    private(set) var taken: UInt32 = 0
    private(set) var most = 0
    var isObserved: Bool { onChange != nil }
    var isOnMains: Bool { didSet { onChange?() } }

    init(isOnMains: Bool = true) { self.isOnMains = isOnMains }

    func observe(_ onChange: (@MainActor @Sendable () -> Void)?) { self.onChange = onChange }

    func preventSleep(reason: String) -> UInt32? {
        taken += 1
        held.insert(taken)
        most = max(most, held.count)
        return taken
    }

    func allowSleep(_ assertion: UInt32) { #expect(held.remove(assertion) != nil) }
}

private final class MemoryPreferences: PreferenceStore, @unchecked Sendable {
    private var values: [String: Any] = [:]
    func string(forKey key: String) -> String? { values[key] as? String }
    func bool(forKey key: String) -> Bool? { values[key] as? Bool }
    func set(_ value: String?, forKey key: String) { values[key] = value }
    func set(_ value: Bool, forKey key: String) { values[key] = value }
}

/// A cloud whose answers the test sets.
private final class FakeCloud: CloudProvider, @unchecked Sendable {
    private let lock = NSLock()
    private var full = false, confirming = true
    var isFull: Bool {
        get { lock.withLock { full } }
        set { lock.withLock { full = newValue } }
    }
    var confirms: Bool {
        get { lock.withLock { confirming } }
        set { lock.withLock { confirming = newValue } }
    }
    func tracksUploads(_ folder: URL) -> Bool { true }
    func isUploaded(_ file: URL) -> Bool { confirms }
    func evict(_ file: URL) throws {}
    func freeSpace(at folder: URL) -> Int64? { isFull ? 0 : .max }
}

/// The Mac stays awake for an upload, if it is plugged in.
@MainActor @Suite struct KeepAwakeTests {
    private let lib: TestLibrary
    private let dir: URL
    private let cloud: URL
    private let provider = FakeCloud()
    private let power = FakePower()

    init() throws {
        lib = try TestLibrary()
        try lib.addJPEG("IMG_1.jpg")
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("loupe-awake-\(UUID().uuidString)")
        cloud = dir.appendingPathComponent("cloud")
        try FileManager.default.createDirectory(at: cloud, withIntermediateDirectories: true)
    }

    private func openModel() async throws -> AppModel {
        let preferences = MemoryPreferences()
        preferences.set(
            String(decoding: try JSONEncoder().encode(LibrarySettings(rootPath: lib.root.path)), as: UTF8.self),
            forKey: AppModel.settingsKey)
        let model = AppModel(preferences: preferences, rootOverride: nil, supportDirectory: dir, cacheDirectory: dir)
        model.uploadProvider = provider
        model.uploadAwake = KeepAwake(power: power, reason: "test")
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

    private var isIdle: Bool { power.held.isEmpty && !power.isObserved }

    @Test func onlyWhileWantedAndPluggedIn() {
        let awake = KeepAwake(power: power, reason: "test")
        #expect(isIdle)
        awake.isWanted = true
        awake.isWanted = true
        #expect(power.held.count == 1)
        power.isOnMains = false
        #expect(power.held.isEmpty)
        power.isOnMains = true
        power.isOnMains = true  // said twice
        #expect(power.held.count == 1 && power.taken == 2)
        awake.isWanted = false
        #expect(isIdle)
        power.isOnMains = false
        power.isOnMains = true
        #expect(isIdle && power.most == 1)
    }

    @Test func aPassHoldsItUntilItFinishes() async throws {
        let model = try await openModel()
        #expect(isIdle)
        provider.confirms = false
        model.setUploadFolder(cloud)
        #expect(power.held.count == 1)
        try await wait { if case .running(let p) = model.uploadStatus { p.isWaiting } else { false } }
        #expect(power.held.count == 1)
        power.isOnMains = false
        #expect(power.held.isEmpty)
        power.isOnMains = true
        #expect(power.held.count == 1)
        provider.confirms = true
        try await wait { if case .finished(let report, _) = model.uploadStatus { report.paused == nil } else { false } }
        #expect(isIdle && power.most == 1 && model.uploadLastProgress == nil)
        await model.library?.stop()
    }

    @Test func nothingIsHeldOnBattery() async throws {
        power.isOnMains = false
        let model = try await openModel()
        model.setUploadFolder(cloud)
        try await wait { if case .finished = model.uploadStatus { true } else { false } }
        #expect(power.taken == 0)
        await model.library?.stop()
    }

    @Test func aFailureReleasesIt() async throws {
        let inside = lib.url("Backup")
        try FileManager.default.createDirectory(at: inside, withIntermediateDirectories: true)
        let model = try await openModel()
        model.setUploadFolder(inside)
        #expect(power.held.count == 1)
        try await wait { if case .unavailable = model.uploadStatus { true } else { false } }
        #expect(isIdle)
        await model.library?.stop()
    }

    @Test func turningOffAndAnotherLibraryReleaseIt() async throws {
        let model = try await openModel()
        provider.confirms = false
        model.setUploadFolder(cloud)
        #expect(power.held.count == 1)
        model.setUploadFolder(nil)
        #expect(isIdle)
        model.setUploadFolder(cloud)
        #expect(power.held.count == 1)
        let other = try TestLibrary()
        model.updateSettings(LibrarySettings(rootPath: other.root.path))
        #expect(isIdle)
        try await wait { model.library != nil && !model.isScanning }
        #expect(isIdle && power.most == 1)
        await model.library?.stop()
    }

    @Test func lowSpaceLetsTheMacSleep() async throws {
        provider.isFull = true
        let model = try await openModel()
        model.setUploadFolder(cloud)
        try await wait { model.uploadRetry != nil }
        #expect(isIdle)
        await model.library?.stop()
    }

    /// The folder is missing, so each pass ends at once with a retry.
    @Test func aRetryIsWaitedForAwakeUpToTheLimit() async throws {
        try FileManager.default.removeItem(at: cloud)
        let model = try await openModel()
        model.uploadRetryDelay = .milliseconds(200)
        model.uploadAwakeLimit = .seconds(8)  // two passes of 2 seconds fit easily
        model.setUploadFolder(cloud)
        try await wait { model.uploadRetry != nil }
        #expect(power.held.count == 1)
        let since = try #require(model.uploadLastProgress)
        try await wait { model.uploadRetry == nil }  // the retry's pass
        #expect(power.held.count == 1 && model.uploadLastProgress == since)  // still the same standstill

        model.uploadRetryDelay = .seconds(60)
        try await wait { model.uploadRetry != nil }
        #expect(power.held.count == 1)
        try await wait { power.held.isEmpty }  // the limit, in the middle of the wait
        #expect(Date().timeIntervalSince(since) >= 7.9 && model.uploadRetry != nil)

        model.scheduleUpload()
        #expect(power.held.count == 1)  // a pass always holds it
        try await wait { model.uploadRetry != nil }
        #expect(isIdle)  // but no more waiting awake
        #expect(power.most == 1)

        try FileManager.default.createDirectory(at: cloud, withIntermediateDirectories: true)
        provider.confirms = false
        model.scheduleUpload()
        try await wait { model.uploadLastProgress.map { $0 > since } == true }  // a copy starts the count again
        model.setUploadFolder(nil)
        #expect(isIdle)
        await model.library?.stop()
    }
}
