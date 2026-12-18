import Foundation
import GRDB
import ImageIO
import LoupeCore
import LoupeMedia
import LoupeTestSupport
import LoupeXMP
import Testing
@testable import LoupeIndex

@Suite struct ConnectedOriginalsTests {
    private static var exif: [CFString: Any] { [
        kCGImagePropertyExifDateTimeOriginal: "2018:05:06 07:08:09", kCGImagePropertyExifLensModel: "Wide",
    ] }
    private static var tiff: [CFString: Any] { [kCGImagePropertyTIFFModel: "Phone 1"] }

    private func preview(_ env: PhoneEnv, timeout: Duration = .seconds(10)) async throws -> Library.PreviewRepair {
        await env.library.connectedPreview(of: try env.id(), source: env.previews, provider: env.cloud, timeout: timeout)
    }

    private func info(_ env: PhoneEnv) throws -> CellInfo {
        try #require(try env.index.cellInfo(ids: [env.id()], root: env.lib.root)[env.id()])
    }

    // MARK: - Previews

    @Test func aPreviewIsMadeOnceAndRemembered() async throws {
        let env = try await PhoneEnv()
        try env.upload(PhoneEnv.name + ".jpg")
        await env.scan()
        let before = try env.contents()
        #expect(try await preview(env) == .repaired)
        #expect(try await preview(env) == .notNeeded)
        await env.scan(library: try env.reopened())
        let file = try #require(try info(env).preview)
        #expect(file.size > 0)
        #expect(file.url.path.hasPrefix(env.lib.root.path + "/.loupe/connected/\(env.folder.id)/previews/"))
        #expect(env.previews.asked == [PhoneEnv.name + ".jpg"])
        #expect(env.cloud.files.downloads.isEmpty)
        #expect(try env.contents() == before)
        #expect(env.cloud.evictions.isEmpty)
    }

    @Test func aReplacedFileGetsANewPreview() async throws {
        let env = try await PhoneEnv()
        try env.upload(PhoneEnv.name + ".jpg")
        await env.scan()
        _ = try await preview(env)
        let first = try info(env).preview?.url
        try env.phone.remove(PhoneEnv.name + ".jpg")
        try env.upload(PhoneEnv.name + ".jpg", width: 48)
        await env.scan()
        #expect(try info(env).preview?.url != first)
        #expect(try info(env).preview?.size == -1)
    }

    @Test func aCloudThatDownloadsForPreviewsIsNotAskedAgain() async throws {
        let env = try await PhoneEnv()
        try env.upload(PhoneEnv.name + ".jpg")
        try env.upload("20-01-02 03-04-05 0001.jpg")
        await env.scan()
        env.previews.downloads = true
        let before = try env.contents()
        #expect(try await preview(env) == .repairedByDownloading)
        #expect(env.cloud.evictions.count == 1)
        #expect(try env.contents() == before)  // online-only again
        let other = try env.id("20-01-02 03-04-05 0001")
        let reopened = try env.reopened()
        #expect(await reopened.connectedPreview(of: other, source: env.previews, provider: env.cloud) == .notNeeded)
        #expect(env.previews.asked.count == 1)
    }

    /// Opening a photo asks for its preview and its original at once.
    @Test func aDownloadMeanwhileIsNotBlamedOnThePreview() async throws {
        let env = try await PhoneEnv()
        try env.upload(PhoneEnv.name + ".jpg")
        await env.scan()
        let before = try env.contents()
        env.previews.delay = .milliseconds(300)
        async let made = preview(env)
        try await Task.sleep(for: .milliseconds(100))
        env.cloud.files.refusesEviction = true  // still here when the picture comes
        try await env.download()
        _ = try await made
        env.cloud.files.refusesEviction = false
        #expect(env.library.connectedFolders[0].costlyKinds.isEmpty)
        #expect(try env.contents().keys == before.keys)
    }

