import AppKit
import Foundation
import LoupeCore
@testable import LoupeFeatures
import LoupeTestSupport
import Testing
@testable import LoupeIndex
@testable import LoupeUI

/// Downloads the test finishes by hand.
@MainActor private final class ManualWork {
    private(set) var started: [Int64] = []
    private(set) var progress: [Int64: @Sendable (Double?) -> Void] = [:]
    private var open: [Int64: CheckedContinuation<Void, any Error>] = [:]

    func run(_ id: Int64, _ progress: @escaping @Sendable (Double?) -> Void) async throws {
        started.append(id)
        self.progress[id] = progress
        try await withCheckedThrowingContinuation { open[id] = $0 }
    }

    func end(_ id: Int64, _ error: (any Error)? = nil) {
        open.removeValue(forKey: id)?.resume(with: error.map { .failure($0) } ?? .success(()))
    }
}

@MainActor private func wait(_ condition: () -> Bool, line: Int = #line) async throws {
    for _ in 0..<1500 where !condition() { try await Task.sleep(for: .milliseconds(10)) }
    try #require(condition(), "line \(line)")
}

@MainActor @Suite struct CloudDownloadsTests {
    private let work = ManualWork()
    private func makeDownloads() -> CloudDownloads { CloudDownloads { [work] in try await work.run($0, $1) } }

    @Test func waitingThenUnknownThenAFractionThenDone() async throws {
        let downloads = makeDownloads()
        var finished = 0
        downloads.onFinish = { finished += 1 }
        downloads.download([1, 2, 3])
        try await wait { downloads.states.count == 3 && work.started.count == 2 }
        #expect(downloads.states == [1: .downloading(nil), 2: .downloading(nil), 3: .waiting])
        #expect(downloads.states[1]?.text == "Downloading" && downloads.states[3]?.text == "Downloading")
        work.progress[1]?(0.409)
        try await wait { downloads.states[1]?.fraction != nil }
        #expect(downloads.states[1]?.text == "Downloading, 40 percent")
        work.progress[1]?(nil)  // the next of its files
        try await wait { downloads.states[1] == .downloading(nil) }
        work.end(1)
        try await wait { downloads.states[1] == nil && work.started == [1, 2, 3] }
        #expect(downloads.done == 1 && downloads.total == 3)
        work.end(2)
        work.end(3)
        try await wait { downloads.states.isEmpty && finished == 1 }
        #expect(downloads.errors.isEmpty && downloads.total == 0)
    }

    @Test func aFailureTakesTheBarAwayAndIsRemembered() async throws {
        let downloads = makeDownloads()
        downloads.download([1])
        try await wait { work.started == [1] && downloads.states[1] != nil }
        work.end(1, CloudOriginalError.unavailable)
        try await wait { downloads.states.isEmpty }
        #expect(downloads.errors[1] as? CloudOriginalError == .unavailable)
        downloads.download([1])
        #expect(downloads.errors.isEmpty)
        try await wait { work.started == [1, 1] }
        work.end(1)
        try await wait { downloads.states.isEmpty && !downloads.isActive(1) }
    }

    @Test func thePhotoBeingLookedAtGoesFirst() async throws {
        let downloads = makeDownloads()
        downloads.download([1, 2, 3, 4])
        downloads.download([4], first: true)
        downloads.download([1], first: true)  // is being downloaded
        try await wait { work.started == [1, 2] }
        work.end(1)
        try await wait { work.started.count == 3 }
        #expect(work.started == [1, 2, 4])
        #expect(downloads.total == 4)
    }

    @Test func withoutTheCloudTheRestIsNotTried() async throws {
        let downloads = makeDownloads()
        downloads.download(Array(1...20))
        for id in Int64(1)...4 {
            try await wait { work.started.contains(id) || !downloads.isActive(id) }
            work.end(id, CloudOriginalError.unavailable)
        }
        try await wait { downloads.states.isEmpty && !downloads.isActive(20) }
        #expect(work.started.count <= 5 && downloads.errors.count == 20)
    }

    @Test func oneCanBeCancelled() async throws {
        let downloads = makeDownloads()
        var finished = 0
        downloads.onFinish = { finished += 1 }
        downloads.download([1, 2, 3])
        try await wait { work.started == [1, 2] }
        downloads.cancel(3)
        #expect(!downloads.isActive(3) && downloads.isActive(1) && downloads.errors.isEmpty)
        downloads.cancel(4)
        work.end(1, CancellationError())
        work.end(2)
        try await wait { finished == 1 && downloads.states.isEmpty }
        #expect(work.started == [1, 2] && downloads.total == 0)
    }

