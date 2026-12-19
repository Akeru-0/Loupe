import CoreGraphics
import Foundation
import GRDB
import ImageIO
import LoupeCore
import LoupeMedia
import LoupeTestSupport
import Testing
@testable import LoupeIndex

/// Gives a small picture for any file, or fails, or downloads the file as a careless cloud would.
final class FakePreviews: CloudPreviewSource, @unchecked Sendable {
    private let lock = NSLock()
    private(set) var asked: [String] = []
    var fails = false, downloads = false
    /// How long a picture takes.
    var delay: Duration = .zero

    func picture(of file: URL, maxPixelSize: Int) async -> CGImage? {
        lock.withLock { asked.append(file.lastPathComponent) }
        try? await Task.sleep(for: delay)
        if downloads { chmod(file.path, 0o644) }
        if fails { return nil }
        let context = CGContext(
            data: nil, width: 64, height: 48, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
        return context?.makeImage()
    }
}

/// `OriginalsCloud` that can be signed out, and writes down which files it was told to make online-only.
final class PhoneCloud: CloudProvider, @unchecked Sendable {
    let files = OriginalsCloud()
    var isSignedIn = true
    private let lock = NSLock()
    private(set) var evictions: [String] = []

    func tracksUploads(_ folder: URL) -> Bool { isSignedIn }
    func isUploaded(_ file: URL) -> Bool { true }
    func evict(_ file: URL) throws {
        lock.withLock { evictions.append(file.path) }
        try files.evict(file)
    }
    func freeSpace(at folder: URL) -> Int64? { files.free }
    func isOnlineOnly(_ file: URL) -> Bool { files.isOnlineOnly(file) }
    func download(
        _ file: URL, to destination: URL, timeout: Duration, progress: @escaping @Sendable (Double) -> Void
    ) async throws { try await files.download(file, to: destination, timeout: timeout, progress: progress) }
}

/// A library and a phone's folder next to it, whose files are online-only: opening one fails the test.
struct PhoneEnv {
    let lib: TestLibrary, phone: TestLibrary
    let support: URL
    let library: Library
    let cloud = PhoneCloud()
    let previews = FakePreviews()
    let folder: ConnectedFolder

    init(registry: FeatureRegistry = FeatureRegistry()) async throws {
        (lib, phone) = (try TestLibrary(), try TestLibrary())
        support = FileManager.default.temporaryDirectory.appendingPathComponent("loupe-support-\(UUID().uuidString)")
        library = try CloudEnv.open(lib, support, registry)
        await library.setSettleDelay(0)
        folder = try await library.connect(phone.root, provider: cloud)
    }

    var index: LibraryIndex { library.index }
    static let name = "19-10-16 11-16-34 0188"

    @discardableResult
    func upload(_ path: String, bytes: String? = nil, exif: [CFString: Any] = [:], tiff: [CFString: Any] = [:], width: Int = 40) throws -> URL {
        let url = phone.url(path)
        if let bytes { try phone.addFile(path, bytes: Data(bytes.utf8)) } else { try phone.addJPEG(path, width: width, exif: exif, tiff: tiff) }
        try cloud.files.evict(url)
        return url
    }

