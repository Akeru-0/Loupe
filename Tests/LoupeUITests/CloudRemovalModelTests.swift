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
        #expect(isHere && model.keepOnlyInCloud.isEmpty && model.settingsRequests == requests)
        #expect(model.cloudAlert == CloudAlert(
            title: "Free up space on this Mac is off",
            message: "Your own photos leave this Mac only when it is on. Turn it on in Settings ▸ Cloud once the cloud's disk is "
                + "backed up.",
            opensSettings: true, dismiss: "Cancel"))
        model.answerCloudAlert(openingSettings: false)  // Cancel changes nothing
        #expect(model.cloudAlert == nil && model.settingsRequests == requests && model.keepOnlyInCloud.isEmpty)
        #expect(await model.library?.apply([.setKeepLocal(true)], to: [id]).isEmpty == true)
        await model.switchToCloudOnly([try #require(try model.library?.index.photo(id: id))])
        #expect(try model.library?.index.photo(id: id)?.keepLocal == true)  // the mark stays too
        model.answerCloudAlert(openingSettings: true)
        #expect(model.cloudAlert == nil && model.settingsRequests == requests + 1 && model.settingsTab == .cloud)
        #expect(await model.library?.apply([.setKeepLocal(false)], to: [id]).isEmpty == true)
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
        try await wait { model.uploadTask == nil }
        model.keepOnlyInCloud([id])
        #expect(model.cloudAlert == CloudAlert(
            title: "This photo stays on this Mac",
            message: "1 favorite stays on this Mac. Favorites and edited photos stay as set in Settings ▸ Cloud.",
            opensSettings: true, dismiss: "OK"))
        #expect(model.keepOnlyInCloud.isEmpty && model.uploadTask == nil && isHere)
        // One that becomes a favorite meanwhile still stays, and the report says why.
        model.cloudAlert = nil
        #expect(await model.library?.apply([.setFavorite(false)], to: [id]).isEmpty == true)
        model.keepOnlyInCloud([id])
        #expect(await model.library?.apply([.setFavorite(true)], to: [id]).isEmpty == true)
        try await wait { model.notice == "1 photo stays on this Mac: favorite." }
        #expect(isHere)
        await model.library?.stop()
    }

    /// As the removal does: an open photo is skipped while it is open, stays chosen, and leaves after it was closed.
    @Test func anOpenPhotoLeavesOnceClosed() async throws {
        let (model, id, _) = try await backedUp()
        model.viewerPhotoID = id
        #expect(model.photosInUse() == [id])
        model.turnOnRemoval(cloudIsBackedUp: true)
        try await wait { model.uploadTask == nil }
        let photo = try #require(try model.library?.index.photo(id: id))
        let item = try #require(model.cloudMenuItems(for: [photo]).last)
        #expect(item.isEnabled && item.toolTip == nil)
        model.keepOnlyInCloud([id])
        #expect(model.notice == "The original leaves this Mac once the backup has finished and Cloudy has confirmed it. "
            + "1 open photo leaves once it's closed.")
        try await wait { model.notice?.hasPrefix("1 photo stays") == true && model.uploadTask == nil }
        #expect(model.notice == "1 photo stays on this Mac: open, locked or just changed. Loupe tries again after the next backup.")
        #expect(isHere && model.keepOnlyInCloud == [id])
        model.viewerPhotoID = nil
        model.scheduleUpload()  // as every hour while photos are chosen
        try await wait { !isHere && model.uploadTask == nil }
        #expect(model.keepOnlyInCloud.isEmpty)
        await model.library?.stop()
    }

    @Test func anotherAppMayHaveItOpen() async throws {
        let (model, id, _) = try await backedUp()
        try await model.withOriginals(of: [id]) {}  // an editor may still have it
        #expect(model.photosInUse() == [id])
        await model.library?.stop()
    }

    // MARK: - Keep favorites / edited photos on this Mac

    /// IMG_1 plain, IMG_2 a favorite, IMG_3 edited (with IMG_3-edited.jpg), IMG_4 both; backed up.
    private func backedUpFour() async throws -> (AppModel, [Int64]) {
        for name in ["IMG_2", "IMG_3", "IMG_4"] { try lib.addJPEG("\(name).jpg") }
        try lib.addJPEG("IMG_3-edited.jpg", width: 50)
        try lib.addJPEG("IMG_4-edited.jpg", width: 50)
        let (model, _, _) = try await backedUp()
        let library = try #require(model.library)
        let ids = try ["IMG_1", "IMG_2", "IMG_3", "IMG_4"].map { try #require(try library.index.photo(key: $0)?.id) }
        #expect(await library.apply([.setFavorite(true)], to: [ids[1], ids[3]]).isEmpty)
        return (model, ids)
    }

    private func photos(_ model: AppModel, _ ids: [Int64]) throws -> [PhotoRecord] {
        try ids.map { try #require(try model.library?.index.photo(id: $0)) }
    }

    @Test func theSettingsAreOnAndKeptPerLibrary() async throws {
        let (model, _, _) = try await backedUp()
        #expect(model.keeping == KeepRule.Choices(favorites: true, edited: true))
        model.setKeeping(KeepRule.Choices(favorites: false, edited: true))
        await model.library?.stop()
        #expect(AppModel(preferences: preferences, rootOverride: nil, supportDirectory: dir, cacheDirectory: dir).keeping.favorites == false)
        #expect(AppModel(preferences: preferences, rootOverride: "/other", supportDirectory: dir, cacheDirectory: dir).keeping == KeepRule.Choices())
    }

    @Test func removingOlderPhotosIsOffUntilTurnedOnPerLibrary() async throws {
        let (model, _, _) = try await backedUp()
        model.turnOnRemoval(cloudIsBackedUp: true)
        #expect(!model.removesOld)
        #expect(model.cloudSavingsText == "Photos leave this Mac only when you choose Keep Only in Cloud.")
        #expect(model.stayCaption == "Chosen photos still stay if they are favorites, edited, open, in Recently Deleted, or not "
            + "confirmed by Cloudy.")
        model.setRemovesOld(true)
        #expect(model.removesOld && model.cloudSavingsText != "Photos leave this Mac only when you choose Keep Only in Cloud.")
        #expect(model.stayCaption.contains("taken or added in this time"))
        try await wait { model.uploadTask == nil }
        await model.library?.stop()
        #expect(AppModel(preferences: preferences, rootOverride: nil, supportDirectory: dir, cacheDirectory: dir).removesOld)
        #expect(!AppModel(preferences: preferences, rootOverride: "/other", supportDirectory: dir, cacheDirectory: dir).removesOld)
    }

    @Test func keepOnlyInCloudIsGreyedOutForWhatTheSettingsKeep() async throws {
        let (model, ids) = try await backedUpFour()
        func item(_ chosen: [Int64]) throws -> NSMenuItem { try #require(model.cloudMenuItems(for: try photos(model, chosen)).last) }
        // Free up space off: nothing of one's own can go.
        #expect(try model.cloudMenuItems(for: try photos(model, ids)).map(\.title) == ["Download Original", "Keep on This Mac", "Keep Only in Cloud"])
        #expect(try !item(ids).isEnabled && item(ids).toolTip == "Turn on “Free up space on this Mac” in Settings ▸ Cloud.")
        model.turnOnRemoval(cloudIsBackedUp: true)
        try await wait { model.uploadTask == nil }
        #expect(try item([ids[1]]).isEnabled == false)
        #expect(try item([ids[1]]).toolTip == "Favorites stay on this Mac. Turn off “Keep favorites on this Mac” in Settings ▸ Cloud.")
        #expect(try item([ids[2]]).toolTip == "Edited photos stay on this Mac. Turn off “Keep edited photos on this Mac” in Settings ▸ Cloud.")
        #expect(try item([ids[1], ids[2], ids[3]]).toolTip == "Favorites and edited photos stay on this Mac. Turn off “Keep favorites "
            + "on this Mac” and “Keep edited photos on this Mac” in Settings ▸ Cloud.")
        #expect(try item([ids[0], ids[1]]).isEnabled && item([ids[0], ids[1]]).toolTip == nil)
        model.setKeeping(KeepRule.Choices(favorites: false, edited: true))
        #expect(try item([ids[1]]).isEnabled && item([ids[1]]).toolTip == nil)
        #expect(try !item([ids[3]]).isEnabled)  // edited too
        #expect(try item([ids[3]]).toolTip == "Edited photos stay on this Mac. Turn off “Keep edited photos on this Mac” in Settings ▸ Cloud.")
        model.setKeeping(KeepRule.Choices(favorites: false, edited: false))
        #expect(try item([ids[2]]).isEnabled && item([ids[3]]).isEnabled)
        await model.library?.stop()
    }

    @Test func aMixedSelectionSaysWhatStays() async throws {
        let (model, ids) = try await backedUpFour()
        model.turnOnRemoval(cloudIsBackedUp: true)
        try await wait { model.uploadTask == nil }
        await model.switchToCloudOnly(try photos(model, ids))
        #expect(model.notice == "1 original leaves this Mac once the backup has finished and Cloudy has confirmed it. "
            + "2 favorites and 1 edited photo stay on this Mac.")
        #expect(model.keepOnlyInCloud == [ids[0]])
        try await wait { !isHere && model.uploadTask == nil }
        #expect(model.notice == "1 photo is now only in Cloudy. The originals wait 7 days on this Mac.")
        #expect(try photos(model, ids).map { $0.cloudID != nil } == [true, false, false, false])
        await model.library?.stop()
    }

    @Test func whileABackupRunsItSaysSo() async throws {
        let (model, id, _) = try await backedUp()
        model.turnOnRemoval(cloudIsBackedUp: true)
        try await wait { model.uploadTask == nil }
        model.scheduleUpload()
        #expect(model.uploadTask != nil)
        model.keepOnlyInCloud([id])
        #expect(model.notice == "The original leaves this Mac after the backup that's running now has finished.")
        try await wait { !isHere && model.uploadTask == nil }
        await model.library?.stop()
    }

    /// Off: favorites and edited photos go, and aren't brought back for being one. On again: they come back.
    @Test func turnedOffTheyGoAndTurnedOnAgainTheyComeBack() async throws {
        let (model, ids) = try await backedUpFour()
        let library = try #require(model.library)
        model.setKeeping(KeepRule.Choices(favorites: false, edited: false))
        model.turnOnRemoval(cloudIsBackedUp: true)
        try await wait { model.uploadTask == nil }
        await model.switchToCloudOnly(try photos(model, ids))
        #expect(model.notice?.hasPrefix("The originals leave this Mac") == true)
        try await wait { model.uploadTask == nil && model.holdingStatus.files == 6 }
        #expect(try photos(model, ids).allSatisfy { $0.cloudID != nil })
        // Being a favorite doesn't bring it back now.
        #expect(await library.apply([.setFavorite(true)], to: [ids[0]]).isEmpty)
        model.downloadWantedOriginals(retrying: true)
        #expect(!model.cloudDownloads.isActive(ids[0]) && !isHere)
        model.setKeeping(KeepRule.Choices(favorites: true, edited: false))
        try await wait { isHere && (try? photos(model, [ids[1], ids[3]]).allSatisfy { $0.cloudID == nil }) == true }
        #expect(try photos(model, [ids[2]]).allSatisfy { $0.cloudID != nil })
        model.setKeeping(KeepRule.Choices())
        try await wait { (try? photos(model, ids).allSatisfy { $0.cloudID == nil }) == true }
        #expect(FileManager.default.fileExists(atPath: lib.url("IMG_3-edited.jpg").path))
        await library.stop()
    }

    @Test func theStayTexts() {
        #expect(AppModel.stayText([.favorite, .favorite, .edited]) == "2 favorites and 1 edited photo stay on this Mac.")
        #expect(AppModel.stayText([.otherApp]) == "1 photo with another app's sidecar stays on this Mac.")
        #expect(AppModel.stayText([.edited, .deleted, .otherApp, .otherApp])
            == "1 edited photo, 2 photos with another app's sidecar and 1 photo in Recently Deleted stay on this Mac.")
        #expect(AppModel.stayTip([.edited], KeepRule.Choices(edited: false)) == "Edited photos stay on this Mac.")
        #expect(AppModel.stayTip([.favorite, .deleted], KeepRule.Choices())
            == "1 favorite and 1 photo in Recently Deleted stay on this Mac. Turn off “Keep favorites on this Mac” in Settings ▸ Cloud.")
    }

    /// Chosen photos stay chosen over a relaunch, by key, until they have left.
    @Test func chosenPhotosAreKeptUntilTheyLeave() async throws {
        let (model, id, _) = try await backedUp()
        model.turnOnRemoval(cloudIsBackedUp: true)
        try await wait { model.uploadTask == nil }
        model.viewerPhotoID = id  // so it can't leave yet
        model.keepOnlyInCloud([id])
        try await wait { model.notice?.hasPrefix("1 photo stays") == true && model.uploadTask == nil }
        model.viewerPhotoID = nil  // or the next launch shows it again
        await model.library?.stop()
        #expect(preferences.string(forKey: "cloud.keepOnlyInCloud") != nil)
        let again = try await open()
        try await wait { !isHere && again.uploadTask == nil }
        #expect(again.keepOnlyInCloud.isEmpty && preferences.string(forKey: "cloud.keepOnlyInCloud") == "{}")
        await again.library?.stop()
    }

    /// Keep Only in Cloud takes back Keep on This Mac only for the photos it chooses.
    @Test func onlyChosenPhotosAreUnmarked() async throws {
        let (model, ids) = try await backedUpFour()
        let library = try #require(model.library)
        model.turnOnRemoval(cloudIsBackedUp: true)
        try await wait { model.uploadTask == nil }
        #expect(await library.apply([.setKeepLocal(true)], to: [ids[0], ids[1]]).isEmpty)
        await model.switchToCloudOnly(try photos(model, [ids[0], ids[1]]))
        #expect(try photos(model, [ids[0], ids[1]]).map(\.keepLocal) == [false, true])  // the favorite stays, and stays marked
        #expect(model.keepOnlyInCloud == [ids[0]])
        try await wait { model.uploadTask == nil }
        await library.stop()
    }

    /// While Free up space is off, its hidden settings don't keep originals away.
    @Test func turnedOffTheHiddenSettingsDontCount() async throws {
        let (model, ids) = try await backedUpFour()
        model.setKeeping(KeepRule.Choices(favorites: false, edited: false))
        model.turnOnRemoval(cloudIsBackedUp: true)
        try await wait { model.uploadTask == nil }
        model.keepOnlyInCloud([ids[1]])
        try await wait { model.uploadTask == nil && (try? photos(model, [ids[1]]).first?.cloudID != nil) == true }
        model.turnOffRemoval()
        try await wait { (try? photos(model, [ids[1]]).first?.cloudID == nil) == true }
        #expect(FileManager.default.fileExists(atPath: lib.url("IMG_2.jpg").path))
        await model.library?.stop()
    }

    /// A stricter setting stops a removal that runs, which starts again by the new settings.
    @Test func aStricterSettingRestartsARemovalThatRuns() async throws {
        let (model, _, _) = try await backedUp()
        model.turnOnRemoval(cloudIsBackedUp: true)
        try await wait { model.uploadTask == nil }
        model.setKeeping(KeepRule.Choices(favorites: false))
        let changes: [() -> Void] = [{ model.setKeeping(KeepRule.Choices()) }, { model.setRemovesOld(true); model.setRemovesOld(false) }]
        for stricter in changes {
            let running = Task<Void, Never> { try? await Task.sleep(for: .seconds(60)) }
            (model.uploadTask, model.isFreeingSpace) = (running, true)
            stricter()
            #expect(running.isCancelled && model.uploadTask != nil)
            model.isFreeingSpace = false
            try await wait { model.uploadTask == nil }
        }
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