    @Test func fetchingWaitsAndThrows() async throws {
        let downloads = makeDownloads()
        let fetch = Task { try await downloads.fetch([1, 2]) }
        try await wait { work.started.count == 2 }
        work.end(2, CloudOriginalError.noSpace)
        work.end(1)
        await #expect(throws: CloudOriginalError.noSpace) { try await fetch.value }
        let stopped = Task { try await downloads.fetch([5, 6, 7]) }
        try await wait { work.started.contains(5) && work.started.contains(6) && downloads.isActive(7) }
        downloads.cancelAll()
        work.end(5, CancellationError())
        work.end(6, CancellationError())
        await #expect(throws: CancellationError.self) { try await stopped.value }
        #expect(downloads.errors[5] == nil)
    }

    @Test func tilesHearAboutChangesAtMostTenTimesASecond() async throws {
        let downloads = makeDownloads()
        var calls: [Set<Int64>] = []
        downloads.onChange = { calls.append($0) }
        downloads.download([1])
        try await wait { work.started == [1] }
        let start = ContinuousClock.now
        for i in 1...300 {
            work.progress[1]?(Double(i) / 300)
            if i % 10 == 0 { try await Task.sleep(for: .milliseconds(10)) }
        }
        try await wait { downloads.states[1]?.fraction == 1 }
        let seconds = (ContinuousClock.now - start) / .seconds(1)
        #expect(Double(calls.count) <= seconds * 10 + 3)
        #expect(calls.allSatisfy { $0 == [1] })
        work.end(1)
        try await wait { downloads.states.isEmpty }
    }
}

@MainActor @Suite struct BadgeColorTests {
    /// A photo in two halves: white (or the gray `light`) on the left or at the top.
    private func cell(whiteArea: CGRect, light: CGFloat = 1) throws -> PhotoCellView {
        let context = try #require(CGContext(
            data: nil, width: 320, height: 320, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.setFillColor(CGColor(gray: light, alpha: 1))
        context.fill(whiteArea)
        let view = PhotoCellView()
        view.frame = CGRect(x: 0, y: 0, width: 160, height: 160)
        view.show(CellInfo(
            id: 1, displayFile: MediaFile(url: URL(fileURLWithPath: "/x/IMG_1.jpg"), size: 1, modified: .now, created: .now),
            displayKind: .raw, rating: 5, isFavorite: true, isEdited: true, badges: ["RAW"], cloudState: .inCloud), showsCloud: true)
        view.setImage(context.makeImage(), failed: false)
        view.layout()
        return view
    }

    /// In the order of `badgePictures`: file types, rating, heart, edited, cloud.
    private func expect(_ view: PhotoCellView, black: [Bool]) {
        let wanted = [
            BadgeImages.text("RAW", scale: 2, isBlack: black[0]), BadgeImages.text("★5", scale: 2, isBlack: black[1]),
            BadgeImages.symbol("heart.fill", scale: 2, isBlack: black[2]),
            BadgeImages.symbol("slider.horizontal.3", scale: 2, isBlack: black[3]),
            BadgeImages.symbol("icloud.fill", scale: 2, isBlack: black[4]),
        ]
        #expect(view.badgePictures.count == 5)
        #expect(zip(view.badgePictures, wanted).map { $0 === $1?.image } == [true, true, true, true, true])
    }

    @Test func badgesAreBlackOnLightPartsOfThePhotoAndWhiteOnDarkOnes() throws {
        expect(try cell(whiteArea: .zero), black: [false, false, false, false, false])
        expect(try cell(whiteArea: CGRect(x: 0, y: 0, width: 320, height: 320)), black: [true, true, true, true, true])
        expect(try cell(whiteArea: CGRect(x: 0, y: 0, width: 160, height: 320)), black: [true, false, false, true, false])
        expect(try cell(whiteArea: CGRect(x: 0, y: 160, width: 320, height: 160)), black: [false, false, true, true, true])  // the top
    }