    @Test func aPreviewThatFailsOrNeverComes() async throws {
        let env = try await PhoneEnv()
        try env.upload(PhoneEnv.name + ".jpg")
        await env.scan()
        env.previews.fails = true
        #expect(try await preview(env) == .failed)
        env.previews.fails = false
        env.previews.delay = .seconds(30)
        #expect(try await preview(env, timeout: .milliseconds(50)) == .failed)
        env.previews.delay = .zero
        #expect(try await preview(env) == .repaired)
    }

    // MARK: - Originals

    @Test func aDownloadGoesToTheCacheAndTeachesTheRest() async throws {
        let env = try await PhoneEnv()
        try env.upload(PhoneEnv.name + ".jpg", exif: Self.exif, tiff: Self.tiff)
        await env.scan()
        _ = await env.library.apply([.setRating(3)], to: [try env.id()])
        let before = try env.contents()
        try await env.download()
        #expect(try env.contents() == before)
        #expect(env.cloud.evictions == [env.folder.path + "/" + PhoneEnv.name + ".jpg"])
        let cached = try env.cached()
        #expect(cached.path.hasPrefix(env.lib.root.path + "/.loupe/connected/"))
        #expect(FileManager.default.fileExists(atPath: cached.path))
        func check(_ library: Library) throws {
            let photo = try #require(try library.index.allPhotos().first)
            #expect(photo.cloudID == nil)
            #expect((photo.cameraModel, photo.lensModel, photo.rating) == ("Phone 1", "Wide", 3))
            #expect(photo.captureDate == Calendar(identifier: .gregorian).date(
                from: DateComponents(year: 2018, month: 5, day: 6, hour: 7, minute: 8, second: 9)))
            let version = try #require(try library.index.versions(ofPhoto: photo.id!).first)
            #expect((version.isCloudOnly, version.pixelWidth, version.pixelHeight) == (false, 40, 30))
        }
        try check(env.library)
        // Kept without the index.
        let fresh = try CloudEnv.open(env.lib, env.support.appendingPathComponent("other"))
        await fresh.scanConnectedFolder(env.folder.id, provider: env.cloud)
        try check(fresh)
        // And nothing is downloaded twice.
        try await env.download()
        #expect(env.cloud.files.downloads.count == 1)
    }

    @Test func failedDownloadsLeaveEverythingAsItWas() async throws {
        let env = try await PhoneEnv()
        try env.upload(PhoneEnv.name + ".jpg")
        await env.scan()
        let before = try env.contents()
        env.cloud.files.isOffline = true
        await #expect(throws: CloudOriginalError.unavailable) { try await env.download() }
        env.cloud.files.isOffline = false
        env.cloud.files.free = 10
        await #expect(throws: CloudOriginalError.noSpace) { try await env.download() }
        env.cloud.files.free = nil
        // Replaced since the last scan.
        try env.phone.remove(PhoneEnv.name + ".jpg")
        try env.upload(PhoneEnv.name + ".jpg", width: 48)
        await #expect(throws: CloudOriginalError.unavailable) { try await env.download() }
        #expect(try env.contents().keys == before.keys)
        #expect(try env.photo().cloudID != nil)
        #expect(try FileManager.default.contentsOfDirectory(atPath: env.lib.url(".loupe/connected/downloads").path).isEmpty)
    }

    @Test func aFileThatWasOnThisMacStaysThere() async throws {
        let env = try await PhoneEnv()
        let file = try env.upload(PhoneEnv.name + ".jpg")
        chmod(file.path, 0o644)  // the user downloaded it in Finder
        await env.scan()
        try await env.download()
        #expect(env.cloud.evictions.isEmpty)
    }

    @Test func theCacheKeepsWhatWasUsedLast() async throws {
        let env = try await PhoneEnv()
        let stems = (1...4).map { "19-10-16 11-16-34 000\($0)" }
        for stem in stems { try env.upload(stem + ".jpg", bytes: String(repeating: String(stem.suffix(1)), count: 1000)) }
        await env.scan()
        for stem in stems { try await env.download(stem) }
        for (n, stem) in stems.enumerated() {
            let times = [timespec(tv_sec: 1000 + n, tv_nsec: 0), timespec(tv_sec: 0, tv_nsec: Int(UTIME_OMIT))]
            utimensat(AT_FDCWD, try env.cached(stem).path, times, 0)
        }
        func here() throws -> [Bool] { try stems.map { FileManager.default.fileExists(atPath: try env.cached($0).path) } }
        await env.library.trimConnectedCache(inUse: [], limit: 4000)
        #expect(try here() == [true, true, true, true])
        // The first is used again, the second is open, an editor changed the third.
        env.library.touchConnected([try env.id(stems[0])])
        try Data("edited".utf8).write(to: try env.cached(stems[2]))
        await env.library.trimConnectedCache(inUse: [try env.id(stems[1])], limit: 1000)
        #expect(try here() == [false, true, true, false])
        #expect(try env.photo(stems[3]).cloudID != nil)
        await env.library.trimConnectedCache(inUse: [], limit: 0)
        #expect(try here() == [false, false, true, false])
        try await env.download(stems[0])
        #expect(try here()[0])
        #expect(try String(contentsOf: env.cached(stems[2]), encoding: .utf8) == "edited")
    }

    @Test func oldPreviewsGoFirst() async throws {
        let env = try await PhoneEnv()
        let stems = ["19-10-16 11-16-34 0001", "19-10-16 11-16-34 0002"]
        for stem in stems { try env.upload(stem + ".jpg", bytes: stem) }
        await env.scan()
        var files: [URL] = []
        for (n, stem) in stems.enumerated() {
            _ = await env.library.connectedPreview(of: try env.id(stem), source: env.previews, provider: env.cloud)
            let file = try #require(try env.index.cellInfo(ids: [env.id(stem)], root: env.lib.root)[env.id(stem)]?.preview)
            try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: Double(1000 + n))], ofItemAtPath: file.url.path)
            files.append(file.url)
        }
        let size = try #require(FileHash.stamp(files[1])).size
        await env.library.trimConnectedCache(inUse: [], previewLimit: size)
        #expect(files.map { FileManager.default.fileExists(atPath: $0.path) } == [false, true])
    }

    @Test func turningSwapsTheShownSize() async throws {
        let env = try await PhoneEnv()
        try env.upload(PhoneEnv.name + ".jpg")
        await env.scan()
        _ = await env.library.apply([.rotate(clockwise: true)], to: [try env.id()])
        #expect(try env.photo().rotation == 6)
        try await env.download()
        func size() throws -> [Int?] {
            let version = try #require(try env.index.versions(ofPhoto: env.id()).first)
            return [version.pixelWidth, version.pixelHeight]
        }
        #expect(try size() == [30, 40])
        _ = await env.library.apply([.rotate(clockwise: false)], to: [try env.id()])
        #expect(try size() == [40, 30])
        #expect(try env.photo().rotation == nil)
    }

    // MARK: - Shown once

    @Test func aPhotoTheLibraryHasIsShownOnceWhenProven() async throws {
        let env = try await PhoneEnv()
        try env.lib.addFile("Mine.jpg", bytes: Data("same".utf8))
        try env.lib.addFile("Other.jpg", bytes: Data("size".utf8))  // as large, but another photo
        _ = await env.library.initialSync()
        try env.upload(PhoneEnv.name + ".jpg", bytes: "same")
        await env.scan()
        #expect(try env.stems(.all).count == 3)  // not proven
        #expect(env.cloud.files.downloads.isEmpty)  // and nothing is downloaded to find out
        try await env.download()
        #expect(Set(try env.stems(.all)) == ["Mine", "Other"])
        #expect(try env.stems() == [PhoneEnv.name])  // still in its own item

        // Kept when the folder is listed again; back when the library's one is deleted.
        try env.upload("20-01-02 03-04-05 0001.jpg", bytes: "new")
        await env.scan()
        #expect(!(try env.stems(.all).contains(PhoneEnv.name)))
        let mine = try #require(try env.index.photo(key: "Mine")?.id)
        _ = await env.library.delete([mine])
        await env.library.duplicateRefreshDone()
        #expect(try env.stems(.all).contains(PhoneEnv.name))
    }

    @Test func halfALivePhotoIsNotTheSame() async throws {
        let env = try await PhoneEnv()
        try env.lib.addFile("Mine.jpg", bytes: Data("same".utf8))
        _ = await env.library.initialSync()
        try env.upload(PhoneEnv.name + ".jpg", bytes: "same")
        try env.upload(PhoneEnv.name + ".mov", bytes: "motion")
        await env.scan()
        try await env.download()
        #expect(try env.stems(.all).count == 2)
        try env.lib.addFile("Mine.mov", bytes: Data("motion".utf8))
        await env.library.handleFolderChanges([env.lib.root], rescanAll: false)
        await env.library.duplicateRefreshDone()
        #expect(try env.stems(.all) == ["Mine"])
    }

    // MARK: - Copy to Library

    @Test func copiesAPhotoWithItsRatingUnderAFreeName() async throws {
        let env = try await PhoneEnv()
        try env.lib.addFile(PhoneEnv.name + ".jpg", bytes: Data("another photo".utf8))
        _ = await env.library.initialSync()
        try env.upload(PhoneEnv.name + ".jpg", exif: Self.exif)
        try env.upload(PhoneEnv.name + ".mov", bytes: "motion")
        await env.scan()
        let id = try env.id(), before = try env.contents()
        _ = await env.library.apply(
            [.setRating(4), .setFavorite(true), .addTag("Sea"), .addToAlbum("Best"), .rotate(clockwise: true)], to: [id])
        #expect(await env.library.copyToLibrary([id]).errors[id] is CloudOriginalError)  // not here yet
        try await env.download()
        let result = await env.library.copyToLibrary([id])
        #expect((result.copied, result.errors.count) == (1, 0))

        #expect(try String(contentsOf: env.lib.url(PhoneEnv.name + ".jpg"), encoding: .utf8) == "another photo")
        let copy = try #require(try env.index.photo(key: PhoneEnv.name + " (1)"))
        #expect((copy.rating, copy.isFavorite, copy.rotation, copy.connectedFolder) == (4, true, 6, nil))
        #expect(copy.captureDate == (try env.photo().captureDate))
        let metadata = try env.index.metadata(ofPhoto: copy.id!)
        #expect((metadata.tags, metadata.albums) == (["Sea"], ["Best"]))
        #expect(try env.index.versions(ofPhoto: copy.id!).count == 2)
        #expect(try env.stems(.all) == [PhoneEnv.name + " (1)", PhoneEnv.name])
        #expect(try env.stems(.favorites) == [PhoneEnv.name + " (1)"])
        let again = await env.library.copyToLibrary([id])
        #expect((again.copied, again.skipped) == (0, 1))
        #expect(try env.contents() == before)
        #expect(try FileManager.default.contentsOfDirectory(atPath: env.lib.url(".loupe/connected/downloads").path).isEmpty)
    }

    // MARK: - The absolute rule

    /// Runs everything on a folder and compares it before and after.
    @Test func nothingChangesTheConnectedFolder() async throws {
        let env = try await PhoneEnv()
        try env.lib.addJPEG("Trips/Mac.jpg")
        _ = await env.library.initialSync()
        try env.upload(PhoneEnv.name + ".jpg", exif: Self.exif)
        try env.upload(PhoneEnv.name + ".mov", bytes: "motion")
        try env.upload("sub/20-01-02 03-04-05 0001.png", bytes: "png")
        try env.upload("sub/20-01-02 03-04-05 0001.xmp", bytes: "not Loupe's")
        let before = try env.contents()
        await env.scan()
        let ids = [try env.id(), try env.id("20-01-02 03-04-05 0001")], library = env.library

        _ = await library.apply(
            [.setRating(5), .setFavorite(true), .setHidden(true), .setHidden(false), .setKeepLocal(true), .addTag("a"),
             .removeTag("a"), .addTag("b"), .addToAlbum("c"), .rotate(clockwise: true)], to: ids)
        for id in ids {
            _ = await library.connectedPreview(of: id, source: env.previews, provider: env.cloud)
            _ = await library.repairPreview(of: id, source: env.previews, provider: env.cloud, onlyQuick: false)
        }
        env.previews.downloads = true
        for id in ids { _ = await library.connectedPreview(of: id, source: env.previews, provider: env.cloud) }
        env.cloud.files.isOffline = true
        for id in ids { try? await library.downloadOriginals(of: id, provider: env.cloud) }
        env.cloud.files.isOffline = false
        for id in ids { try await library.downloadOriginals(of: id, provider: env.cloud) }
        await library.finishDownloads()
        // What an editor does with the file it is handed.
        try Data("edited".utf8).write(to: try env.cached())
        library.touchConnected(ids)
        await library.setTrashItem { _ in throw CocoaError(.fileWriteNoPermission) }
        _ = await library.move(ids, toFolder: "Trips")
        _ = await library.duplicate(ids)
        _ = await library.trash(ids)
        _ = await library.delete(ids)
        _ = await library.recover(ids)
        _ = await library.deletePermanently(ids)
        _ = await library.trashRedundantCopies(keeping: ids[0], others: ids)
        _ = try? await library.renameFolder(ConnectedStore.originals(env.folder.id), to: "x")
        _ = await library.deleteAlbum(ConnectedStore.originals(env.folder.id))
        #expect(await library.copyToLibrary(ids).copied == 2)
        let backup = try TestLibrary()
        _ = try await CloudUploader(index: env.index, root: env.lib.root, destination: backup.root, provider: env.cloud).run()
        try await DuplicateIndex(index: env.index, root: env.lib.root).refresh()
        _ = await library.initialSync()
        await library.handleFolderChanges([env.lib.root], rescanAll: true)
        await env.scan()
        await library.trimConnectedCache(inUse: [], limit: 0, previewLimit: 0)
        try await library.setConnectedFolder(env.folder.id, name: "x", showsInLibrary: false)
        try await library.disconnect(env.folder.id)
        _ = try await library.connect(env.phone.root, provider: env.cloud)
        await env.scan(library: try env.reopened())

        #expect(try env.contents() == before)
        let phone = env.folder.path + "/"
        // Only its own photos were made online-only again (the rest are the backup's copies), and the sidecar was left alone.
        let evicted = Set(env.cloud.evictions.filter { $0.hasPrefix(phone) }.map { String($0.dropFirst(phone.count)) })
        #expect(evicted == [PhoneEnv.name + ".jpg", PhoneEnv.name + ".mov", "sub/20-01-02 03-04-05 0001.png"])
    }

    /// The code can only reach the folder through `ConnectedFolderAccess`: nobody else turns its path into a URL.
    @Test func onlyOnePlaceKnowsWhereTheFilesAre() throws {
        let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Sources/LoupeIndex/Connected")
        for file in try FileManager.default.contentsOfDirectory(at: sources, includingPropertiesForKeys: nil)
        where file.lastPathComponent != "ConnectedFolderAccess.swift" {
            let text = try String(contentsOf: file, encoding: .utf8)
            #expect(!text.contains("provider.evict") && !text.contains("provider.download"), "\(file.lastPathComponent)")
            #expect(!text.contains("in: folder.url"), "\(file.lastPathComponent)")
        }
    }
}