    func scan(now: Date = Date(), library: Library? = nil) async {
        await (library ?? self.library).scanConnectedFolder(folder.id, provider: cloud, now: now)
    }
    func state() async -> ConnectedFolderState { await library.connectedFolderState(folder.id) }
    func reopened() throws -> Library { try CloudEnv.open(lib, support) }
    func stems(_ scope: PhotoQuery.Scope? = nil, search: String = "") throws -> [String] {
        var query = PhotoQuery(scope: scope ?? .connectedFolder(folder.id))
        query.searchText = search
        return try index.sections(for: query).flatMap(\.photoIDs).map { try #require(try index.photo(id: $0)).stem }
    }
    func photo(_ stem: String = PhoneEnv.name) throws -> PhotoRecord {
        try #require(try index.allPhotos().first { $0.stem == stem && $0.connectedFolder != nil }, "no photo \(stem)")
    }
    func id(_ stem: String = PhoneEnv.name) throws -> Int64 { try #require(try photo(stem).id) }
    func cached(_ stem: String = PhoneEnv.name) throws -> URL {
        try #require(try index.versions(ofPhoto: id(stem)).first(where: \.isDisplay)).url(in: lib.root)
    }
    func download(_ stem: String = PhoneEnv.name) async throws { try await library.downloadOriginals(of: id(stem), provider: cloud) }
    var records: URL { lib.url(".loupe/connected/\(folder.id)/photos.json") }

    /// Every file and folder there: name, date and content.
    func contents() throws -> [String: String] {
        var found: [String: String] = [:]
        for case let path as String in try #require(FileManager.default.enumerator(atPath: phone.root.path)) {
            let url = phone.url(path)
            var st = stat()
            #expect(lstat(url.path, &st) == 0)
            let wasOnlineOnly = cloud.isOnlineOnly(url)
            if wasOnlineOnly { chmod(url.path, 0o644) }
            let content = (try? FileHash.sha256(of: url)) ?? "folder"
            if wasOnlineOnly { chmod(url.path, 0) }
            found[path] = "\(st.st_mtimespec.tv_sec).\(st.st_mtimespec.tv_nsec) \(st.st_size) \(st.st_ino) \(wasOnlineOnly) \(content)"
        }
        return found
    }
}

private func local(_ y: Int, _ mo: Int, _ d: Int, _ h: Int, _ mi: Int, _ s: Int) -> Date {
    Calendar(identifier: .gregorian).date(from: DateComponents(year: y, month: mo, day: d, hour: h, minute: mi, second: s))!
}

@Suite struct NameDateTests {
    @Test func readsTheNamesPhonesGive() {
        #expect(captureDate(fromName: "19-10-16 11-16-34 0188") == local(2019, 10, 16, 11, 16, 34))
        #expect(captureDate(fromName: "2019-10-16 11.16.34") == local(2019, 10, 16, 11, 16, 34))
        #expect(captureDate(fromName: "IMG_20191016_111634") == local(2019, 10, 16, 11, 16, 34))
        #expect(captureDate(fromName: "24-02-29 23-59-59 0001") == local(2024, 2, 29, 23, 59, 59))
    }

    @Test(arguments: [
        "IMG_0188", "19-13-16 11-16-34 0188", "23-02-29 11-16-34 0188", "19-10-16 25-16-34 0188", "19-10-16 11-61-34 0188",
        "99-10-16 11-16-34 0188", "19-10-16", "119-10-16 11-16-34 0188", "",
    ])
    func refusesWhatIsNoDate(_ name: String) { #expect(captureDate(fromName: name) == nil) }
}

@Suite struct ConnectedFolderIconTests {
    @Test(arguments: [
        ("iPad Pro", ConnectedFolder.Icon.ipad), ("IPAD", .ipad), ("Camera Uploads", .camera), ("GoPro", .camera),
        ("dslr", .camera), ("Canon R6", .camera), ("NIKON", .camera), ("Sony", .camera), ("Fujifilm", .camera),
        ("iPhone", .iphone), ("Phone", .iphone), ("my phone uploads", .iphone), ("Mac", .mac), ("Mac mini", .mac),
        ("Office mac", .mac), ("MacBook", .folder), ("Macro", .folder), ("Photos", .folder), ("", .folder),
        ("iPad camera", .ipad), ("Camera phone", .camera),
    ])
    func guessesFromTheName(_ name: String, _ icon: ConnectedFolder.Icon) { #expect(ConnectedFolder.Icon.guess(fromName: name) == icon) }

    @Test func symbols() {
        #expect(ConnectedFolder.Icon.allCases.map(\.symbol) == ["iphone", "ipad", "camera", "macbook", "folder", "cloud"])
    }

    @Test func aRecordWithoutAnIconDecodes() throws {
        let folder = ConnectedFolder(id: "a", path: "/x/Camera", name: "Camera", showsInLibrary: true, isCloud: true)
        var json = try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(folder)) as? [String: Any])
        json["icon"] = nil
        let old = try JSONDecoder().decode(ConnectedFolder.self, from: JSONSerialization.data(withJSONObject: json))
        #expect(old.icon == nil && old.symbol == "camera")
        var chosen = folder
        chosen.icon = .mac
        #expect(try JSONDecoder().decode(ConnectedFolder.self, from: JSONEncoder().encode(chosen)).symbol == "macbook")
    }