    @Test func badgesStayWhiteUnlessThePhotoIsVeryLight() throws {
        let all = CGRect(x: 0, y: 0, width: 320, height: 320)
        expect(try cell(whiteArea: all, light: 0.75), black: [false, false, false, false, false])
        expect(try cell(whiteArea: all, light: 0.93), black: [true, true, true, true, true])
    }

    @Test func anotherPhotoOfTheSameSizeChangesTheColors() throws {
        let view = try cell(whiteArea: .zero)
        view.setImage(try cell(whiteArea: CGRect(x: 0, y: 0, width: 320, height: 320)).image, failed: false)
        #expect(view.needsLayout)
        view.layout()
        expect(view, black: [true, true, true, true, true])
    }
}

@MainActor @Suite struct DownloadBarTests {
    /// The middle of what is drawn in a symbol's picture, without its shadow, in points from the top.
    private func inkCenter(of symbol: String) throws -> CGFloat {
        let picture = try #require(BadgeImages.symbol(symbol, scale: 2))
        let data = try #require(picture.image.dataProvider?.data) as Data
        let rows = (0..<picture.image.height).filter { y in
            (0..<picture.image.width).contains { data[y * picture.image.bytesPerRow + $0 * 4] > 150 }  // white, not shadow
        }
        return CGFloat(try #require(rows.first) + #require(rows.last) + 1) / 4
    }

    @Test func theBarLiesOverThePhotoClearOfTheBadges() throws {
        let view = PhotoCellView()
        view.frame = CGRect(x: 0, y: 0, width: 160, height: 160)
        let file = MediaFile(url: URL(fileURLWithPath: "/x/IMG_1.jpg"), size: 1, modified: .now, created: .now)
        view.setImage(try image(width: 160, height: 100), failed: false)
        view.show(CellInfo(
            id: 1, displayFile: file, displayKind: .raw, rating: 5, isFavorite: true, isEdited: true,
            badges: ["RAW", "JPG"], cloudState: .onlyInCloud), showsCloud: true)
        view.layoutSubtreeIfNeeded()
        view.layout()
        let photo = view.photoFrame, badges = view.badgeFrames
        #expect(badges.count == 5 && view.bar == nil)
        let heart = badges[2], cloud = badges[4]
        #expect(cloud.maxX > photo.maxX - 10 && cloud.minY < photo.minY + 10)  // the top right corner
        #expect(heart.maxX <= cloud.minX)
        let centers = try [("heart.fill", heart), ("icloud", cloud)].map { try inkCenter(of: $0.0) + $0.1.minY - BadgeImages.margin }
        #expect(abs(centers[0] - centers[1]) <= 0.5)
        view.showDownload(.downloading(0.25))
        view.layout()
        let bar = try #require(view.bar)
        #expect(view.photoFrame == photo && view.badgeFrames == badges)  // nothing moved
        #expect(photo.contains(bar.frame) && bar.frame.maxY > photo.maxY - 3)
        #expect(badges.allSatisfy { !$0.intersects(bar.frame) })
        #expect(zip(badges, badges.dropFirst()).allSatisfy { !$0.intersects($1) })
        bar.layoutIfNeeded()
        #expect(abs(bar.fillFrame.width - bar.bounds.width / 4) < 0.01 && !bar.isSweeping)
        #expect(view.accessibilityValue() as? String == "Downloading, 25 percent")
        view.showDownload(nil)
        #expect(bar.isHidden && view.accessibilityValue() as? String == "Only in the cloud")
    }

    @Test func unknownProgressMovesUnlessMotionIsReduced() {
        let bar = DownloadBarLayer()
        bar.frame = CGRect(x: 0, y: 0, width: 100, height: 3)
        bar.reducesMotion = false
        bar.show(.waiting)
        bar.layoutIfNeeded()
        #expect(bar.isSweeping && !bar.isHidden)
        bar.show(.downloading(0.5))
        bar.layoutIfNeeded()
        #expect(!bar.isSweeping && bar.fillFrame.width == 50)
        let still = DownloadBarLayer()
        still.reducesMotion = true
        still.frame = bar.frame
        still.show(.downloading(nil))
        still.layoutIfNeeded()
        #expect(!still.isSweeping && still.fillFrame.width == 100)
    }

    @Test func theMosaicShowsBarsOnlyWhereSomethingDownloads() {
        let mosaic = MosaicView()
        let scroll = NSScrollView(frame: CGRect(x: 0, y: 0, width: 300, height: 200))
        scroll.documentView = mosaic
        var states: [Int64: CloudDownloads.State] = [:]
        mosaic.downloadState = { states[$0] }
        mosaic.columns = 10
        mosaic.photos = (1...20).map { .init(id: $0, file: nil, kind: .jpeg) }
        mosaic.relayout(width: 300)
        #expect(mosaic.shownBars.isEmpty)
        states[3] = .waiting
        mosaic.showDownloads([3])
        #expect(Array(mosaic.shownBars.keys) == [2])
        states = [:]
        mosaic.showDownloads([3])
        #expect(mosaic.shownBars.isEmpty)
    }

    private func image(width: Int, height: Int) throws -> CGImage {
        try #require(CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)?.makeImage())
    }
}

private final class MemoryPreferences: PreferenceStore, @unchecked Sendable {
    private var values: [String: Any] = [:]
    func string(forKey key: String) -> String? { values[key] as? String }
    func bool(forKey key: String) -> Bool? { values[key] as? Bool }
    func set(_ value: String?, forKey key: String) { values[key] = value }
    func set(_ value: Bool, forKey key: String) { values[key] = value }
}

private final class FakeCloud: CloudProvider, @unchecked Sendable {
    private let lock = NSLock()
    private var offline = false
    private var count = 0
    private var slow = false
    /// Downloads only end by being cancelled.
    var isSlow: Bool {
        get { lock.withLock { slow } }
        set { lock.withLock { slow = newValue } }
    }
    var isOffline: Bool {
        get { lock.withLock { offline } }
        set { lock.withLock { offline = newValue } }
    }
    var downloads: Int { lock.withLock { count } }
    func tracksUploads(_ folder: URL) -> Bool { true }
    func isUploaded(_ file: URL) -> Bool { true }
    func evict(_ file: URL) throws { chmod(file.path, 0) }
    func freeSpace(at folder: URL) -> Int64? { .max }
    func isOnlineOnly(_ file: URL) -> Bool { !FileManager.default.isReadableFile(atPath: file.path) }
    func download(_ file: URL, to destination: URL, timeout: Duration, progress: @escaping @Sendable (Double) -> Void) async throws {
        lock.withLock { count += 1 }
        if isOffline { throw CocoaError(.ubiquitousFileUnavailable) }
        if isSlow { try await Task.sleep(for: .seconds(600)) }
        chmod(file.path, 0o644)
        try Self.copyContent(of: file, to: destination)
    }
}

/// Keeps the links; asks nothing.
@MainActor private final class LinkContext: ActionContext {
    var copied: [String] = []
    var libraryRoot: URL?
    func share(_ urls: [URL]) {}
    func log(_ message: String) {}
    func present(_ error: any Error) { Issue.record(error) }
    func chooseApplication() async -> URL? { nil }
    func addCloudFolder() async {}
    func confirm(_ question: String, detail: String, button: String) async -> Bool { false }
    func choose(_ question: String, detail: String, buttons: [String]) async -> Int? { nil }
    func askLinkPassword(maxDays: Int?, problem: String?) async -> LinkPassword? { nil }
    func copyLink(_ text: String, notice: String) { copied.append(text) }
    func notifyBriefly(_ message: String) {}
    func cloudFoldersChanged() {}
    func showSharingSettings() {}
}

/// A Nextcloud that has one file, can copy it, and has folders everywhere else.
private final class OneFileServer: HTTPTransport, @unchecked Sendable {
    let path: String, size: Int64, modified: Date
    private let lock = NSLock()
    private var log: [String] = []
    private var target: String?
    var calls: [String] { lock.withLock { log } }
    init(path: String, size: Int64, modified: Date) { (self.path, self.size, self.modified) = (path, size, modified) }

