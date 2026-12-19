import Foundation
import ImageIO
import GRDB
import Testing
import LoupeCore
import LoupeMedia
import LoupeTestSupport
import LoupeXMP
@testable import LoupeIndex

/// A cloud in a temp folder that has confirmed everything. Online-only files can't be opened (mode 0), so a test fails
/// if anything but a download reads one.
final class OriginalsCloud: CloudProvider, @unchecked Sendable {
    private let lock = NSLock()
    private var fractions: [Double] = []
    private(set) var downloads: [String] = []
    var isOffline = false
    var refusesEviction = false
    var free: Int64?
    /// Runs while a file is being downloaded.
    var during: (@Sendable () async -> Void)?

    init(fractions: [Double] = []) { self.fractions = fractions }

    func tracksUploads(_ folder: URL) -> Bool { true }
    func isUploaded(_ file: URL) -> Bool { true }
    func evict(_ file: URL) throws {
        if refusesEviction { throw CocoaError(.fileWriteNoPermission) }
        chmod(file.path, 0)
    }
    func freeSpace(at folder: URL) -> Int64? { free }
    func isOnlineOnly(_ file: URL) -> Bool {
        var st = stat()
        return stat(file.path, &st) == 0 && st.st_mode & 0o777 == 0
    }
    func download(
        _ file: URL, to destination: URL, timeout: Duration, progress: @escaping @Sendable (Double) -> Void
    ) async throws {
        lock.withLock { downloads.append(file.lastPathComponent) }
        for fraction in fractions { progress(fraction) }
        await during?()
        if isOffline { throw CocoaError(.ubiquitousFileUnavailable) }
        chmod(file.path, 0o644)
        try Self.copyContent(of: file, to: destination)
    }
}

/// A library and its upload folder. "Cloud-only" is made the way stage 2 will: recorded, then the files are gone.
struct CloudEnv {
    let lib: TestLibrary
    let cloud: TestLibrary
    let support: URL
    let library: Library
    let provider = OriginalsCloud()

    init(registry: FeatureRegistry = FeatureRegistry()) async throws {
        (lib, cloud) = (try TestLibrary(), try TestLibrary())
        support = FileManager.default.temporaryDirectory.appendingPathComponent("loupe-support-\(UUID().uuidString)")
        library = try Self.open(lib, support, registry)
        await library.setSettleDelay(0)
    }

    static func open(
        _ lib: TestLibrary, _ support: URL, _ registry: FeatureRegistry = FeatureRegistry(), activity: CloudActivity = .none
    ) throws -> Library {
        try Library(
            location: LocalFolderLocation(rootURL: lib.root), settings: LibrarySettings(rootPath: lib.root.path),
            registry: registry, supportDirectory: support, cacheDirectory: support.appendingPathComponent("cache"),
            cloudActivity: activity)
    }

    var index: LibraryIndex { library.index }
    /// As the uploader has it (its `realpath`).
    var folder: String {
        let path = realpath(cloud.root.path, nil)!
        defer { free(path) }
        return String(cString: path)
    }
    var manifest: URL { lib.url(".loupe/cloud/manifest.json") }

    func id(_ key: String) throws -> Int64 { try #require(try index.photo(key: key)?.id, "no photo \(key)") }
    func keys() throws -> [String] { try index.allPhotos().map(\.key).sorted() }
    func info(_ key: String) throws -> CellInfo {
        let id = try id(key)
        return try #require(try index.cellInfo(ids: [id], root: lib.root, cloudFolder: folder)[id])
    }

    @discardableResult func upload() async throws -> CloudUploadReport {
        try await CloudUploader(index: index, root: lib.root, destination: cloud.root, provider: provider).run()
    }

    /// Uploads everything, then leaves the photos' files only in the cloud. `only`: just the files with this extension.
    func makeCloudOnly(_ keys: String..., only ext: String? = nil) async throws {
        _ = await library.initialSync()
        try await upload()
        for key in keys {
            let id = try id(key)
            try await library.recordOriginals(of: id, inFolder: folder)
            for version in try index.versions(ofPhoto: id) where ext == nil || version.path.hasSuffix(ext!) {
                try lib.remove(version.path)
            }
        }
        _ = await library.initialSync()
    }

    func rescan() async { _ = await library.initialSync() }
    func bytes(_ path: String) -> Data? { try? Data(contentsOf: lib.url(path)) }

    /// The files in the upload folder, without folders.
    func cloudFiles() -> [String] {
        ((try? FileManager.default.subpathsOfDirectory(atPath: cloud.root.path)) ?? [])
            .filter { HoldingFolder.isFile(cloud.url($0)) }.sorted()
    }
}

@Suite struct CloudOriginalsTests {
    // MARK: - A missing original

    @Test func aPhotoOnlyInTheCloudStaysInTheLibrary() async throws {
        let e = try await CloudEnv()
        try e.lib.addJPEG("Trip/IMG_1.jpg", width: 80, height: 60, tiff: [kCGImagePropertyTIFFModel: "Cam"])
        try e.lib.addSidecar("Trip/IMG_1.xmp", rating: 4, tags: ["Sea"], albums: ["Best"])
        await e.rescan()
        let before = try #require(try e.index.photo(key: "Trip/IMG_1"))
        try await e.makeCloudOnly("Trip/IMG_1")

        let photo = try #require(try e.index.photo(key: "Trip/IMG_1"))
        #expect(photo.id == before.id && photo.captureDate == before.captureDate && photo.cameraModel == "Cam")
        #expect(abs(photo.addedDate.timeIntervalSince(before.addedDate)) < 0.01)
        #expect(photo.rating == 4)
        let metadata = try e.index.metadata(ofPhoto: photo.id!)
        #expect(metadata.tags == ["Sea"] && metadata.albums == ["Best"])
        let version = try #require(try e.index.versions(ofPhoto: photo.id!).first)
        #expect(version.isCloudOnly && version.pixelWidth == 80 && version.pixelHeight == 60 && version.kind == .jpeg)

        let info = try e.info("Trip/IMG_1")
        #expect(info.cloudState == .onlyInCloud)
        let preview = try #require(info.preview)
        #expect(preview.size > 0 && CloudPreview.isReadable(preview.url))
        // Scans and backups leave it alone, and never open the cloud's copy (it can't be opened).
        let report = await e.library.initialSync()
        #expect(report.updated == 0 && report.removed == 0)
        #expect(try await e.upload().uploaded == 0)
        #expect(e.provider.downloads.isEmpty)
        #expect(e.provider.isOnlineOnly(e.cloud.url("Trip/IMG_1.jpg")))
    }