    @Test func theChoiceIsKeptAndAutomaticGuessesAgain() async throws {
        let env = try await PhoneEnv()
        try await env.library.setConnectedFolder(env.folder.id, name: "iPad")
        #expect(try env.index.connectedFolders().map(\.symbol) == ["ipad"])
        try await env.library.setConnectedFolderIcon(env.folder.id, .camera)
        #expect(try env.index.connectedFolders().map(\.symbol) == ["camera"])
        try env.upload(PhoneEnv.name + ".jpg")
        await env.scan()
        #expect(try env.index.cellInfo(ids: [env.id()], root: env.lib.root).first?.value.connectedSymbol == "camera")

        let reopened = try env.reopened()
        #expect(reopened.connectedFolders.first?.icon == .camera)
        #expect(try reopened.index.connectedFolders().map(\.symbol) == ["camera"])
        try await reopened.setConnectedFolderIcon(env.folder.id, nil)
        #expect(reopened.connectedFolders.first?.icon == nil)
        #expect(try reopened.index.connectedFolders().map(\.symbol) == ["ipad"])
    }
}

@Suite struct ConnectedFoldersTests {
    // MARK: - Connecting

    @Test func refusesFoldersThatOverlap() async throws {
        let env = try await PhoneEnv()
        let inside = env.lib.url("Trips"), below = env.phone.url("2019"), upload = try TestLibrary()
        for url in [inside, below, upload.url("a")] { try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true) }
        for url in [env.lib.root, inside, env.lib.root.deletingLastPathComponent(), env.phone.root, below] {
            await #expect(throws: ConnectedFolderError.self) { try await env.library.connect(url, provider: env.cloud) }
        }
        await #expect(throws: ConnectedFolderError.overlaps("the backup folder")) {
            try await env.library.connect(upload.url("a"), others: [(upload.root, "the backup folder")], provider: env.cloud)
        }
        #expect(env.library.connectedFolders.count == 1)
    }

    @Test func settingsComeBackAndAreTheNextDefaults() async throws {
        let env = try await PhoneEnv()
        #expect(env.folder.showsInLibrary)
        try await env.library.setConnectedFolder(env.folder.id, name: " iPhone ", showsInLibrary: false)
        try env.upload(PhoneEnv.name + ".jpg")
        await env.scan()
        _ = await env.library.apply([.setRating(4)], to: [try env.id()])
        let before = try env.contents()
        try await env.library.disconnect(env.folder.id)
        #expect(env.library.connectedFolders.isEmpty)
        #expect(try env.index.allPhotos().isEmpty)
        #expect(try env.contents() == before)

        let other = try TestLibrary()
        #expect(try await env.library.connect(other.root, provider: env.cloud).showsInLibrary == false)
        let again = try await env.library.connect(env.phone.root, provider: env.cloud)
        #expect((again.id, again.name, again.showsInLibrary) == (env.folder.id, "iPhone", false))
        await env.scan()
        #expect(try env.photo().rating == 4)
    }

    // MARK: - Following

    @Test func listsPhotosWithoutOpeningThem() async throws {
        let env = try await PhoneEnv()
        try env.upload(PhoneEnv.name + ".jpg")
        try env.upload(PhoneEnv.name + ".mov", bytes: "video")
        try env.upload("sub/20-01-02 03-04-05 0001.png", bytes: "png")
        try env.upload("notes.txt", bytes: "text")
        await env.scan()
        #expect(try env.stems() == [PhoneEnv.name, "20-01-02 03-04-05 0001"])
        let photo = try env.photo()
        #expect(photo.captureDate == local(2019, 10, 16, 11, 16, 34))
        #expect(photo.addedDate == photo.captureDate)  // there before: not recently added
        #expect(photo.hasVideo)
        let info = try #require(try env.index.cellInfo(ids: [env.id()], root: env.lib.root)[env.id()])
        #expect(info.connectedFolder == env.folder.id)
        #expect(info.badges == ["LIVE"])
        #expect(info.preview?.size == -1)
        #expect(env.cloud.files.downloads.isEmpty)
        #expect(await env.state() == .available)
        for version in try env.index.versions(ofPhoto: env.id()) {
            #expect(version.url(in: env.lib.root).path.hasPrefix(env.lib.root.path + "/.loupe/connected/"))
        }
    }

