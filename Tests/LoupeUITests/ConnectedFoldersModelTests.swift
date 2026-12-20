import AppKit
import Foundation
import LoupeCore
@testable import LoupeFeatures
@testable import LoupeIndex
import LoupeMedia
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

/// Files without read permission are online-only.
private final class FakeCloud: CloudProvider, CloudPreviewSource, @unchecked Sendable {
    private let lock = NSLock()
    private var asked: [String] = []
    var isOffline = false
    var pictures: [String] { lock.withLock { asked } }
    func tracksUploads(_ folder: URL) -> Bool { true }
    func isUploaded(_ file: URL) -> Bool { true }
    func evict(_ file: URL) throws { chmod(file.path, 0) }
    func freeSpace(at folder: URL) -> Int64? { .max }
    func isOnlineOnly(_ file: URL) -> Bool { !FileManager.default.isReadableFile(atPath: file.path) }
    func download(_ file: URL, to destination: URL, timeout: Duration, progress: @escaping @Sendable (Double) -> Void) async throws {
        if isOffline { throw CocoaError(.ubiquitousFileUnavailable) }
        chmod(file.path, 0o644)
        try Self.copyContent(of: file, to: destination)
    }
    func picture(of file: URL, maxPixelSize: Int) async -> CGImage? {
        lock.withLock { asked.append(file.lastPathComponent) }
        return isOffline ? nil : CGContext(
            data: nil, width: 64, height: 48, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)?.makeImage()
    }
}

@MainActor private func wait(_ condition: () -> Bool, line: Int = #line) async throws {
    for _ in 0..<1500 where !condition() { try await Task.sleep(for: .milliseconds(10)) }
    try #require(condition(), "line \(line)")
}

/// The app with a phone's folder connected, in temp folders.
@MainActor @Suite struct ConnectedFoldersModelTests {
    private let lib: TestLibrary, phone: TestLibrary
    private let dir: URL
    private let cloud = FakeCloud()
    private let preferences = MemoryPreferences()
    private static let first = "19-10-16 11-16-34 0188", second = "20-01-02 03-04-05 0001"

    init() throws {
        _ = NSApplication.shared
        (lib, phone) = (try TestLibrary(), try TestLibrary())
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("loupe-phone-\(UUID().uuidString)")
        try lib.addJPEG("Trips/IMG_1.jpg")
        try phone.addJPEG(Self.first + ".jpg", width: 50)
        try phone.addJPEG(Self.second + ".jpg", width: 60)
        for name in [Self.first, Self.second] { chmod(phone.url(name + ".jpg").path, 0) }
        preferences.set(
            String(decoding: try JSONEncoder().encode(LibrarySettings(rootPath: lib.root.path)), as: UTF8.self),
            forKey: AppModel.settingsKey)
    }

    private func openModel() async throws -> AppModel {
        let model = AppModel(preferences: preferences, rootOverride: nil, supportDirectory: dir, cacheDirectory: dir)
        model.uploadProvider = cloud
        model.previewSource = cloud
        var settings = model.settings
        settings.editMarkers.append("_test")  // opens the library, as `launch()` does
        model.updateSettings(settings)
        try await wait { model.library != nil && !model.isScanning }
        return model
    }