    func send(_ request: URLRequest, file: URL?) async throws -> (Data, HTTPURLResponse) {
        let url = request.url!.absoluteString, method = request.httpMethod!
        let (status, body) = lock.withLock { () -> (Int, String) in
            log.append(method + " " + url.components(separatedBy: "/files/u/").last!)
            switch method {
            case "COPY":
                target = request.value(forHTTPHeaderField: "Destination")
                return (201, "")
            case "PROPFIND":
                let isFile = url.hasSuffix("/files/u/" + path) || url == target
                let format = DateFormatter()
                format.locale = Locale(identifier: "en_US_POSIX")
                format.timeZone = .gmt
                format.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
                return (207, """
                    <d:multistatus xmlns:d="DAV:" xmlns:oc="http://owncloud.org/ns"><d:response><d:href>/x</d:href>
                    <oc:fileid>7</oc:fileid><oc:size>\(isFile ? size : 0)</oc:size>
                    <d:getlastmodified>\(format.string(from: modified))</d:getlastmodified>
                    <d:resourcetype>\(isFile ? "" : "<d:collection/>")</d:resourcetype></d:response></d:multistatus>
                    """)
            default: return (500, "")
            }
        }
        return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!)
    }
}

/// The app with a photo whose original is only in a cloud in a temp folder.
@MainActor @Suite struct CloudOriginalsModelTests {
    private let lib: TestLibrary
    private let dir: URL
    private let cloudFolder: URL
    private let cloud = FakeCloud()