    @Test func noticesNewChangedAndGoneFilesAndKeepsRatings() async throws {
        let env = try await PhoneEnv()
        try env.upload(PhoneEnv.name + ".jpg")
        try env.upload("20-01-02 03-04-05 0001.jpg")
        await env.scan()
        let id = try env.id()
        _ = await env.library.apply([.setRating(5), .setFavorite(true), .addTag("Sea"), .addToAlbum("Best")], to: [id])

        try env.upload("20-01-02 03-04-06 0002.jpg")
        let reopened = try env.reopened()  // after a restart too
        await env.scan(library: reopened)
        #expect(try env.photo("20-01-02 03-04-06 0002").addedDate > Date().addingTimeInterval(-60))
        #expect(try env.id() == id)

        try env.phone.remove(PhoneEnv.name + ".jpg")
        await env.scan()
        #expect(try env.stems() == ["20-01-02 03-04-05 0001", "20-01-02 03-04-06 0002"])
        try env.upload(PhoneEnv.name + ".jpg", width: 48)
        await env.scan()
        let metadata = try env.index.metadata(ofPhoto: env.id())
        #expect((metadata.rating, metadata.isFavorite, metadata.tags, metadata.albums) == (5, true, ["Sea"], ["Best"]))
    }

    @Test func anUnavailableFolderKeepsItsPhotos() async throws {
        let env = try await PhoneEnv()
        try env.upload(PhoneEnv.name + ".jpg")
        try env.upload("sub/20-01-02 03-04-05 0001.jpg")
        await env.scan()
        let all = try env.stems()

        env.cloud.isSignedIn = false
        await env.scan(now: .now + 10 * 86400)
        #expect(await env.state() == .unavailable)
        #expect(try env.stems() == all)
        env.cloud.isSignedIn = true

        let sub = env.phone.url("sub")
        chmod(sub.path, 0)  // can't be listed
        await env.scan()
        chmod(sub.path, 0o755)
        #expect(try env.stems() == all)
        #expect(await env.state() == .unavailable)

        let away = env.phone.root.appendingPathExtension("away")
        try FileManager.default.moveItem(at: env.phone.root, to: away)
        await env.scan(now: .now + 10 * 86400)
        #expect(try env.stems() == all)
        try FileManager.default.moveItem(at: away, to: env.phone.root)
        await env.scan()
        #expect(await env.state() == .available)
    }

    @Test func anEmptyFolderIsBelievedAfterADay() async throws {
        let env = try await PhoneEnv()
        try env.upload(PhoneEnv.name + ".jpg")
        await env.scan()
        _ = await env.library.apply([.setRating(3)], to: [try env.id()])
        let start = Date(), file = env.phone.url(PhoneEnv.name + ".jpg")
        let away = env.phone.root.appendingPathExtension("jpg")
        defer { try? FileManager.default.removeItem(at: away) }
        try FileManager.default.moveItem(at: file, to: away)
        await env.scan(now: start)
        await env.scan(now: start + 23 * 3600)
        #expect(await env.state() == .doubted)
        #expect(try env.stems() == [PhoneEnv.name])

        // Back for a moment: the day starts again.
        try FileManager.default.moveItem(at: away, to: file)
        await env.scan(now: start + 23.5 * 3600)
        #expect(await env.state() == .available)
        try FileManager.default.moveItem(at: file, to: away)
        await env.scan(now: start + 25 * 3600)
        #expect(try env.stems() == [PhoneEnv.name])
        let reopened = try env.reopened()
        await env.scan(now: start + 50 * 3600, library: reopened)
        #expect(try env.stems().isEmpty)

        try FileManager.default.moveItem(at: away, to: file)
        await env.scan()
        #expect(try env.photo().rating == 3)
    }

    @Test func mostOfTheFolderMissingIsDoubtedToo() async throws {
        let env = try await PhoneEnv()
        for n in 0..<30 { try env.upload("19-10-16 11-16-\(10 + n) 0001.jpg", bytes: "\(n)") }
        await env.scan()
        for n in 0..<25 { try env.phone.remove("19-10-16 11-16-\(10 + n) 0001.jpg") }
        try env.upload("21-01-01 00-00-00 0001.jpg", bytes: "new")
        await env.scan()
        #expect(await env.state() == .doubted)
        #expect(try env.stems().count == 31)
        await env.scan(now: .now + 25 * 3600)
        #expect(try env.stems().count == 6)
    }