    @Test func withoutASidecarTheRecordKeepsWhatTheFileSaid() async throws {
        let e = try await CloudEnv()
        let url = try e.lib.addJPEG("IMG_1.jpg")
        try TestImages.makeJPEG(at: url, width: 40, height: 30, orientation: 6, embeddedXMP: (rating: 3, subjects: ["Hill"]))
        try await e.makeCloudOnly("IMG_1")
        let id = try e.id("IMG_1")
        #expect(try e.index.metadata(ofPhoto: id).tags == ["Hill"])
        #expect(try e.index.versions(ofPhoto: id)[0].pixelWidth == 30)

        // Edits that need no original: they go into a sidecar, which is seeded with what the file said.
        #expect(await e.library.apply([.setRating(5), .rotate(clockwise: true)], to: [id]).isEmpty)
        let photo = try #require(try e.index.photo(id: id))
        #expect(photo.rating == 5 && photo.rotation == 6)
        #expect(try e.index.versions(ofPhoto: id)[0].pixelWidth == 40)
        await e.rescan()
        #expect(try e.index.metadata(ofPhoto: id).tags == ["Hill"])
        #expect(try e.index.photo(id: id)?.rotation == 6)
        #expect(try e.index.versions(ofPhoto: id)[0].pixelWidth == 40)
    }

    @Test func oneMissingFileOfTwo() async throws {
        let e = try await CloudEnv()
        try e.lib.addJPEG("IMG_1.jpg")
        try e.lib.addFakeRaw("IMG_1.CR2")
        try await e.makeCloudOnly("IMG_1", only: "CR2")
        let versions = try e.index.versions(ofPhoto: e.id("IMG_1"))
        #expect(versions.count == 2 && versions.filter(\.isCloudOnly).map(\.kind) == [.raw])
        let info = try e.info("IMG_1")
        #expect(info.cloudState == .onlyInCloud && info.preview == nil)  // the JPEG is here
        // The record lost the file that is here.
        #expect(await e.library.cloud.all().flatMap(\.files).map(\.path) == ["IMG_1.CR2"])
    }

    @Test func theFolderMayBeGone() async throws {
        let e = try await CloudEnv()
        try e.lib.addJPEG("Trip/IMG_1.jpg")
        try await e.makeCloudOnly("Trip/IMG_1")
        try e.lib.remove("Trip")
        await e.rescan()
        await e.library.handleFolderChanges([e.lib.url("Trip")], rescanAll: false)
        #expect(try e.keys() == ["Trip/IMG_1"])
        #expect(await e.library.apply([.setRating(2)], to: [try e.id("Trip/IMG_1")]).isEmpty)
        #expect(FileManager.default.fileExists(atPath: e.lib.url("Trip/IMG_1.xmp").path))
        try await e.library.downloadOriginals(of: e.id("Trip/IMG_1"), provider: e.provider)
        #expect(try e.info("Trip/IMG_1").cloudState == .inCloud)
    }

    @Test func aFileThatIsBackIsAnOrdinaryPhoto() async throws {
        let e = try await CloudEnv()
        let data = try Data(contentsOf: e.lib.addJPEG("IMG_1.jpg"))
        try await e.makeCloudOnly("IMG_1")
        let preview = try #require(try e.info("IMG_1").preview).url
        try e.lib.addFile("IMG_1.jpg", bytes: data)
        await e.rescan()
        let photo = try #require(try e.index.photo(key: "IMG_1"))
        #expect(photo.cloudID == nil && photo.cloudPreview == nil)
        #expect(await e.library.cloud.all().isEmpty)
        #expect(!FileManager.default.fileExists(atPath: preview.path))
        #expect(try CloudManifest(data: Data(contentsOf: e.manifest)).photos.isEmpty)
    }

    @Test func anotherFileWithItsNameReplacesNothing() async throws {
        let e = try await CloudEnv()
        let original = try Data(contentsOf: e.lib.addJPEG("IMG_1.jpg"))
        try e.lib.addSidecar("IMG_1.xmp", rating: 4)
        try await e.makeCloudOnly("IMG_1")
        let other = try Data(contentsOf: e.lib.addJPEG("IMG_1.jpg", width: 90, height: 20))

        // Not decided while it may still be being written; the backup must not replace the only copy either way.
        await e.library.setSettleDelay(3600)
        await e.rescan()
        #expect(await e.library.cloud.all().count == 1)
        try await e.upload()
        #expect(e.provider.isOnlineOnly(e.cloud.url("IMG_1.jpg")))
        #expect(FileManager.default.fileExists(atPath: e.cloud.url("IMG_1 (2).jpg").path))

        await e.library.setSettleDelay(0)
        await e.rescan()
        #expect(try e.keys() == ["IMG_1", "IMG_1 (1)"])
        #expect(try e.info("IMG_1 (1)").cloudState == .onlyInCloud)
        #expect(try e.index.photo(key: "IMG_1 (1)")?.rating == 4)
        try await e.library.downloadOriginals(of: e.id("IMG_1 (1)"), provider: e.provider)
        #expect(e.bytes("IMG_1 (1).jpg") == original && e.bytes("IMG_1.jpg") == other)
    }

