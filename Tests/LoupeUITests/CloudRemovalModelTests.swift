import AppKit
import Foundation
import LoupeCore
import LoupeFeatures
import LoupeTestSupport
import Testing
@testable import LoupeIndex
@testable import LoupeUI

private final class MemoryPreferences: PreferenceStore, @unchecked Sendable {
    private var values: [String: Any] = [:]
    func string(forKey key: String) -> String? { values[key] as? String }
    func bool(forKey key: String) -> Bool? { values[key] as? Bool }
    func set(_ value: String?, forKey key: String) { values[key] = value }
    func set(_ value: Bool, forKey key: String) { values[key] = value }
}

private final class FakeCloud: CloudProvider, @unchecked Sendable {
    private let lock = NSLock()
    private var _tracks = true
    var tracks: Bool { get { lock.withLock { _tracks } } set { lock.withLock { _tracks = newValue } } }
    func tracksUploads(_ folder: URL) -> Bool { tracks }
    func isUploaded(_ file: URL) -> Bool { FileManager.default.fileExists(atPath: file.path) }
    func evict(_ file: URL) throws {}
    func freeSpace(at folder: URL) -> Int64? { .max }
}

/// The switch, and what the app does around `Library.removeOriginals`.
@MainActor @Suite struct CloudRemovalModelTests {
    private let lib: TestLibrary
    private let dir: URL
    private let cloudFolder: URL
    private let cloud = FakeCloud()
    private let preferences = MemoryPreferences()

    init() throws {
        _ = NSApplication.shared
        lib = try TestLibrary()
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("loupe-removal-\(UUID().uuidString)")
        cloudFolder = dir.appendingPathComponent("Cloudy")
        try FileManager.default.createDirectory(at: cloudFolder, withIntermediateDirectories: true)
    }

    private func wait(_ condition: () -> Bool, line: Int = #line) async throws {
        for _ in 0..<1500 where !condition() { try await Task.sleep(for: .milliseconds(10)) }
        try #require(condition(), "line \(line)")
    }

    private func open() async throws -> AppModel {
        preferences.set(
            String(decoding: try JSONEncoder().encode(LibrarySettings(rootPath: lib.root.path)), as: UTF8.self),
            forKey: AppModel.settingsKey)
        let model = AppModel(preferences: preferences, rootOverride: nil, supportDirectory: dir, cacheDirectory: dir)
        model.uploadProvider = cloud
        model.uploadAwake = KeepAwake(power: FakePower(), reason: "test")
        var settings = model.settings
        settings.editMarkers.append("_test")  // opens the library, as `launch()` does
        model.updateSettings(settings)
        try await wait { model.library != nil && !model.isScanning }
        return model
    }