    @Test func fiftyThousandFiles() async throws {
        let env = try await PhoneEnv()
        let fm = FileManager.default
        for n in 0..<50_000 {
            let path = env.phone.root.path + String(format: "/%02d-%02d-%02d 11-16-34 %05d.jpg", 10 + n % 15, 1 + n % 12, 1 + n % 28, n)
            #expect(fm.createFile(atPath: path, contents: nil))
        }
        let clock = ContinuousClock()
        let scan = Task { await env.scan() }
        // Edits come through meanwhile.
        var slowest = Duration.zero
        while try env.index.allPhotos().isEmpty { try await Task.sleep(for: .milliseconds(20)) }
        for _ in 0..<5 {
            let id = try #require(try await env.index.dbPool.read { try Int64.fetchOne($0, sql: "SELECT id FROM photo LIMIT 1") })
            slowest = max(slowest, await clock.measure { _ = await env.library.apply([.setRating(2)], to: [id]) })
        }
        await scan.value
        #expect(slowest < .seconds(3))
        #expect(try env.index.sections(for: PhotoQuery()).flatMap(\.photoIDs).count == 50_000)
        let again = await clock.measure { await env.scan() }
        print("50,000 files: unchanged scan \(again), slowest edit meanwhile \(slowest)")
        #expect(again < .seconds(20))
    }

    // MARK: - Where they show

    @Test func viewsShowThemAsDecided() async throws {
        let env = try await PhoneEnv()
        try env.lib.addJPEG("Mac.jpg")
        _ = await env.library.initialSync()
        try await env.library.setConnectedFolder(env.folder.id, name: "Phone")
        try env.upload(PhoneEnv.name + ".jpg")
        await env.scan()
        try env.upload("20-01-02 03-04-05 0001.mov", bytes: "video")
        await env.scan()
        let video = "20-01-02 03-04-05 0001", all = [PhoneEnv.name, video]
        _ = await env.library.apply([.setFavorite(true), .addTag("Sea")], to: [try env.id()])
        let rated = SmartAlbum(name: "x", rules: [SmartRule(field: .filename, op: .contains, value: "-")])

        #expect(try env.stems(.all) == all + ["Mac"])
        #expect(try env.stems() == all)
        #expect(try env.stems(.recentlyAdded(days: 7)) == [video, "Mac"])
        #expect(try env.stems(.mediaType(.videos)) == [video])
        #expect(try env.stems(.smartAlbum(rated)) == all)
        #expect(try env.stems(.all, search: "phone") == all)
        #expect(try env.stems(.all, search: "loupe").isEmpty)
        #expect(try env.index.hasMedia(.videos))

        try await env.library.setConnectedFolder(env.folder.id, showsInLibrary: false)
        #expect(try env.stems(.all) == ["Mac"])
        #expect(try env.stems() == all)
        #expect(try env.stems(.recentlyAdded(days: 7)) == ["Mac"])
        #expect(try env.stems(.smartAlbum(rated)).isEmpty)
        #expect(try !env.index.hasMedia(.videos))
        #expect(try env.stems(.favorites) == [PhoneEnv.name])
        #expect(try env.stems(.tag("Sea")) == [PhoneEnv.name])
        for scope: PhotoQuery.Scope in [.duplicates, .imports, .recentlyDeleted, .unableToUpload, .folderTree(".loupe")] {
            #expect(try env.stems(scope).isEmpty)
        }
        #expect(try env.index.folderPaths() == [""])
        _ = await env.library.apply([.setHidden(true)], to: [try env.id()])
        #expect(try env.stems(.hidden) == [PhoneEnv.name])
        #expect(try env.stems() == [video])
    }

    // MARK: - Records

