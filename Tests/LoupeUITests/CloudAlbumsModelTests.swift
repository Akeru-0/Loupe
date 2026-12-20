import AppKit
import Foundation
import LoupeCore
import LoupeFeatures
import LoupeMedia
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

/// A cloud that has everything it is given, whose phone folder may be in another cloud.
private final class FakeCloud: CloudProvider, CloudPreviewSource, @unchecked Sendable {
    private let lock = NSLock()
    private var _sameCloud = true
    var sameCloud: Bool { get { lock.withLock { _sameCloud } } set { lock.withLock { _sameCloud = newValue } } }
    func tracksUploads(_ folder: URL) -> Bool { true }
    func isUploaded(_ file: URL) -> Bool { FileManager.default.fileExists(atPath: file.path) }
    func evict(_ file: URL) throws {}
    func freeSpace(at folder: URL) -> Int64? { .max }
    func isSameCloud(_ a: URL, _ b: URL) -> Bool { sameCloud }
    func picture(of file: URL, maxPixelSize: Int) async -> CGImage? { nil }
}

/// Cloud albums in the app: an album's storage, either way, and photos dropped on albums or added with Add to.
@MainActor @Suite struct CloudAlbumsModelTests {
    private let lib: TestLibrary, phone: TestLibrary
    private let dir: URL
    private let cloudFolder: URL
    private let cloud = FakeCloud()
    private let preferences = MemoryPreferences()
    private static let phoneName = "19-10-16 11-16-34 0188", secondName = "20-01-02 03-04-05 0001"

    init() throws {
        _ = NSApplication.shared
        (lib, phone) = (try TestLibrary(), try TestLibrary())
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("loupe-albums-\(UUID().uuidString)")
        cloudFolder = dir.appendingPathComponent("Cloudy")
        try FileManager.default.createDirectory(at: cloudFolder, withIntermediateDirectories: true)
    }

    private func wait(_ condition: () -> Bool, line: Int = #line) async throws {
        for _ in 0..<1500 where !condition() { try await Task.sleep(for: .milliseconds(10)) }
        try #require(condition(), "line \(line)")
    }

    /// Trip/IMG_1 and Trip/IMG_2 (a favorite) and IMG_3 at the top, backed up, with Free up space on.
    private func open() async throws -> (AppModel, Library) {
        try lib.addJPEG("Trip/IMG_1.jpg")
        try lib.addJPEG("Trip/IMG_2.jpg", width: 50)
        try lib.addJPEG("IMG_3.jpg", width: 60)
        preferences.set(
            String(decoding: try JSONEncoder().encode(LibrarySettings(rootPath: lib.root.path)), as: UTF8.self),
            forKey: AppModel.settingsKey)
        let model = AppModel(preferences: preferences, rootOverride: nil, supportDirectory: dir, cacheDirectory: dir)
        model.uploadProvider = cloud
        model.previewSource = cloud
        model.uploadAwake = KeepAwake(power: FakePower(), reason: "test")
        var settings = model.settings
        settings.editMarkers.append("_test")  // opens the library, as `launch()` does
        model.updateSettings(settings)
        try await wait { model.library != nil && !model.isScanning }
        let library = try #require(model.library)
        #expect(await library.apply([.setFavorite(true)], to: [try id(library, "Trip/IMG_2")]).isEmpty)
        model.setUploadFolder(cloudFolder)
        try await wait { model.uploadTask == nil && isFinished(model) }
        return (model, library)
    }