    init() throws {
        _ = NSApplication.shared  // the viewer asks it for its window
        lib = try TestLibrary()
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("loupe-originals-\(UUID().uuidString)")
        cloudFolder = dir.appendingPathComponent("Cloudy")
        try FileManager.default.createDirectory(at: cloudFolder, withIntermediateDirectories: true)
    }

    private func openModel(_ nextcloud: Nextcloud? = nil) async throws -> AppModel {
        let preferences = MemoryPreferences()
        preferences.set(
            String(decoding: try JSONEncoder().encode(LibrarySettings(rootPath: lib.root.path)), as: UTF8.self),
            forKey: AppModel.settingsKey)
        let model = AppModel(
            preferences: preferences, rootOverride: nil, supportDirectory: dir, cacheDirectory: dir, nextcloud: nextcloud)
        model.uploadProvider = cloud
        model.uploadAwake = KeepAwake(power: FakePower(), reason: "test")
        var settings = model.settings
        settings.editMarkers.append("_test")  // opens the library, as `launch()` does
        model.updateSettings(settings)
        try await wait { model.library != nil && !model.isScanning }
        return model
    }

    /// Opens the library, backs it up and takes the photo's original away.
    private func openWithCloudOnlyPhoto(
        in folder: URL? = nil, _ nextcloud: Nextcloud? = nil
    ) async throws -> (model: AppModel, id: Int64) {
        if !isHere { try lib.addJPEG("IMG_1.jpg") }  // a test may have told its server the file's date
        let cloudFolder = folder ?? cloudFolder
        let model = try await openModel(nextcloud)
        model.setUploadFolder(cloudFolder)
        try await wait { if case .finished = model.uploadStatus { true } else { false } }
        let library = try #require(model.library)
        let id = try #require(try library.index.photo(key: "IMG_1")?.id)
        try await library.recordOriginals(of: id, inFolder: CloudUploader.recordedPath(of: cloudFolder))
        try lib.remove("IMG_1.jpg")
        await library.handleFolderChanges([lib.root], rescanAll: true)
        try #require(try library.index.photo(id: id)?.cloudID != nil)
        return (model, id)
    }

    private var isHere: Bool { FileManager.default.fileExists(atPath: lib.url("IMG_1.jpg").path) }

    @Test func openingAPhotoBringsItsOriginalBack() async throws {
        let (model, id) = try await openWithCloudOnlyPhoto()
        cloud.isOffline = true
        model.viewerPhotoID = id
        let viewer = PhotoViewerModel(app: model)
        viewer.start()
        try await wait { viewer.image != nil }  // the preview
        #expect(viewer.isStill && viewer.cloudBadge?.symbol == "icloud")
        try await wait { viewer.downloadProblem != nil && viewer.download == nil }
        #expect(viewer.downloadProblem == "Cloudy isn't available right now — showing the preview.")
        #expect(viewer.image != nil && viewer.download == nil && !isHere)

        cloud.isOffline = false
        viewer.show(nil)
        viewer.stop()
        let again = PhotoViewerModel(app: model)
        again.start()
        try await wait { isHere && again.records != nil }
        try await wait { again.focusedVersion?.isCloudOnly == false && again.image != nil }
        #expect(again.downloadProblem == nil)
        again.stop()
        await model.library?.stop()
    }