    // MARK: - File operations

    @Test func movedRenamedDeletedAndRestored() async throws {
        let e = try await CloudEnv()
        let data = try Data(contentsOf: e.lib.addJPEG("A/IMG_1.jpg"))
        try e.lib.addSidecar("A/IMG_1.xmp", rating: 3)
        try e.lib.addJPEG("B/IMG_1.jpg", width: 70)
        try await e.makeCloudOnly("A/IMG_1", "B/IMG_1")

        // A name that only a cloud-only photo has is taken.
        #expect(await e.library.move([try e.id("A/IMG_1")], toFolder: "B").isEmpty)
        #expect(try e.keys() == ["B/IMG_1", "B/IMG_1 (1)"])
        #expect(try e.index.photo(key: "B/IMG_1 (1)")?.rating == 3)
        #expect(try await e.library.renameFolder("B", to: "C") == "C")
        #expect(try e.keys() == ["C/IMG_1", "C/IMG_1 (1)"])
        #expect(await e.library.delete([try e.id("C/IMG_1 (1)")]).isEmpty)
        #expect(try e.keys() == ["C/IMG_1", "Recently Deleted/IMG_1 (1)"])
        #expect(await e.library.recover([try e.id("Recently Deleted/IMG_1 (1)")]).isEmpty)
        #expect(try e.keys() == ["C/IMG_1", "C/IMG_1 (1)"])
        // The cloud's files followed, and the sidecar's copy follows with the backup. A deleted photo's file stayed.
        #expect(try await e.upload().uploaded == 0)
        #expect(e.cloudFiles() == ["C/IMG_1 (1).jpg", "C/IMG_1 (1).xmp", "C/IMG_1.jpg"])

        try await e.library.downloadOriginals(of: e.id("C/IMG_1 (1)"), provider: e.provider)
        #expect(e.bytes("C/IMG_1 (1).jpg") == data)
        #expect(try await e.upload().uploaded == 0)
        #expect(e.cloudFiles() == ["C/IMG_1 (1).jpg", "C/IMG_1 (1).xmp", "C/IMG_1.jpg"])
    }

    @Test(arguments: ["move", "rename"]) func aPhotoOnlyInTheCloudTakesItsCloudFilesAlong(_ how: String) async throws {
        let e = try await CloudEnv()
        let jpeg = try Data(contentsOf: e.lib.addJPEG("Trip/IMG_1.jpg"))
        let raw = try Data(contentsOf: e.lib.addFakeRaw("Trip/IMG_1.CR2"))
        try e.lib.addSidecar("Trip/IMG_1.xmp", rating: 3)
        try FileManager.default.createDirectory(at: e.lib.url("Sea"), withIntermediateDirectories: true)
        try await e.makeCloudOnly("Trip/IMG_1")
        if how == "move" {
            #expect(await e.library.move([try e.id("Trip/IMG_1")], toFolder: "Sea").isEmpty)
        } else {
            #expect(try await e.library.renameFolder("Trip", to: "Sea 2") == "Sea 2")
        }
        let folder = how == "move" ? "Sea" : "Sea 2"
        let (jpg, cr2) = (folder + "/IMG_1.jpg", folder + "/IMG_1.CR2")
        #expect(try e.keys() == [folder + "/IMG_1"])
        #expect(e.cloudFiles() == [cr2, jpg, "Trip/IMG_1.xmp"])
        // The records follow, and the cloud is asked again whether it has them.
        let entry = try #require(await e.library.cloud.all().first)
        #expect(entry.files.map(\.path).sorted() == [cr2, jpg] && entry.files.allSatisfy { $0.cloudPath == $0.path })
        #expect(entry.files.allSatisfy { $0.confirmedAt == nil })
        #expect(try CloudManifest(data: Data(contentsOf: e.manifest)).photos.flatMap(\.files).map(\.cloudPath).sorted() == [cr2, jpg])
        func records() async throws -> [UploadRow] {
            try await UploadRow.all(e.index).values.filter { !$0.path.hasSuffix(".xmp") }.sorted { $0.path < $1.path }
        }
        #expect(try await records().map(\.cloudPath) == [cr2, jpg])
        #expect(try await records().allSatisfy { $0.confirmedAt == nil })

        #expect(try await e.upload().uploaded == 0)  // the sidecar's copy follows too
        #expect(e.cloudFiles() == [cr2, jpg, folder + "/IMG_1.xmp"])
        #expect(try await records().allSatisfy { $0.confirmedAt != nil })
        try await e.library.downloadOriginals(of: e.id(folder + "/IMG_1"), provider: e.provider)
        #expect(e.bytes(jpg) == jpeg && e.bytes(cr2) == raw)
        #expect(try e.info(folder + "/IMG_1").cloudState == .inCloud)
        #expect(try await e.upload().uploaded == 0)
    }