    private func isFinished(_ model: AppModel) -> Bool { if case .finished = model.uploadStatus { true } else { false } }
    private func id(_ library: Library, _ key: String) throws -> Int64 { try #require(try library.index.photo(key: key)?.id, "no \(key)") }
    private func isHere(_ path: String) -> Bool { FileManager.default.fileExists(atPath: lib.url(path).path) }
    private func isCloudOnly(_ library: Library, _ key: String) -> Bool { (try? library.index.photo(key: key))?.cloudID != nil }

    private func connectPhone(_ model: AppModel, _ library: Library) async throws -> Int64 {
        try phone.addJPEG(Self.phoneName + ".jpg", width: 70)
        await model.connectFolder(phone.root)
        #expect(model.alertMessage == nil)
        try await wait { (try? library.index.allPhotos().contains { $0.connectedFolder != nil }) == true }
        return try #require(try library.index.allPhotos().first { $0.connectedFolder != nil }?.id)
    }

    // MARK: - New Album…

    @Test func aNewAlbumOnlyInTheCloudNeedsFreeUpSpace() async throws {
        let (model, library) = try await open()
        #expect(model.cloudAlbumRefusal(nil) == "Turn on “Free up space on this Mac” in Settings ▸ Cloud.")
        model.turnOnRemoval(cloudIsBackedUp: true)
        try await wait { model.uploadTask == nil }
        #expect(model.cloudAlbumRefusal(nil) == nil)
        #expect(await model.createAlbum(named: "Iceland", in: "", inCloud: true, select: true) == "Iceland")
        #expect(library.isCloudAlbum("Iceland") && model.selectedItemID == "folder:Iceland")
        try await wait { model.sidebar.first { $0.id == "albums" }?.items.first { $0.id == "folder:Iceland" }?.isInCloud == true }
        #expect(model.sidebar.first { $0.id == "albums" }?.items.first { $0.id == "folder:Trip" }?.isInCloud == false)
        await library.stop()
    }

    // MARK: - Where an album keeps its originals

    /// Keep Only in Cloud on an album: as on its photos, greyed out the same way, and favorites stay by the setting.
    @Test func anAlbumKeepsItsOriginalsOnlyInTheCloudByTheKeepSettings() async throws {
        let (model, library) = try await open()
        await model.keepAlbumOnlyInCloud("Trip")  // Free up space is off: only the dialog
        #expect(!library.isCloudAlbum("Trip") && model.cloudAlert?.title == "Free up space on this Mac is off")
        model.cloudAlert = nil
        model.turnOnRemoval(cloudIsBackedUp: true)
        try await wait { model.uploadTask == nil }
        // An album whose photos would all stay is greyed out, and says why.
        try await wait { (try? library.index.photo(key: "Trip/IMG_2")) != nil }
        let favoritesOnly = await model.createAlbum(named: "Best", in: "", inCloud: false, select: false)
        #expect(favoritesOnly == "Best")
        model.move([try id(library, "Trip/IMG_2")], toFolder: "Best")
        try await wait { isHere("Best/IMG_2.jpg") }
        #expect(model.cloudAlbumRefusal("Best") == "Favorites stay on this Mac. Turn off “Keep favorites on this Mac” in Settings ▸ Cloud.")
        model.move([try id(library, "Best/IMG_2")], toFolder: "Trip")
        try await wait { isHere("Trip/IMG_2.jpg") }
        #expect(model.cloudAlbumRefusal("Trip") == nil)

        await model.keepAlbumOnlyInCloud("Trip")
        #expect(library.isCloudAlbum("Trip"))
        #expect(model.notice?.hasSuffix("1 favorite stays on this Mac.") == true)
        try await wait { !isHere("Trip/IMG_1.jpg") && model.uploadTask == nil }
        #expect(isCloudOnly(library, "Trip/IMG_1") && isHere("Trip/IMG_2.jpg") && isHere("IMG_3.jpg"))

        // With Keep favorites off, the favorite goes too.
        model.setKeeping(KeepRule.Choices(favorites: false, edited: true))
        await model.keepAlbumOnlyInCloud("Trip")
        try await wait { !isHere("Trip/IMG_2.jpg") && model.uploadTask == nil }
        #expect(isCloudOnly(library, "Trip/IMG_2"))
        await library.stop()
    }

    /// Keep on This Mac on an album: every original comes back, marked, and it is an ordinary album again.
    @Test func anAlbumKeptOnThisMacGetsItsOriginalsBack() async throws {
        let (model, library) = try await open()
        model.turnOnRemoval(cloudIsBackedUp: true)
        model.setKeeping(KeepRule.Choices(favorites: false, edited: true))
        try await wait { model.uploadTask == nil }
        await model.keepAlbumOnlyInCloud("Trip")
        try await wait { !isHere("Trip/IMG_1.jpg") && !isHere("Trip/IMG_2.jpg") && model.uploadTask == nil }

        await model.keepAlbumOnThisMac("Trip")
        #expect(!library.isCloudAlbum("Trip") && model.keepOnlyInCloud.isEmpty)
        try await wait { isHere("Trip/IMG_1.jpg") && isHere("Trip/IMG_2.jpg") }
        try await wait { !isCloudOnly(library, "Trip/IMG_1") && !isCloudOnly(library, "Trip/IMG_2") }
        #expect(try library.index.photo(key: "Trip/IMG_1")?.keepLocal == true && library.index.photo(key: "Trip/IMG_2")?.keepLocal == true)
        await library.stop()
    }

    // MARK: - Dropped on an album, or Add to

    @Test func droppedPhotosGoWhereTheyBelong() async throws {
        let (model, library) = try await open()
        model.turnOnRemoval(cloudIsBackedUp: true)
        try await wait { model.uploadTask == nil }
        #expect(await model.createAlbum(named: "Iceland", in: "", inCloud: true, select: false) == "Iceland")

        // The library's own photo, onto a cloud album: moved, then it leaves once the cloud has it.
        #expect(model.dropPhotos([try id(library, "IMG_3")], onto: "Iceland"))
        try await wait { isCloudOnly(library, "Iceland/IMG_3") && model.uploadTask == nil }
        #expect(!isHere("IMG_3.jpg") && !isHere("Iceland/IMG_3.jpg"))

        // A phone photo onto an ordinary album: downloaded into it, and kept.
        let phoneID = try await connectPhone(model, library)
        #expect(model.dropPhotos([phoneID], onto: "Trip"))
        try await wait { isHere("Trip/\(Self.phoneName).jpg") }
        try await wait { (try? library.index.photo(key: "Trip/\(Self.phoneName)"))?.keepLocal == true }
        #expect(FileManager.default.fileExists(atPath: phone.url(Self.phoneName + ".jpg").path))

        // One the library has already stays where it is.
        #expect(model.dropPhotos([phoneID], onto: "Iceland"))
        try await wait { model.alertMessage?.contains("Your library has \(Self.phoneName) already.") == true }
        model.alertMessage = nil

        // Onto a cloud album: moved on the server, out of the phone's folder.
        try phone.addJPEG(Self.secondName + ".jpg", width: 80)
        await library.scanConnectedFolder(try #require(model.connectedFolders.first?.id), provider: cloud)
        let second = try #require(try library.index.allPhotos().first { $0.stem == Self.secondName }?.id)
        #expect(model.dropPhotos([second], onto: "Iceland"))
        try await wait { !FileManager.default.fileExists(atPath: phone.url(Self.secondName + ".jpg").path) }
        try await wait { isCloudOnly(library, "Iceland/\(Self.secondName)") }
        #expect(FileManager.default.fileExists(atPath: cloudFolder.appendingPathComponent("Iceland/\(Self.secondName).jpg").path))
        #expect(FileManager.default.fileExists(atPath: phone.url(Self.phoneName + ".jpg").path))
        try await wait { model.notice?.hasPrefix("Moved 1 photo into “Iceland” in Cloudy") == true }
        await library.stop()
    }

    /// A phone in another cloud: the cloud album is greyed out in Add to, with the reason, and a drop says it.
    @Test func aPhoneInAnotherCloudCantGoIntoACloudAlbum() async throws {
        let (model, library) = try await open()
        model.turnOnRemoval(cloudIsBackedUp: true)
        try await wait { model.uploadTask == nil }
        #expect(await model.createAlbum(named: "Iceland", in: "", inCloud: true, select: false) == "Iceland")
        let phoneID = try await connectPhone(model, library)
        cloud.sameCloud = false
        let photos = [try #require(try library.index.photo(id: phoneID))]
        let reason = model.albumRefusal(photos, into: "Iceland", isInCloud: true)
        #expect(reason?.hasSuffix("and the backup's folder aren't in the same cloud, so its photos can't be moved there without a download.") == true)
        #expect(model.albumRefusal(photos, into: "Trip", isInCloud: false) == nil)
        try await wait { model.sidebar.first { $0.id == "albums" }?.items.contains { $0.id == "folder:Iceland" } == true }
        let add = try #require(AlbumMenu.items(for: [phoneID], model: model).first?.submenu)
        let iceland = try #require(add.items.first { $0.title == "Iceland" })
        #expect(!iceland.isEnabled && iceland.toolTip == reason)
        #expect(try #require(add.items.first { $0.title == "Trip" }).isEnabled)
        #expect(!model.dropPhotos([phoneID], onto: "Iceland"))
        #expect(model.alertMessage == reason)
        #expect(FileManager.default.fileExists(atPath: phone.url(Self.phoneName + ".jpg").path))
        await library.stop()
    }
}