    @Test func actionsDownloadFirst() async throws {
        let (model, id) = try await openWithCloudOnlyPhoto()
        let library = try #require(model.library)
        let selection = try library.index.actionSelection(ids: [id], root: lib.root)
        let share = try #require(model.actionEntries(for: selection).joined().first { $0.id == "share" })
        #expect(!share.children.isEmpty)
        var ran = false
        cloud.isOffline = true
        await #expect(throws: (any Error).self) { try await model.withOriginals(of: [id]) { ran = true } }
        #expect(!ran && !isHere)
        cloud.isOffline = false
        try await model.withOriginals(of: [id]) { ran = isHere }
        #expect(ran)
        #expect(try await library.index.cloudOnly(among: [id]).isEmpty)
        try await model.withOriginals(of: [id]) {}
        #expect(cloud.downloads == 2)  // nothing more to download
        await library.stop()
    }

    /// From the Share menu to the server, with the real index.
    @Test func aLinkIsMadeWithoutDownloading() async throws {
        let account = dir.appendingPathComponent("CloudStorage/Nextcloud-test"), backup = account.appendingPathComponent("Backup")
        for folder in [backup, account.appendingPathComponent("Disk/Family")] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        try lib.addJPEG("IMG_1.jpg")
        let size = try #require(FileHash.stamp(lib.url("IMG_1.jpg")))
        let server = OneFileServer(path: "Backup/IMG_1.jpg", size: size.size, modified: Date(timeIntervalSince1970: size.modified))
        let nextcloud = Nextcloud(transport: server)
        try nextcloud.use(NextcloudAccount(server: "https://cloud.example.com", loginName: "u", userID: "u", appPassword: "k"))
        try nextcloud.setPrivateFolder(account.appendingPathComponent("Disk/Family"))
        try nextcloud.setRemovesPrivateLocation(false)  // so there is no question
        let (model, id) = try await openWithCloudOnlyPhoto(in: backup, nextcloud)
        let library = try #require(model.library)
        let selection = try library.index.actionSelection(ids: [id], root: lib.root)
        let source = try #require(try library.cloudSources(of: selection.targetFiles()).first)
        #expect(source.key == lib.url("IMG_1.jpg") && Nextcloud.serverPath(of: source.value.url.path) == "Backup/IMG_1.jpg")
        #expect(source.value.size == size.size && source.value.pixels != nil)
        #expect(FileManager.default.fileExists(atPath: try #require(source.value.preview).path))

        let context = LinkContext()
        let entries = Array(model.actionEntries(for: selection).joined())
        let share = try #require(entries.first { $0.id == "share" }?.children.first { $0.id == "share.nextcloud" })
        let link = try #require(share.children.first { $0.id == "share.nextcloud.private" }?.children.first { $0.id.hasSuffix(".original") })
        try await link.perform?(context)
        #expect(context.copied == ["https://cloud.example.com/index.php/f/7"])
        #expect(server.calls.filter { !$0.hasPrefix("PROPFIND") } == ["COPY Backup/IMG_1.jpg"])
        #expect(cloud.downloads == 0 && !isHere)

        // What has to be read is downloaded, unless it is cancelled, and an error says why it wasn't.
        cloud.isSlow = true
        let stopped = Task { try await model.nextcloud.fetchOriginal(lib.url("IMG_1.jpg")) }
        try await wait { cloud.downloads == 1 }
        stopped.cancel()
        await #expect(throws: CancellationError.self) { try await stopped.value }
        try await wait { !model.cloudDownloads.isActive(id) }
        cloud.isSlow = false
        cloud.isOffline = true
        await #expect(throws: (any Error).self) { try await model.nextcloud.fetchOriginal(lib.url("IMG_1.jpg")) }
        cloud.isOffline = false
        try await model.nextcloud.fetchOriginal(lib.url("IMG_1.jpg"))
        #expect(isHere && cloud.downloads == 3)
        try await model.nextcloud.fetchOriginal(lib.url("IMG_1.jpg"))
        #expect(try cloud.downloads == 3 && library.cloudSources(of: selection.targetFiles()).isEmpty)
        await library.stop()
    }

    @Test func favoritesAndMarkedPhotosComeBack() async throws {
        let (model, id) = try await openWithCloudOnlyPhoto()
        let library = try #require(model.library)
        model.downloadWantedOriginals(retrying: true)
        #expect(!model.cloudDownloads.isActive(id))
        #expect(await library.apply([.setKeepLocal(true)], to: [id]).isEmpty)
        model.downloadWantedOriginals(retrying: false)
        try await wait { isHere }
        await library.stop()
    }