    @Test func recordsSurviveDamageAndALostIndex() async throws {
        let env = try await PhoneEnv()
        try env.upload(PhoneEnv.name + ".jpg")
        await env.scan()
        _ = await env.library.apply([.setRating(2)], to: [try env.id()])
        _ = await env.library.apply([.setRating(4)], to: [try env.id()])

        // Without the index.
        let fresh = try CloudEnv.open(env.lib, env.support.appendingPathComponent("other"))
        await fresh.scanConnectedFolder(env.folder.id, provider: env.cloud)
        #expect(try fresh.index.allPhotos().first?.rating == 4)

        // Damaged: rebuilt, and the file kept.
        try Data("{".utf8).write(to: env.records)
        let reopened = try env.reopened()
        _ = await reopened.apply([.setFavorite(true)], to: [try env.id()])
        #expect(try env.index.metadata(ofPhoto: env.id()).rating == 4)
        let names = try FileManager.default.contentsOfDirectory(atPath: env.records.deletingLastPathComponent().path)
        #expect(names.filter { $0.hasPrefix("photos-damaged-") }.count == 1)
        #expect(try String(contentsOf: env.records, encoding: .utf8).contains("\"rating\":4"))
    }

    @Test func recordsOfANewerLoupeAreOnlyRead() async throws {
        let env = try await PhoneEnv()
        try env.upload(PhoneEnv.name + ".jpg")
        await env.scan()
        _ = await env.library.apply([.setRating(4)], to: [try env.id()])
        let text = try String(contentsOf: env.records, encoding: .utf8).replacingOccurrences(of: "\"version\":1", with: "\"version\":9")
        try Data(text.utf8).write(to: env.records)
        let reopened = try env.reopened()
        #expect(await reopened.apply([.setRating(1)], to: [try env.id()]).count == 1)
        #expect(try env.photo().rating == 4)
        #expect(try String(contentsOf: env.records, encoding: .utf8) == text)
    }

    // MARK: - Left alone

    @Test func fileOperationsRefuseThem() async throws {
        let env = try await PhoneEnv()
        try env.upload(PhoneEnv.name + ".jpg")
        try FileManager.default.createDirectory(at: env.lib.url("Trips"), withIntermediateDirectories: true)
        await env.scan()
        try await env.download()
        let before = try env.contents(), id = try env.id()
        await env.library.setTrashItem { _ in
            Issue.record("trashed")
            throw CocoaError(.fileNoSuchFile)
        }
        #expect(await env.library.move([id], toFolder: "Trips")[id] is ConnectedFolderError)
        #expect(await env.library.duplicate([id])[id] is ConnectedFolderError)
        #expect(await env.library.trash([id])[id] is ConnectedFolderError)
        #expect(await env.library.delete([id])[id] is ConnectedFolderError)
        #expect(await env.library.deletePermanently([id])[id] is ConnectedFolderError)
        _ = await env.library.recover([id])
        #expect(await env.library.trashRedundantCopies(keeping: -1, others: [id]).count == 1)
        #expect(try env.contents() == before)
        #expect(FileManager.default.fileExists(atPath: try env.cached().path))
    }

    @Test func theBackupAndOthersLeaveThemOut() async throws {
        let env = try await PhoneEnv()
        try env.upload(PhoneEnv.name + ".jpg")
        try env.upload("20-01-02 03-04-05 0001.jpg")  // the same content as the first
        await env.scan()
        for stem in [PhoneEnv.name, "20-01-02 03-04-05 0001"] { try await env.download(stem) }
        _ = await env.library.apply([.setFavorite(true)], to: [try env.id()])
        let backup = try TestLibrary()
        let report = try await CloudUploader(index: env.index, root: env.lib.root, destination: backup.root, provider: env.cloud).run()
        #expect(report.uploaded == 0)
        #expect(try FileManager.default.subpathsOfDirectory(atPath: backup.root.path).allSatisfy { !$0.hasSuffix(".jpg") })
        #expect(try env.index.cloudSavings(folder: backup.root.path, days: 30, root: env.lib.root) == CloudSavings())
        #expect(try env.index.cloudOnlyCount().photos == 0)
        #expect(try env.index.cloudOnlyPhotos(wanted: KeepRule.Choices()).isEmpty)
        try await DuplicateIndex(index: env.index, root: env.lib.root).refresh()
        #expect(try env.index.duplicateSetCount() == 0)
        _ = await env.library.initialSync()
        #expect(try env.stems().count == 2)
    }
}