    @Test func aCloudFileGoesNextToAnotherFileAndOnlyLoupesMove() async throws {
        let e = try await CloudEnv()
        let one = try Data(contentsOf: e.lib.addJPEG("Trip/IMG_1.jpg"))
        let two = try Data(contentsOf: e.lib.addJPEG("Trip/IMG_2.jpg", width: 70))
        try FileManager.default.createDirectory(at: e.lib.url("Sea"), withIntermediateDirectories: true)
        // Already in the cloud folder, the same file: found, not Loupe's.
        let found = try e.cloud.addFile("Trip/IMG_2.jpg", bytes: two)
        for url in [found, e.lib.url("Trip/IMG_2.jpg")] {
            try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_500_000_000)], ofItemAtPath: url.path)
        }
        try await e.makeCloudOnly("Trip/IMG_1", "Trip/IMG_2")
        #expect(await e.library.cloud.all().flatMap(\.files).first { $0.path == "Trip/IMG_2.jpg" }?.isOurs == false)
        try e.cloud.addFile("Sea/IMG_1.jpg", bytes: Data("somebody else's".utf8))

        #expect(await e.library.move([try e.id("Trip/IMG_1"), try e.id("Trip/IMG_2")], toFolder: "Sea").isEmpty)
        #expect(e.cloudFiles() == ["Sea/IMG_1 (2).jpg", "Sea/IMG_1.jpg", "Trip/IMG_2.jpg"])
        #expect(try String(contentsOf: e.cloud.url("Sea/IMG_1.jpg"), encoding: .utf8) == "somebody else's")
        let files = await e.library.cloud.all().flatMap(\.files).sorted { $0.path < $1.path }
        #expect(files.map(\.path) == ["Sea/IMG_1.jpg", "Sea/IMG_2.jpg"])
        #expect(files.map(\.cloudPath) == ["Sea/IMG_1 (2).jpg", "Trip/IMG_2.jpg"])
        try await e.library.downloadOriginals(of: e.id("Sea/IMG_1"), provider: e.provider)
        try await e.library.downloadOriginals(of: e.id("Sea/IMG_2"), provider: e.provider)
        #expect(e.bytes("Sea/IMG_1.jpg") == one && e.bytes("Sea/IMG_2.jpg") == two)
    }

    @Test(arguments: [false, true]) func aCloudMoveThatFailsLeavesTheRecordsWhereTheFileIs(hasFolder: Bool) async throws {
        let e = try await CloudEnv()
        let data = try Data(contentsOf: e.lib.addJPEG("Trip/IMG_1.jpg"))
        try FileManager.default.createDirectory(at: e.lib.url("Sea"), withIntermediateDirectories: true)
        try await e.makeCloudOnly("Trip/IMG_1")
        // An empty folder the user made stays; one Loupe made for the move goes again.
        if hasFolder { try FileManager.default.createDirectory(at: e.cloud.url("Sea"), withIntermediateDirectories: true) }
        chmod(e.cloud.url("Trip").path, 0o555)  // nothing can be taken out of it
        defer { chmod(e.cloud.url("Trip").path, 0o755) }
        #expect(await e.library.move([try e.id("Trip/IMG_1")], toFolder: "Sea").isEmpty)
        #expect(try e.keys() == ["Sea/IMG_1"])
        let file = try #require(await e.library.cloud.all().first?.files.first)
        #expect(file.path == "Sea/IMG_1.jpg" && file.cloudPath == "Trip/IMG_1.jpg")
        let cloudPath = try await e.index.dbPool.read {
            try String.fetchOne($0, sql: "SELECT cloudPath FROM upload_state WHERE path = 'Sea/IMG_1.jpg'")
        }
        #expect(cloudPath == "Trip/IMG_1.jpg")
        #expect(e.cloudFiles() == ["Trip/IMG_1.jpg"] && FileManager.default.fileExists(atPath: e.cloud.url("Sea").path) == hasFolder)
        try await e.library.downloadOriginals(of: e.id("Sea/IMG_1"), provider: e.provider)
        #expect(e.bytes("Sea/IMG_1.jpg") == data)
    }

    @Test func aCloudMoveCutOffAnywhereLosesNothing() async throws {
        let e = try await CloudEnv()
        let data = try Data(contentsOf: e.lib.addJPEG("Trip/IMG_1.jpg"))
        try FileManager.default.createDirectory(at: e.lib.url("Sea"), withIntermediateDirectories: true)
        try await e.makeCloudOnly("Trip/IMG_1")
        func file() async throws -> CloudOriginal.File { try #require(await e.library.cloud.all().first?.files.first) }
        func recorded(_ cloudPath: String) throws -> Bool { try e.index.isRecordedOriginal(cloudPath, inFolder: e.folder) }

        // Moved, but the end of the move can't be written down.
        let list = e.lib.url(".loupe/cloud")
        await e.library.setOnCloudMoveStep { if $0 == .moved { chmod(list.path, 0o555) } }
        #expect(await e.library.move([try e.id("Trip/IMG_1")], toFolder: "Sea").isEmpty)
        chmod(list.path, 0o755)
        await e.library.setOnCloudMoveStep { _ in }
        #expect(e.cloudFiles() == ["Sea/IMG_1.jpg"])
        var now = try await file()
        #expect(now.cloudPath == "Sea/IMG_1.jpg" && now.movedFrom == "Trip/IMG_1.jpg")
        #expect(try recorded("Sea/IMG_1.jpg") && recorded("Trip/IMG_1.jpg"))
        #expect(try await e.upload().uploaded == 0)  // nothing read or replaced
        #expect(e.provider.downloads.isEmpty && e.cloudFiles() == ["Sea/IMG_1.jpg"])
        await e.rescan()  // settles it
        now = try await file()
        #expect(now.cloudPath == "Sea/IMG_1.jpg" && now.movedFrom == nil)
        #expect(try await UploadRow.all(e.index)["Sea/IMG_1.jpg"]?.cloudPath == "Sea/IMG_1.jpg")
        #expect(try !recorded("Trip/IMG_1.jpg"))

        // Written down, but cut off before the file was moved.
        var entry = try #require(await e.library.cloud.all().first)
        (entry.files[0].cloudPath, entry.files[0].movedFrom) = ("Hill/IMG_1.jpg", "Sea/IMG_1.jpg")
        try await e.library.cloud.save([entry])
        await e.rescan()
        now = try await file()
        #expect(now.cloudPath == "Sea/IMG_1.jpg" && now.movedFrom == nil)
        // A download in that moment finds it too.
        try await e.library.cloud.save([entry])
        try await e.library.downloadOriginals(of: e.id("Sea/IMG_1"), provider: e.provider)
        #expect(e.bytes("Sea/IMG_1.jpg") == data)
    }

    @Test func aCloudFileIsNotMovedToAPlaceARecordNames() async throws {
        let e = try await CloudEnv()
        try e.lib.addJPEG("Trip/IMG_1.jpg")
        try FileManager.default.createDirectory(at: e.lib.url("Sea"), withIntermediateDirectories: true)
        try await e.makeCloudOnly("Trip/IMG_1")
        try await e.index.dbPool.write { db in
            try db.execute(
                sql: """
                    INSERT INTO upload_state(folder, path, size, modified, uploadedAt, cloudPath, cloudSize, cloudModified, isOurs)
                    VALUES (?, 'Gone.jpg', 1, 1, 1, 'Sea/IMG_1.jpg', 1, 1, 1)
                    """, arguments: [e.folder])
        }
        #expect(await e.library.move([try e.id("Trip/IMG_1")], toFolder: "Sea").isEmpty)
        #expect(e.cloudFiles() == ["Sea/IMG_1 (2).jpg"])
        #expect(try await UploadRow.all(e.index)["Gone.jpg"]?.cloudPath == "Sea/IMG_1.jpg")
    }

    @Test func aMoveThatFailsPutsTheRecordBack() async throws {
        let e = try await CloudEnv()
        try e.lib.addJPEG("A/IMG_1.jpg")
        try e.lib.addSidecar("A/IMG_1.xmp", rating: 3)
        try FileManager.default.createDirectory(at: e.lib.url("B"), withIntermediateDirectories: true)
        try await e.makeCloudOnly("A/IMG_1")
        chmod(e.lib.url("B").path, 0o555)
        defer { chmod(e.lib.url("B").path, 0o755) }
        let id = try e.id("A/IMG_1")
        #expect(await e.library.move([id], toFolder: "B")[id] != nil)
        await e.rescan()
        #expect(try e.keys() == ["A/IMG_1"])
        #expect(await e.library.cloud.all().flatMap(\.files).map(\.path) == ["A/IMG_1.jpg"])
    }

    @Test func deletingForGoodForgetsItAndLeavesTheCloudsCopy() async throws {
        let e = try await CloudEnv()
        try e.lib.addJPEG("IMG_1.jpg")
        try e.lib.addSidecar("IMG_1.xmp", rating: 3)
        try await e.makeCloudOnly("IMG_1")
        let trash = e.support.appendingPathComponent("trash")
        try FileManager.default.createDirectory(at: trash, withIntermediateDirectories: true)
        await e.library.setTrashItem { url in
            let target = trash.appendingPathComponent(UUID().uuidString + url.lastPathComponent)
            try FileManager.default.moveItem(at: url, to: target)
            return target
        }
        #expect(await e.library.delete([try e.id("IMG_1")]).isEmpty)
        #expect(await e.library.deletePermanently([try e.id("Recently Deleted/IMG_1")]).isEmpty)
        await e.rescan()
        #expect(try e.keys().isEmpty)
        #expect(FileManager.default.fileExists(atPath: e.cloud.url("IMG_1.jpg").path))
        #expect(try FileManager.default.contentsOfDirectory(atPath: e.lib.url(".loupe/cloud/previews").path).isEmpty)
    }

    @Test func duplicatingNeedsTheOriginal() async throws {
        let e = try await CloudEnv()
        try e.lib.addJPEG("IMG_1.jpg")
        try await e.makeCloudOnly("IMG_1")
        let id = try e.id("IMG_1")
        #expect(await e.library.duplicate([id])[id] as? CloudOriginalError == .notOnThisMac("IMG_1"))
    }

    // MARK: - Nothing reads it

    @Test func duplicatesAndTheFavoritesFolderSkipIt() async throws {
        let e = try await CloudEnv()
        let data = try Data(contentsOf: e.lib.addJPEG("IMG_1.jpg"))
        try e.lib.addFile("Copy/IMG_2.jpg", bytes: data)
        try await e.makeCloudOnly("IMG_1")
        await e.library.duplicateRefreshDone()
        #expect(try e.index.duplicateSets().isEmpty)
        let (first, second) = (try e.id("IMG_1"), try e.id("Copy/IMG_2"))
        #expect(await e.library.trashRedundantCopies(keeping: first, others: [second])[second] != nil)
        #expect(e.bytes("Copy/IMG_2.jpg") == data)

        #expect(await e.library.apply([.setFavorite(true)], to: [first]).isEmpty)
        try e.lib.addFile("\(LibrarySettings.favoritesFolderName)/IMG_1.jpg", bytes: Data("old".utf8))
        _ = try FavoritesFolder(index: e.index, root: e.lib.root).sync()
        #expect(e.bytes("IMG_1.jpg") == nil)  // nothing was copied back over the missing original
    }

    @Test func aDownloadedFileWithoutTagsTakesNoTagsAway() async throws {
        var registry = FeatureRegistry()
        let store = FileTags()
        registry.metadataStores = [store]
        let e = try await CloudEnv(registry: registry)
        try e.lib.addJPEG("IMG_1.jpg")
        try e.lib.addSidecar("IMG_1.xmp", tags: ["Sea"])
        await e.rescan()
        #expect(store.tags(e.lib.url("IMG_1.jpg")) == ["Sea"])
        try await e.makeCloudOnly("IMG_1")
        store.forget(e.lib.url("IMG_1.jpg"))  // the tags were the file's
        await e.rescan()
        let id = try e.id("IMG_1")
        #expect(try e.index.metadata(ofPhoto: id).tags == ["Sea"])
        try await e.library.downloadOriginals(of: id, provider: e.provider)
        #expect(try e.index.metadata(ofPhoto: id).tags == ["Sea"])
        #expect(store.tags(e.lib.url("IMG_1.jpg")) == ["Sea"])
    }

    // MARK: - The manifest

    @Test func theIndexIsRebuiltFromTheManifest() async throws {
        let e = try await CloudEnv()
        try e.lib.addJPEG("IMG_1.jpg")
        try e.lib.addSidecar("IMG_1.xmp", rating: 4)
        try await e.makeCloudOnly("IMG_1")
        let fresh = try CloudEnv.open(e.lib, e.support.appendingPathComponent("other"))
        _ = await fresh.initialSync()
        let photo = try #require(try fresh.index.photo(key: "IMG_1"))
        #expect(photo.rating == 4 && photo.cloudPreview != nil)
        #expect(try fresh.index.cloudEntries().count == 1)
    }

    @Test(arguments: ["", "{", "{\"version\":1,\"photos\":[{\"id\":\"x\"}]}", "[]"])
    func aDamagedManifestDropsNoPhoto(_ text: String) async throws {
        let e = try await CloudEnv()
        try e.lib.addJPEG("IMG_1.jpg")
        try await e.makeCloudOnly("IMG_1")
        try Data(text.utf8).write(to: e.manifest)
        await e.rescan()
        #expect(try e.keys() == ["IMG_1"])
        #expect(try CloudManifest(data: Data(contentsOf: e.manifest)).photos.count == 1)  // written again
        let kept = try FileManager.default.contentsOfDirectory(atPath: e.lib.url(".loupe/cloud").path)
            .filter { $0.hasPrefix("manifest-damaged-") }
        #expect(kept.count == 1)
        #expect(e.bytes(".loupe/cloud/" + (kept.first ?? "")) == Data(text.utf8))
    }

    @Test func aMissingManifestIsWrittenAgainAndAnUnreadableOneIsKept() async throws {
        let e = try await CloudEnv()
        try e.lib.addJPEG("IMG_1.jpg")
        try await e.makeCloudOnly("IMG_1")
        try e.lib.remove(".loupe/cloud/manifest.json")
        await e.rescan()
        #expect(try e.keys() == ["IMG_1"])
        #expect(try CloudManifest(data: Data(contentsOf: e.manifest)).photos.count == 1)

        chmod(e.manifest.path, 0)
        let fresh = try CloudEnv.open(e.lib, e.support)
        _ = await fresh.initialSync()
        chmod(e.manifest.path, 0o644)
        #expect(try fresh.index.photo(key: "IMG_1") != nil)
    }

    @Test func withADamagedManifestAndANewIndexThePreviousOneHelps() async throws {
        let e = try await CloudEnv()
        try e.lib.addJPEG("IMG_1.jpg")
        try e.lib.addJPEG("IMG_2.jpg", width: 50)
        try await e.makeCloudOnly("IMG_1", "IMG_2")
        try Data("{".utf8).write(to: e.manifest)
        let fresh = try CloudEnv.open(e.lib, e.support.appendingPathComponent("other"))
        _ = await fresh.initialSync()
        #expect(try fresh.index.photo(key: "IMG_1") != nil)  // IMG_2 was recorded last
    }

    @Test func aNewerManifestIsReadButNotWritten() async throws {
        let e = try await CloudEnv()
        try e.lib.addJPEG("A/IMG_1.jpg")
        try FileManager.default.createDirectory(at: e.lib.url("B"), withIntermediateDirectories: true)
        try await e.makeCloudOnly("A/IMG_1")
        let text = try String(contentsOf: e.manifest, encoding: .utf8)
            .replacingOccurrences(of: "\"version\":1", with: "\"more\":{},\"version\":2")
        try Data(text.utf8).write(to: e.manifest)
        await e.rescan()
        let id = try e.id("A/IMG_1")
        #expect(await e.library.move([id], toFolder: "B")[id] is CloudRecordsError)
        #expect(try e.keys() == ["A/IMG_1"])
        #expect(try String(contentsOf: e.manifest, encoding: .utf8) == text)
    }

    @Test func pathsOutOfTheLibraryAreRefused() async throws {
        let e = try await CloudEnv()
        try e.lib.addJPEG("IMG_1.jpg")
        try await e.makeCloudOnly("IMG_1")
        let entry = try #require(await e.library.cloud.all().first)
        #expect(entry.isValid)
        for path in ["../x.jpg", "/x.jpg", "a//x.jpg", "a/../x.jpg", "", ".loupe/x.jpg"] {
            var bad = entry
            bad.files[0].path = path
            #expect(!bad.isValid, "\(path)")
            bad = entry
            bad.files[0].cloudPath = path
            #expect(!bad.isValid, "\(path)")
        }
        var bad = entry
        bad.preview = "../manifest.json"
        #expect(!bad.isValid)
    }

    // MARK: - Downloading

    @Test func aDownloadBringsTheSameFileBack() async throws {
        let e = try await CloudEnv()
        let date = Date(timeIntervalSince1970: 1_500_000_000.123)
        let url = try e.lib.addJPEG("IMG_1.jpg")
        try FileManager.default.setAttributes([.modificationDate: date, .creationDate: date], ofItemAtPath: url.path)
        let (data, stamp) = (try Data(contentsOf: url), FileHash.stamp(url))
        try await e.makeCloudOnly("IMG_1")
        try await e.library.downloadOriginals(of: e.id("IMG_1"), provider: e.provider)
        await e.library.finishDownloads()

        #expect(e.bytes("IMG_1.jpg") == data)
        #expect(FileHash.stamp(url)?.modified == stamp?.modified)
        #expect(abs(try #require(url.resourceValues(forKeys: [.creationDateKey]).creationDate).timeIntervalSince(date)) < 0.01)
        #expect(try e.info("IMG_1").cloudState == .inCloud && e.info("IMG_1").preview == nil)
        #expect(e.provider.isOnlineOnly(e.cloud.url("IMG_1.jpg")))
        #expect(try await e.upload().uploaded == 0)
        #expect(try CloudManifest(data: Data(contentsOf: e.manifest)).photos.isEmpty)
        #expect(try FileManager.default.contentsOfDirectory(atPath: e.lib.url(".loupe/cloud/downloads").path).isEmpty)
        // Changed later, it replaces its own copy in the cloud as ever.
        try e.lib.addJPEG("IMG_1.jpg", width: 99)
        await e.rescan()
        #expect(try await e.upload().uploaded == 1)
        #expect(!FileManager.default.fileExists(atPath: e.cloud.url("IMG_1 (2).jpg").path))
    }

    @Test func aDownloadThatFailsChangesNothing() async throws {
        let e = try await CloudEnv()
        try e.lib.addJPEG("IMG_1.jpg")
        try await e.makeCloudOnly("IMG_1")
        let id = try e.id("IMG_1")
        func fails(_ expected: CloudOriginalError) async {
            await #expect(throws: expected) { try await e.library.downloadOriginals(of: id, provider: e.provider) }
        }
        e.provider.isOffline = true
        await fails(.unavailable)
        e.provider.isOffline = false
        e.provider.free = 1000
        await fails(.noSpace)
        e.provider.free = nil
        // Same size and time, other content.
        let copy = e.cloud.url("IMG_1.jpg"), stamp = try #require(FileHash.stamp(copy))
        chmod(copy.path, 0o644)
        try Data(count: Int(stamp.size)).write(to: copy)
        try FileManager.default.setAttributes(
            [.modificationDate: Date(timeIntervalSince1970: stamp.modified)], ofItemAtPath: copy.path)
        await fails(.changed("IMG_1.jpg"))
        try e.cloud.remove("IMG_1.jpg")
        await fails(.unavailable)

        #expect(e.bytes("IMG_1.jpg") == nil)
        #expect(try e.info("IMG_1").cloudState == .onlyInCloud)
        #expect(try FileManager.default.contentsOfDirectory(atPath: e.lib.url(".loupe/cloud/downloads").path).isEmpty)
    }

    @Test func aDownloadNeverReplacesAFile() async throws {
        let e = try await CloudEnv()
        try e.lib.addJPEG("IMG_1.jpg")
        try await e.makeCloudOnly("IMG_1")
        let id = try e.id("IMG_1"), url = e.lib.url("IMG_1.jpg")
        e.provider.during = { try? Data("new".utf8).write(to: url) }
        await #expect(throws: CloudOriginalError.nameTaken("IMG_1.jpg")) {
            try await e.library.downloadOriginals(of: id, provider: e.provider)
        }
        #expect(e.bytes("IMG_1.jpg") == Data("new".utf8))
        await e.rescan()
        #expect(try e.keys() == ["IMG_1", "IMG_1 (1)"])
    }

    @Test func aPhotoMovedOrDeletedDuringItsDownload() async throws {
        let e = try await CloudEnv()
        let data = try Data(contentsOf: e.lib.addJPEG("A/IMG_1.jpg"))
        try FileManager.default.createDirectory(at: e.lib.url("B"), withIntermediateDirectories: true)
        try await e.makeCloudOnly("A/IMG_1")
        let id = try e.id("A/IMG_1"), library = e.library
        e.provider.during = { _ = await library.move([id], toFolder: "B") }
        try await e.library.downloadOriginals(of: id, provider: e.provider)
        #expect(e.bytes("B/IMG_1.jpg") == data && e.bytes("A/IMG_1.jpg") == nil)
        #expect(try e.keys() == ["B/IMG_1"])
        #expect(try e.info("B/IMG_1").cloudState == .inCloud)
    }

    @Test func severalFilesCountByBytes() async throws {
        var bytes = CloudDownloadBytes(sizes: [300, 100])
        #expect(bytes.fraction == nil)
        bytes.report(0.5)
        #expect(bytes.fraction == 0.375)
        bytes.report(0.2)  // never backwards
        #expect(bytes.fraction == 0.375)
        bytes.fileDone()
        #expect(bytes.fraction == nil)  // the next file doesn't say yet
        bytes.report(0.5)
        #expect(bytes.fraction == 0.875)
        bytes.fileDone()
        #expect(bytes.fraction == 1)
        #expect(CloudDownloadBytes(sizes: [0]).fraction == nil)

        let e = try await CloudEnv()
        try e.lib.addJPEG("IMG_1.jpg")
        try e.lib.addFakeRaw("IMG_1.CR2")
        try await e.makeCloudOnly("IMG_1")
        let seen = Seen()
        try await e.library.downloadOriginals(of: e.id("IMG_1"), provider: OriginalsCloud(fractions: [0.5])) { seen.add($0) }
        #expect(seen.values.count == 5 && seen.values.first == .some(nil) && seen.values.last == 1)
        #expect(seen.values.compactMap { $0 }.sorted() == seen.values.compactMap { $0 })
        #expect(try e.index.versions(ofPhoto: e.id("IMG_1")).allSatisfy { !$0.isCloudOnly })
    }

    @Test func anEvictionThatIsRefusedIsTriedAgainByTheBackup() async throws {
        let e = try await CloudEnv()
        try e.lib.addJPEG("IMG_1.jpg")
        try await e.makeCloudOnly("IMG_1")
        e.provider.refusesEviction = true
        try await e.library.downloadOriginals(of: e.id("IMG_1"), provider: e.provider)
        #expect(!e.provider.isOnlineOnly(e.cloud.url("IMG_1.jpg")))
        e.provider.refusesEviction = false
        try await e.upload()
        #expect(e.provider.isOnlineOnly(e.cloud.url("IMG_1.jpg")))
    }

    // MARK: - Previews

    private struct FakePictures: CloudPreviewSource {
        var size: (Int, Int)?
        var onAsk: @Sendable (URL) -> Void = { _ in }
        func picture(of file: URL, maxPixelSize: Int) async -> CGImage? {
            onAsk(file)
            return size.flatMap { w, h in
                CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                          bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)?.makeImage()
            }
        }
    }

    @Test func aMissingOrDamagedPreviewComesFromTheCloud() async throws {
        let e = try await CloudEnv()
        try e.lib.addJPEG("IMG_1.jpg")
        try e.lib.addFakeRaw("IMG_2.CR2")
        try await e.makeCloudOnly("IMG_1")
        let id = try e.id("IMG_1"), preview = try #require(try e.info("IMG_1").preview).url
        let pictures = FakePictures(size: (64, 48))
        #expect(await e.library.repairPreview(of: id, source: pictures, provider: e.provider, onlyQuick: true) == .notNeeded)
        for damage in [Data("broken".utf8), nil] {
            if let damage { try damage.write(to: preview) } else { try FileManager.default.removeItem(at: preview) }
            #expect(await e.library.repairPreview(of: id, source: FakePictures(), provider: e.provider, onlyQuick: true) == .failed)
            #expect(await e.library.repairPreview(of: id, source: pictures, provider: e.provider, onlyQuick: true) == .repaired)
            #expect(CloudPreview.isReadable(preview))
        }
        // One that downloads the file after all.
        try FileManager.default.removeItem(at: preview)
        let greedy = FakePictures(size: (64, 48)) { chmod($0.path, 0o644) }
        #expect(await e.library.repairPreview(of: id, source: greedy, provider: e.provider, onlyQuick: true) == .repairedByDownloading)
        #expect(e.provider.isOnlineOnly(e.cloud.url("IMG_1.jpg")))
        #expect(e.provider.downloads.isEmpty)
    }

    // MARK: - State and dry run

    @Test func theStateFollowsTheBackup() async throws {
        let e = try await CloudEnv()
        try e.lib.addJPEG("IMG_1.jpg")
        try e.lib.addFakeRaw("IMG_1.CR2")
        await e.rescan()
        #expect(try e.info("IMG_1").cloudState == .none)
        try await e.upload()
        #expect(try e.info("IMG_1").cloudState == .inCloud)
        let id = try e.id("IMG_1")
        #expect(try e.index.cellInfo(ids: [id], root: e.lib.root)[id]?.cloudState == CloudState.none)
        try await e.index.dbPool.write { try $0.execute(sql: "UPDATE upload_state SET confirmedAt = NULL WHERE path LIKE '%CR2'") }
        #expect(try e.info("IMG_1").cloudState == .none)  // every version counts
        try await e.upload()
        #expect(try e.info("IMG_1").cloudState == .inCloud)
        try e.lib.addJPEG("IMG_1.jpg", width: 77)
        await e.rescan()
        #expect(try e.info("IMG_1").cloudState == .none)  // changed since
    }

    @Test func theDryRunCountsWhatTheRuleLetsGo() async throws {
        let e = try await CloudEnv()
        let old = Date(timeIntervalSince1970: 1_500_000_000)
        func add(_ path: String, _ date: Date = Date(timeIntervalSince1970: 1_500_000_000)) throws {
            let url = try e.lib.addJPEG(path)
            try FileManager.default.setAttributes([.creationDate: date, .modificationDate: date], ofItemAtPath: url.path)
        }
        for name in ["free", "favorite", "marked", "edited", "edited-edited", "broken", "legacy", "cloudonly"] { try add("\(name).jpg") }
        try add("new.jpg", Date())
        try e.lib.addFile("broken.xmp", bytes: Data("<x".utf8))
        try e.lib.addSidecar("legacy.jpg.xmp")
        _ = await e.library.initialSync()
        #expect(await e.library.apply([.setFavorite(true)], to: [try e.id("favorite")]).isEmpty)
        #expect(await e.library.apply([.setKeepLocal(true)], to: [try e.id("marked")]).isEmpty)
        try await e.makeCloudOnly("cloudonly")
        try add("notuploaded.jpg")
        await e.rescan()

        func savings(_ days: Int = 30, added: Date? = old) throws -> CloudSavings {
            try e.index.cloudSavings(folder: e.folder, days: days, root: e.lib.root, now: Date()) { _ in added }
        }
        let size = try #require(FileHash.stamp(e.lib.url("free.jpg"))?.size)
        #expect(try savings() == CloudSavings(photos: 1, bytes: size))
        #expect(try savings(added: Date()).photos == 0)  // an old photo that came into the library today
        #expect(try e.index.cloudSavings(folder: "/elsewhere", days: 30, root: e.lib.root, now: Date()) { _ in old }.photos == 0)
        try e.lib.remove("free.jpg")  // gone behind the index's back
        #expect(try savings().photos == 0)
        #expect(try e.index.cloudOnlyCount().photos == 1)
    }
}