    @Test func theMenuOffersWhatFits() async throws {
        let (model, id) = try await openWithCloudOnlyPhoto()
        let library = try #require(model.library)
        func titles() throws -> [String] {
            model.cloudMenuItems(for: [try #require(try library.index.photo(id: id))]).map(\.title)
        }
        #expect(try titles() == ["Download Original", "Keep on This Mac", "Keep Only in Cloud"])
        #expect(await library.apply([.setKeepLocal(true)], to: [id]).isEmpty)
        let photo = try #require(try library.index.photo(id: id))
        #expect(model.cloudMenuItems(for: [photo]).map(\.state) == [.off, .on, .on])
        model.downloadOriginals([id])
        try await wait { isHere && !model.cloudDownloads.isActive(id) }
        // Still there, so it can be found, but with nothing to do.
        #expect(try titles() == ["Download Original", "Keep on This Mac", "Keep Only in Cloud"])
        let downloaded = try #require(try library.index.photo(id: id))
        #expect(model.cloudMenuItems(for: [downloaded]).map(\.isEnabled) == [false, true, false])
        #expect(model.cloudMenuItems(for: [downloaded]).last?.toolTip == "Turn on “Free up space on this Mac” in Settings ▸ Cloud.")
        await library.stop()
    }

    @Test func finderShowsTheCloudsCopyOfAnOriginalThatIsOnlyThere() async throws {
        let (model, id) = try await openWithCloudOnlyPhoto()
        let library = try #require(model.library)
        let version = try #require(try library.index.versions(ofPhoto: id).first)
        var urls: [URL] = []
        await model.showInFinder([version]) { urls = $0 }
        #expect(urls.count == 1 && urls[0].resolvingSymlinksInPath().path.hasPrefix(cloudFolder.resolvingSymlinksInPath().path + "/"))
        #expect(!isHere && model.alertMessage == nil)
        try FileManager.default.removeItem(at: try #require(urls.first))
        urls = []
        await model.showInFinder([version]) { urls = $0 }
        #expect(urls.isEmpty && model.alertMessage?.contains("wasn't found") == true)
        await library.stop()
    }

    @Test func showInCloudFindsTheBackupsCopy() async throws {
        let (model, id) = try await openWithCloudOnlyPhoto()
        let library = try #require(model.library)
        func shown() async throws -> [String] {
            var urls: [URL] = []
            await model.showInCloud(try library.index.versions(ofPhoto: id)) { urls = $0 }
            return urls.map { $0.resolvingSymlinksInPath().path }
        }
        let inCloud = cloudFolder.resolvingSymlinksInPath().path + "/IMG_1.jpg"
        #expect(try await shown() == [inCloud])  // only there
        model.downloadOriginals([id])
        try await wait { isHere && !model.cloudDownloads.isActive(id) }
        #expect(try await shown() == [inCloud])  // here too
        #expect(model.alertMessage == nil)
        await library.stop()
    }

    @Test func theUploadFolderStaysWhileItHasTheOnlyCopies() async throws {
        let (model, id) = try await openWithCloudOnlyPhoto()
        model.setUploadFolder(nil)
        #expect(model.uploadFolder?.path == cloudFolder.path && model.alertMessage?.contains("only in Cloudy") == true)
        model.alertMessage = nil
        model.downloadAllOriginals()
        try await wait { isHere && !model.cloudDownloads.isActive(id) }
        model.setUploadFolder(nil)
        #expect(model.uploadFolder == nil && model.alertMessage == nil)
        await model.library?.stop()
    }

    @Test func theDryRunInWords() async throws {
        let model = try await openModel()
        model.setUploadFolder(cloudFolder)
        #expect(model.cloudSavingsText == "Photos leave this Mac only when you choose Keep Only in Cloud.")
        model.setRemovesOld(true)
        #expect(model.cloudSavingsText == "Counting…" && model.keepDays == 30)
        model.cloudSavings = CloudSavings(photos: 8120, bytes: 52_000_000_000)
        #expect(model.cloudSavingsText == "With these rules, \(8120.formatted()) photos (52 GB) could be kept only in Cloudy.")
        await model.refreshCloudSavings()
        #expect(model.cloudSavingsText == "With these rules, no photos could be kept only in Cloudy yet.")
        model.setKeepDays(90)
        model.keepDays = 30
        model.loadKeepDays()
        #expect(model.keepDays == 90)
        await model.library?.stop()
    }
}