    private func backedUp() async throws -> (AppModel, Int64, Data) {
        let data = try Data(contentsOf: lib.addJPEG("IMG_1.jpg"))
        let model = try await open()
        model.setUploadFolder(cloudFolder)
        try await wait { model.uploadTask == nil && isFinished(model) }
        return (model, try #require(try model.library?.index.photo(key: "IMG_1")?.id), data)
    }

    private func isFinished(_ model: AppModel) -> Bool { if case .finished = model.uploadStatus { true } else { false } }
    private var isHere: Bool { FileManager.default.fileExists(atPath: lib.url("IMG_1.jpg").path) }
    private func titles(_ model: AppModel, _ id: Int64) throws -> [String] {
        model.cloudMenuItems(for: [try #require(try model.library?.index.photo(id: id))]).map(\.title)
    }

    @Test func itIsOffUntilTheBackupIsConfirmed() async throws {
        let (model, id, _) = try await backedUp()
        #expect(!model.removesOriginals)
        let photo = try #require(try model.library?.index.photo(id: id)), requests = model.settingsRequests
        await model.switchToCloudOnly([photo])  // only says where to turn it on
        #expect(isHere && model.keepOnlyInCloud.isEmpty && model.settingsRequests == requests + 1)
        #expect(model.notice?.contains("Free up space on this Mac") == true)
        model.keepOnlyInCloud([id])
        #expect(model.keepOnlyInCloud.isEmpty)
        model.turnOnRemoval(cloudIsBackedUp: false)
        #expect(!model.removesOriginals)
        model.turnOnRemoval(cloudIsBackedUp: true)
        #expect(model.removesOriginals)
        try await wait { model.uploadTask == nil }
        #expect(isHere)  // recent

        // Per library, and kept.
        await model.library?.stop()
        #expect(AppModel(preferences: preferences, rootOverride: nil, supportDirectory: dir, cacheDirectory: dir).removesOriginals)
        #expect(!AppModel(preferences: preferences, rootOverride: "/other", supportDirectory: dir, cacheDirectory: dir).removesOriginals)
    }

    @Test func keepOnlyInCloudAndPutAllBack() async throws {
        let (model, id, data) = try await backedUp()
        model.turnOnRemoval(cloudIsBackedUp: true)
        #expect(await model.library?.apply([.setKeepLocal(true)], to: [id]).isEmpty == true)
        await model.switchToCloudOnly([try #require(try model.library?.index.photo(id: id))])  // takes the mark back
        try await wait { !isHere && model.holdingStatus.files == 1 && model.uploadTask == nil }
        #expect(model.notice == "1 photo is now only in Cloudy. The originals wait 7 days on this Mac.")
        #expect(try titles(model, id) == ["Download Original", "Keep on This Mac", "Keep Only in Cloud"])
        let text = model.holdingText(now: Date(timeIntervalSince1970: 0))
        #expect(text.hasPrefix("1 removed original (") && text.contains("freed around") && text.contains("while this Mac is on"))

        model.turnOffRemoval()
        #expect(!model.removesOriginals && model.removalProblem == nil)
        #expect(model.holdingText().contains("Nothing is deleted from it while this is off."))
        await model.putAllBack()
        #expect(try Data(contentsOf: lib.url("IMG_1.jpg")) == data && model.holdingText().isEmpty)
        await model.library?.stop()
    }

    @Test func favoritesSayWhyTheyStay() async throws {
        let (model, id, _) = try await backedUp()
        #expect(await model.library?.apply([.setFavorite(true)], to: [id]).isEmpty == true)
        model.turnOnRemoval(cloudIsBackedUp: true)
        model.keepOnlyInCloud([id])
        try await wait { model.notice == "1 photo stays on this Mac: favorite." }
        #expect(isHere)
        await model.library?.stop()
    }

    @Test func anOpenPhotoStays() async throws {
        let (model, id, _) = try await backedUp()
        model.viewerPhotoID = id
        #expect(model.photosInUse() == [id])
        model.turnOnRemoval(cloudIsBackedUp: true)
        model.keepOnlyInCloud([id])
        try await wait { model.notice == "1 photo stays on this Mac: open, locked or just changed." }
        #expect(isHere)
        model.viewerPhotoID = nil
        try await model.withOriginals(of: [id]) {}  // an editor may still have it
        #expect(model.photosInUse() == [id])
        await model.library?.stop()
    }

    @Test func aProblemTurnsItOffAndSaysWhy() async throws {
        let (model, id, _) = try await backedUp()
        try await model.library?.index.dbPool.write { try $0.execute(sql: "UPDATE upload_state SET sha256 = 'other'") }
        model.turnOnRemoval(cloudIsBackedUp: true)
        model.keepOnlyInCloud([id])
        try await wait { !model.removesOriginals && model.uploadTask == nil }
        #expect(isHere && model.removalProblem == .contentDiffers)
        #expect(model.alertMessage?.hasPrefix("Loupe stopped removing originals from this Mac.") == true)
        await model.library?.stop()
    }

    @Test func notForAFolderThatCantConfirm() async throws {
        cloud.tracks = false
        let (model, _, _) = try await backedUp()
        await model.refreshRemoval()
        #expect(model.removalUnavailable?.contains("can't confirm") == true)
        model.turnOnRemoval(cloudIsBackedUp: true)
        #expect(!model.removesOriginals)
        await model.library?.stop()
    }

    @Test func anotherFolderTurnsItOff() async throws {
        let (model, _, _) = try await backedUp()
        model.turnOnRemoval(cloudIsBackedUp: true)
        let other = dir.appendingPathComponent("Other")
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        model.setUploadFolder(other)
        #expect(!model.removesOriginals)
        model.setUploadFolder(cloudFolder)
        #expect(!model.removesOriginals)  // it must be confirmed again
        await model.library?.stop()
    }
}