/// Tags on files, as Finder's: ones taken away since the last push are taken away from the photo.
private final class FileTags: MetadataStore, @unchecked Sendable {
    let id = "tags"
    private let lock = NSLock()
    private var byPath: [String: [String]] = [:]
    func tags(_ url: URL) -> [String]? { lock.withLock { byPath[url.path] } }
    func forget(_ url: URL) { lock.withLock { byPath[url.path] = nil } }
    func push(_ metadata: PhotoMetadata, files: [URL], lastState: Data?) throws -> Data {
        lock.withLock { for file in files { byPath[file.path] = metadata.tags } }
        return try JSONEncoder().encode(metadata.tags)
    }
    func pull(files: [URL], lastState: Data?) throws -> [MetadataChange] {
        let last = try lastState.map { try JSONDecoder().decode([String].self, from: $0) } ?? []
        let now = files.compactMap { tags($0) }.first ?? []
        return last.filter { !now.contains($0) }.map(MetadataChange.removeTag)
            + now.filter { !last.contains($0) }.map(MetadataChange.addTag)
    }
}

private final class Seen: @unchecked Sendable {
    private let lock = NSLock()
    private var all: [Double?] = []
    var values: [Double?] { lock.withLock { all } }
    func add(_ value: Double?) { lock.withLock { all.append(value) } }
}