    /// `ids`: the first photo, then the second.
    private func openConnected() async throws -> (model: AppModel, library: Library, ids: [Int64]) {
        let model = try await openModel()
        await model.connectFolder(phone.root)
        #expect(model.alertMessage == nil)
        let library = try #require(model.library)
        try await wait { (try? library.index.allPhotos().count) == 3 }
        let photos = try library.index.allPhotos()
        return (model, library, try [Self.first, Self.second].map { name in try #require(photos.first { $0.stem == name }?.id) })
    }

    private func photos(_ library: Library, _ ids: [Int64]) throws -> [PhotoRecord] {
        try ids.map { try #require(try library.index.photo(id: $0)) }
    }

    /// Every file in the phone's folder: date, size, whether it is online-only, and its content.
    private func contents() throws -> [String: String] {
        var found: [String: String] = [:]
        for name in try FileManager.default.subpathsOfDirectory(atPath: phone.root.path) {
            let path = phone.url(name).path
            var st = stat()
            #expect(lstat(path, &st) == 0)
            let isOnlineOnly = st.st_mode & 0o400 == 0
            if isOnlineOnly { chmod(path, 0o644) }
            found[name] = "\(st.st_mtimespec.tv_sec) \(st.st_size) \(isOnlineOnly) \(try Data(contentsOf: URL(fileURLWithPath: path)).base64EncodedString())"
            if isOnlineOnly { chmod(path, 0) }
        }
        return found
    }

    @Test func aFolderComesWithASidebarItemAndGoesWithout() async throws {
        let (model, library, _) = try await openConnected()
        let id = try #require(model.connectedFolders.first?.id)
        #expect(model.connectedFolders.count == 1 && model.connectedFolders[0].folder.showsInLibrary)
        try await library.setConnectedFolder(id, name: "iPhone")
        #expect(try !LibrarySidebarSection().items(index: library.index, root: lib.root, settings: model.settings)
            .contains { $0.scope == .connectedFolder(id) })
        func item() throws -> SidebarItem {
            try #require(try UtilitiesSidebarSection().items(index: library.index, root: lib.root, settings: model.settings).first)
        }
        #expect(try item().id == "connected:\(id)" && item().title == "iPhone" && item().systemImage == "iphone")
        #expect(try item().scope == .connectedFolder(id))
        try await library.setConnectedFolder(id, name: "GoPro")
        #expect(try item().systemImage == "camera")
        try await library.setConnectedFolderIcon(id, .cloud)
        #expect(try item().systemImage == "cloud")

        await model.disconnectFolder(id)
        #expect(model.connectedFolders.isEmpty && model.connectedWatchers.isEmpty && model.connectedPaths.isEmpty)
        #expect(try library.index.connectedFolders().isEmpty)
        await library.stop()
    }

    @Test func foldersLoupeWritesToCannotOverlap() async throws {
        let (model, library, _) = try await openConnected()
        let inside = phone.url("Backup")
        try FileManager.default.createDirectory(at: inside, withIntermediateDirectories: true)
        func expectRefused(_ line: Int = #line) {
            #expect(model.alertMessage?.contains("connected folder") == true, "line \(line)")
            model.alertMessage = nil
        }
        model.setUploadFolder(inside)
        #expect(model.uploadFolder == nil)
        expectRefused()
        model.addCloudFolder(inside)
        #expect(model.cloudFolders.isEmpty)
        expectRefused()
        model.addCloudFolder(phone.root.deletingLastPathComponent())
        #expect(model.cloudFolders.isEmpty && model.alertMessage != nil)
        model.alertMessage = nil

        // And the other way round, also for what another library uses.
        let backup = try TestLibrary(), shares = try TestLibrary()
        model.setUploadFolder(backup.root)
        model.addCloudFolder(shares.root)
        await model.connectFolder(backup.root)
        #expect(model.alertMessage?.contains("the backup folder") == true)
        model.alertMessage = nil
        await model.connectFolder(shares.root)
        #expect(model.alertMessage?.contains("cloud folder") == true)
        #expect(model.connectedFolders.count == 1)

        // Known before the library is open.
        let next = AppModel(preferences: preferences, rootOverride: nil, supportDirectory: dir, cacheDirectory: dir)
        #expect(throws: ConnectedFolderError.self) { try next.checkNotConnected(inside) }
        model.cancelUpload()
        await library.stop()
    }

    @Test func newUploadsAppearByThemselves() async throws {
        let (model, library, _) = try await openConnected()
        try phone.addJPEG("21-01-01 10-00-00 0002.jpg")
        try await wait { (try? library.index.allPhotos().count) == 4 }
        model.stopFollowingConnectedFolders()
        await library.stop()
    }

    @Test func theMenuRefusesWhatWouldChangeTheFolder() async throws {
        let (model, library, ids) = try await openConnected()
        let mac = try #require(try library.index.allPhotos().first { $0.connectedFolder == nil })
        func menu(_ photos: [PhotoRecord]) -> NSMenu {
            PhotoContextMenu.make(
                ids: photos.compactMap(\.id), photos: photos, shown: photos.flatMap { (try? library.index.versions(ofPhoto: $0.id!).filter(\.isDisplay)) ?? [] }, actions: [], model: model,
                run: { _ in }, trash: {})
        }
        func item(_ menu: NSMenu, _ title: String) throws -> NSMenuItem {
            try #require(menu.items.first { $0.title.hasPrefix(title) }, "\(title)")
        }
        let phones = try photos(library, ids)
        let connected = menu(phones), mixed = menu([mac, phones[0]]), own = menu([mac])
        for title in ["Delete", "Duplicate"] {
            #expect(try !item(connected, title).isEnabled && !item(mixed, title).isEnabled, "\(title)")
            #expect(try item(connected, title).toolTip?.hasPrefix("These photos are in a connected folder") == true)
            #expect(try item(mixed, title).toolTip?.hasPrefix("Some of these photos are") == true)
        }
        // Into an album they are downloaded, or moved into a cloud album (CloudAlbumsModelTests).
        #expect(try item(connected, "Add to").isEnabled && item(mixed, "Add to").isEnabled)
        #expect(try item(own, "Delete").isEnabled && item(own, "Duplicate").isEnabled && item(own, "Show in Finder").isEnabled)
        #expect(try item(connected, "Show in Finder").isEnabled && item(mixed, "Show in Finder").isEnabled)
        #expect(connected.items.contains { $0.title == "Copy 2 Photos to Library" })
        #expect(try item(connected, "Keep on This Mac").isEnabled && item(connected, "Download 2 Originals").isEnabled)
        #expect(mixed.items.contains { $0.title == "Copy to Library" })
        #expect(!own.items.contains { $0.title.contains("to Library") && $0.title.hasPrefix("Copy") })

        model.duplicate(ids)
        #expect(model.alertMessage?.contains("Copy to Library") == true)
        await library.stop()
    }

    /// The file in the phone's folder, never Loupe's copy of it, and without downloading it.
    @Test func finderShowsTheFileInTheFolder() async throws {
        let (model, library, ids) = try await openConnected()
        let before = try contents()
        func shown() async throws -> [String] {
            let versions = try ids.map { try #require(try library.index.versions(ofPhoto: $0).first(where: \.isDisplay)) }
            var urls: [URL] = []
            await model.showInFinder(versions) { urls = $0 }
            return urls.map { $0.resolvingSymlinksInPath().path }
        }
        let root = phone.root.resolvingSymlinksInPath().path + "/"
        let first = try await shown()
        #expect(first.count == 2 && first.allSatisfy { $0.hasPrefix(root) })
        #expect(try contents() == before)
        model.downloadOriginals([ids[0]])
        try await wait { (try? library.index.versions(ofPhoto: ids[0]).allSatisfy { !$0.isCloudOnly }) == true }
        #expect(try await shown() == first)
        await library.stop()
    }

    @Test func keepingAPhotoSavesItInTheLibrary() async throws {
        let (model, library, ids) = try await openConnected()
        let before = try contents(), folder = try #require(model.connectedFolders.first?.id)
        try await library.setConnectedFolder(folder, name: "iPhone")
        await model.loadConnectedFolders()
        func item(_ title: String) throws -> NSMenuItem {
            try #require(model.cloudMenuItems(for: try photos(library, [ids[0]])).first { $0.title == title })
        }
        #expect(try item("Keep on This Mac").state == .off)
        #expect(await library.apply([.setRating(4)], to: [ids[0]]).isEmpty)
        await model.copyToLibraryNow([ids[0]], keeping: true)
        #expect(model.alertMessage == nil && model.notice == "Saved 1 photo in Photos ▸ iPhone.")

        let file = lib.url("Photos/iPhone/" + Self.first + ".jpg")
        #expect(try Data(contentsOf: file) == Data(base64Encoded: String(before[Self.first + ".jpg"]!.split(separator: " ").last!)))
        let kept = try #require(try library.index.allPhotos().first { $0.folderPath == "Photos/iPhone" })
        #expect((kept.keepLocal, kept.rating, kept.connectedFolder) == (true, 4, nil))
        let shown = try library.index.sections(for: PhotoQuery(scope: .all)).flatMap(\.photoIDs)
        #expect(shown.contains(kept.id!) && !shown.contains(ids[0]))  // once
        #expect(try item("Keep on This Mac").state == .on && !item("Keep on This Mac").isEnabled)
        #expect(try !item("Keep Only in Cloud").isEnabled)

        // Finder shows that file, also for the photo under iPhone, and tidying up leaves it.
        await library.trimConnectedCache(inUse: [], limit: 0)
        var urls: [URL] = []
        await model.showInFinder(try library.index.versions(ofPhoto: ids[0])) { urls = $0 }
        #expect(urls.map { $0.resolvingSymlinksInPath() } == [file.resolvingSymlinksInPath()])
        await model.copyToLibraryNow([ids[0]], keeping: true)
        #expect(try library.index.allPhotos().count == 4)  // not again

        // Deleting it brings back the phone's photo, and nothing is copied again by itself.
        #expect(await library.delete([kept.id!]).isEmpty)
        try await wait { (try? library.index.connectedInLibrary(among: [ids[0]]).isEmpty) == true }
        model.downloadWantedOriginals(retrying: true)
        #expect(!FileManager.default.fileExists(atPath: file.path) && !model.cloudDownloads.isActive(ids[0]))
        #expect(try contents() == before)
        await library.stop()
    }

    /// The phone's folder is its copy in the cloud; once that is gone, the backup copies it.
    @Test func aKeptPhotoIsntBackedUpTwice() async throws {
        let (model, library, ids) = try await openConnected()
        #expect(model.coveringFolders.count == 1)
        await model.copyToLibraryNow([ids[0]], keeping: true)
        let kept = try #require(try library.index.allPhotos().first { $0.folderPath.hasPrefix("Photos/") })
        let backup = try TestLibrary()
        model.setUploadFolder(backup.root)
        try await wait { if case .finished = model.uploadStatus { true } else { false } }
        let jpg = backup.url(kept.folderPath + "/" + Self.first + ".jpg")
        #expect(!FileManager.default.fileExists(atPath: jpg.path))
        #expect(FileManager.default.fileExists(atPath: backup.url(kept.folderPath + "/" + Self.first + ".xmp").path))
        #expect(FileManager.default.fileExists(atPath: backup.url("Trips/IMG_1.jpg").path))
        let state = try library.index.cloudStates(
            ids: [kept.id!], folder: CloudUploader.recordedPath(of: backup.root), covering: model.coveringFolders)
        #expect(state[kept.id!] == .inCloud)
        // Show in Nextcloud: the phone's upload, for both.
        for id in [kept.id!, ids[0]] {
            var urls: [URL] = []
            await model.showInCloud(try library.index.versions(ofPhoto: id)) { urls = $0 }
            #expect(urls.map { $0.resolvingSymlinksInPath() } == [phone.url(Self.first + ".jpg").resolvingSymlinksInPath()])
        }
        #expect(try library.index.cloudStates(ids: [kept.id!], folder: CloudUploader.recordedPath(of: backup.root)).isEmpty)

        await model.disconnectFolder(try #require(model.connectedFolders.first?.id))
        model.scheduleUpload()
        try await wait { FileManager.default.fileExists(atPath: jpg.path) }
        model.cancelUpload()
        await library.stop()
    }

    @Test func keepOnlyInCloudRemovesTheDownloadedCopy() async throws {
        let (model, library, ids) = try await openConnected()
        let before = try contents()
        func isHere(_ id: Int64) -> Bool { (try? library.index.versions(ofPhoto: id).allSatisfy { !$0.isCloudOnly }) == true }
        model.downloadOriginals([ids[0]])
        try await wait { isHere(ids[0]) && !model.cloudDownloads.isActive(ids[0]) }
        // Free up space on this Mac is off, but a connected folder's copy can go.
        #expect(!model.removesOriginals)
        let item = try #require(model.cloudMenuItems(for: try photos(library, [ids[0]])).first { $0.title == "Keep Only in Cloud" })
        #expect(item.isEnabled && item.toolTip == nil)
        // Unless the photo is open.
        model.viewerPhotoID = ids[0]
        await model.switchToCloudOnly(try photos(library, [ids[0]]))
        #expect(isHere(ids[0]) && model.notice?.hasPrefix("1 copy stays") == true)
        model.viewerPhotoID = nil
        await model.switchToCloudOnly(try photos(library, [ids[0]]))
        #expect(!isHere(ids[0]) && model.notice == "The copy was removed from this Mac.")
        #expect(try contents() == before)
        await library.stop()
    }

    @Test func openingShowsThePreviewThenTheOriginal() async throws {
        let (model, library, ids) = try await openConnected()
        cloud.isOffline = true
        _ = await model.repairPreview(of: ids[0], onlyQuick: true)
        cloud.isOffline = false  // pictures come, but no originals: the viewer waits a moment before it downloads
        model.viewerPhotoID = ids[0]
        let viewer = PhotoViewerModel(app: model)
        viewer.start()
        try await wait { viewer.image != nil }
        #expect(viewer.cloudBadge?.symbol == "folder")  // guessed from the folder's name
        try await library.setConnectedFolderIcon(try #require(model.connectedFolders.first?.id), .ipad)
        await model.loadConnectedFolders()
        #expect(viewer.cloudBadge?.symbol == "ipad")
        try await wait { viewer.focusedVersion?.isCloudOnly == false }
        #expect(viewer.cloudBadge?.help.contains("a copy is on this Mac") == true)
        let file = try #require(try library.index.versions(ofPhoto: ids[0]).first).url(in: library.location.rootURL)
        #expect(file.path.contains("/.loupe/connected/") && FileManager.default.fileExists(atPath: file.path))
        viewer.stop()
        await library.stop()
    }

    @Test func anOfflineFolderIsNamedInTheMessage() async throws {
        let (model, library, ids) = try await openConnected()
        let id = try #require(model.connectedFolders.first?.id)
        try await library.setConnectedFolder(id, name: "iPhone")
        await model.loadConnectedFolders()
        cloud.isOffline = true
        await model.copyToLibraryNow([ids[0]])
        #expect(model.alertMessage == "iPhone isn't available right now, so the original can't be downloaded.")
        #expect(try library.index.allPhotos().count == 3)
        await library.stop()
    }

    @Test func actionsGetTheCopyAndKeepIt() async throws {
        let (model, library, ids) = try await openConnected()
        let selection = try library.index.actionSelection(ids: [ids[0]], root: library.location.rootURL)
        #expect(!selection.versions.values.joined().contains { $0.url(in: selection.root).path.hasPrefix(phone.root.path) })
        var ran = false
        try await model.withOriginals(of: [ids[0]]) { ran = true }
        #expect(ran && model.connectedInUse == [ids[0]])
        #expect(try await library.index.cloudOnly(among: [ids[0]]).isEmpty)
        await library.trimConnectedCache(inUse: model.connectedInUse, limit: 0)
        #expect(try await library.index.cloudOnly(among: [ids[0]]).isEmpty)
        await library.stop()
    }

    @Test func aLinkKnowsWhereTheirFilesAre() async throws {
        let (model, library, ids) = try await openConnected()
        let files = try library.index.actionSelection(ids: ids, root: library.location.rootURL).targetFiles()
        let sources = try await model.nextcloud.cloudSources(files + [lib.url("Trips/IMG_1.jpg")])
        #expect(sources.count == 2)
        let source = try #require(sources[files[0]]), original = phone.url(Self.first + ".jpg")
        let stamp = try #require(FileHash.stamp(original))
        #expect(source.url.resolvingSymlinksInPath() == original.resolvingSymlinksInPath() && source.size == stamp.size)
        #expect(abs(source.modified.timeIntervalSince1970 - stamp.modified) < 0.001 && source.preview != nil)
        try await model.nextcloud.fetchOriginal(files[0])
        #expect(FileManager.default.fileExists(atPath: files[0].path) && model.connectedInUse == [ids[0]])
        #expect(try await model.nextcloud.cloudSources(files).count == 1)
        await library.stop()
    }

    /// Through the app, as a user would.
    @Test func theFolderStaysAsItIs() async throws {
        let before = try contents()
        let (model, library, ids) = try await openConnected()
        for id in ids { _ = await model.repairPreview(of: id, onlyQuick: true) }
        #expect(await library.apply([.setRating(4), .setFavorite(true), .addTag("sea")], to: ids).isEmpty)
        model.duplicate(ids)
        await model.moveNow(ids, toFolder: "Trips")  // downloaded into the album, and kept
        let copies = try library.index.allPhotos().filter { $0.connectedFolder == nil && $0.folderPath == "Trips" && $0.stem != "IMG_1" }
        #expect(copies.count == 2 && copies.allSatisfy { $0.rating == 4 && $0.isFavorite && $0.keepLocal })
        let shown = try library.index.sections(for: PhotoQuery(scope: .all)).flatMap(\.photoIDs)
        #expect(shown.count == 3 && Set(shown).isDisjoint(with: ids))  // once, as the library's
        await model.copyToLibraryNow(ids)
        #expect(try library.index.allPhotos().count == 5)  // not again
        await model.disconnectFolder(try #require(model.connectedFolders.first?.id))
        #expect(try contents() == before)
        await library.stop()
    }
}

@MainActor @Suite struct ConnectedPreviewsTests {
    @MainActor private final class Source {
        var asked: [Int64] = []
        var waiting: [Int64: CheckedContinuation<Library.PreviewRepair, Never>] = [:]
        func make(_ id: Int64) async -> Library.PreviewRepair {
            asked.append(id)
            return await withCheckedContinuation { waiting[id] = $0 }
        }
        func end(_ id: Int64, _ result: Library.PreviewRepair = .repaired) { waiting.removeValue(forKey: id)?.resume(returning: result) }
    }
    private let source = Source()
    private func queue() -> ConnectedPreviews { ConnectedPreviews { [source] in await source.make($0) } }
    private func ask(_ queue: ConnectedPreviews, _ ids: [Int64], kind: String = "jpg", folder: String = "a") {
        for id in ids { queue.request(.init(id: id, folder: folder, kind: kind)) }
    }

    @Test func aFewAtOnceTheLastAskedForFirstAndOnlyWhatIsOnScreen() async throws {
        let queue = queue()
        var visible = Set<Int64>(1...9)
        queue.isVisible = { visible.contains($0) }
        ask(queue, [1, 2, 3, 4, 5, 6, 7, 7])
        try await wait { source.waiting.count == 3 }
        #expect(source.asked == [1, 2, 3])
        visible.remove(6)  // scrolled away
        for id: Int64 in [1, 2, 3] { source.end(id) }
        try await wait { source.waiting.count == 3 }
        #expect(Set(source.asked.dropFirst(3)) == [7, 5, 4])
        for id: Int64 in [4, 5, 7] { source.end(id) }
        try await Task.sleep(for: .milliseconds(30))
        #expect(source.asked.count == 6)
    }

    @Test func aKindNobodyMeasuredIsTriedOneAtATime() async throws {
        let queue = queue()
        ask(queue, [1, 2, 3], kind: "heic")
        try await Task.sleep(for: .milliseconds(30))
        #expect(source.asked == [1])
        source.end(1)
        try await wait { source.waiting.count == 2 }  // proven now
        for id: Int64 in [2, 3] { source.end(id) }
    }

    @Test func aFailureIsTriedAgainLater() async throws {
        let queue = queue()
        queue.delays = [.milliseconds(200)]
        ask(queue, [1])
        try await wait { source.waiting[1] != nil }
        source.end(1, .failed)
        try await Task.sleep(for: .milliseconds(30))
        ask(queue, [1])  // the tile comes back
        try await Task.sleep(for: .milliseconds(30))
        #expect(source.asked == [1])
        try await wait { source.asked == [1, 1] }
        source.end(1)
    }

    @Test func aFolderWhereEverythingFailsPausesButNotTheOthers() async throws {
        let queue = queue()
        queue.delays = [.seconds(60)]
        for id in Int64(1)...5 {
            ask(queue, [id])
            try await wait { source.waiting[id] != nil }
            source.end(id, .failed)
            try await wait { source.waiting.isEmpty }
            try await Task.sleep(for: .milliseconds(10))
        }
        ask(queue, [6])
        ask(queue, [7], folder: "b")
        try await wait { source.waiting[7] != nil }
        #expect(!source.asked.contains(6))
        // A photo that is opened doesn't wait for that.
        async let opened = queue.fetch(.init(id: 6, folder: "a", kind: "jpg"))
        try await wait { source.waiting[6] != nil }
        source.end(6)
        source.end(7)
        #expect(await opened)
    }
}

@MainActor @Suite struct PhoneBadgeTests {
    private func cell(_ cloudState: CloudState, showsCloud: Bool, white: Bool = false, symbol: String = "iphone") throws -> PhotoCellView {
        let context = try #require(CGContext(
            data: nil, width: 320, height: 320, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.setFillColor(white ? .white : .black)
        context.fill(CGRect(x: 0, y: 0, width: 320, height: 320))
        let view = PhotoCellView()
        view.frame = CGRect(x: 0, y: 0, width: 160, height: 160)
        view.show(CellInfo(
            id: 1, displayFile: MediaFile(url: URL(fileURLWithPath: "/x/1.jpg"), size: 1, modified: .now, created: .now),
            displayKind: .jpeg, rating: 5, isFavorite: true, isEdited: true, badges: ["JPG"], cloudState: cloudState,
            connectedFolder: "a", connectedSymbol: symbol), showsCloud: showsCloud)
        view.setImage(context.makeImage(), failed: false)
        view.layout()
        return view
    }

    @Test func aPhoneInTheCloudsPlaceClearOfTheHeart() throws {
        for state in [CloudState.none, .inCloud, .onlyInCloud] {
            for showsCloud in [false, true] {
                let view = try cell(state, showsCloud: showsCloud)
                let phone = try #require(view.badgePictures.last)
                #expect(phone === BadgeImages.symbol("iphone", scale: 2, isBlack: false)?.image)
                #expect(view.badgePictures.count == 5)
                let frames = view.badgeFrames
                #expect(frames[4].maxX > view.photoFrame.maxX - 10 && frames[2].maxX <= frames[4].minX)
                #expect(view.accessibilityValue() as? String == "In a connected folder")
            }
        }
        #expect(try cell(.none, showsCloud: false, white: true).badgePictures.last
            === BadgeImages.symbol("iphone", scale: 2, isBlack: true)?.image)
    }

    @Test func theFoldersIconInTheCloudsPlace() throws {
        for symbol in ["ipad", "camera", "macbook", "folder", "cloud"] {
            let view = try cell(.inCloud, showsCloud: true, symbol: symbol)
            #expect(view.badgePictures.last === BadgeImages.symbol(symbol, scale: 2, isBlack: false)?.image)
            #expect(view.badgeFrames[2].maxX <= view.badgeFrames[4].minX)
            #expect(view.accessibilityValue() as? String == "In a connected folder")
        }
    }
}
