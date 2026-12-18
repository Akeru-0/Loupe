import Foundation
import ImageIO
import LoupeCore
import LoupeIndex
import LoupeTestSupport
import Testing
@testable import LoupeFeatures
@testable import LoupeMedia

/// Links to photos that aren't on this Mac: copied on the server, made from a preview, or downloaded.
@MainActor @Suite struct NextcloudServerCopyTests {
    let dir: URL, library: URL, cloud: URL
    let server = FakeNextcloud()
    let time = FakeTime()
    let nextcloud: Nextcloud
    let context = LinkContext()
    let fm = FileManager.default
    private let day = FakeNextcloud.day

    /// What the test's cloud is asked for.
    @MainActor private final class Cloud {
        var sources: [String: CloudSource] = [:]
        var fetched: [String] = []
        /// What the notice said then.
        var texts: [String] = []
        var error: (any Error)?
    }
    private let originals = Cloud()

    init() throws {
        dir = fm.temporaryDirectory.appendingPathComponent("loupe-servercopy-\(UUID().uuidString)")
        library = dir.appendingPathComponent("library")
        cloud = dir.appendingPathComponent("CloudStorage/Nextcloud-test")
        for url in [library, cloud.appendingPathComponent("Disk/Family")] { try fm.createDirectory(at: url, withIntermediateDirectories: true) }
        nextcloud = Nextcloud(secrets: MemorySecrets(), transport: server, time: time.time, open: { _ in })
        try nextcloud.use(FakeNextcloud.account)
        server.folders = ["Phone", "Disk", "Disk/Family"]
        nextcloud.connectedFolders = { [cloud] in [cloud.appendingPathComponent("Phone")] }
        nextcloud.cloudSources = { [originals] in
            Dictionary(uniqueKeysWithValues: $0.compactMap { url in originals.sources[url.lastPathComponent].map { (url, $0) } })
        }
        nextcloud.fetchOriginal = { [originals, nextcloud, server, library] url in
            let name = url.lastPathComponent
            guard originals.sources[name] != nil else { return }
            originals.fetched.append(name)
            originals.texts.append(nextcloud.progress?.text ?? "")
            if let error = originals.error { throw error }
            try server.files["Phone/" + NextcloudAPI.encoded(name)]!.write(to: library.appendingPathComponent(name))
        }
    }

    // MARK: Helpers

    /// Puts a photo in the phone's folder on the server. Not on this Mac.
    @discardableResult
    private func addOnline(_ name: String, width: Int = 40, gps: Bool = true) throws -> Data {
        let file = dir.appendingPathComponent("made-" + name)
        try TestImages.makeJPEG(at: file, width: width, height: 30, gps: gps)
        let data = try Data(contentsOf: file)
        server.files["Phone/" + NextcloudAPI.encoded(name)] = data
        originals.sources[name] = CloudSource(
            url: cloud.appendingPathComponent("Phone/" + name), size: Int64(data.count), modified: day.addingTimeInterval(0.4))
        return data
    }
    private func share(
        _ names: [String], album: String? = "Trip", kind: String = "public", size: String = "original", rotation: Int? = nil
    ) async throws {
        let files = names.map { name in
            (url: library.appendingPathComponent(name), kind: MediaClassifier.baseKind(forExtension: (name as NSString).pathExtension)!,
             rotation: rotation)
        }
        let menu: ActionMenuEntry?
        if let album {
            menu = nextcloud.menuEntry(forAlbum: album, isEmpty: false, exportingTo: dir.appendingPathComponent("out")) { [library] in
                var photos: [PhotoRecord] = [], versions: [Int64: [VersionRecord]] = [:]
                for (i, file) in files.enumerated() {
                    let id = Int64(i + 1), name = file.url.lastPathComponent
                    var photo = PhotoRecord(id: id, locationId: "l", folderPath: "", stem: name, stemKey: name, addedDate: Date())
                    photo.rotation = rotation
                    photos.append(photo)
                    versions[id] = [VersionRecord(photoId: id, path: name, kind: file.kind, size: 1, modified: Date(), isDisplay: true)]
                }
                return ActionSelection(photos: photos, versions: versions, root: library)
            }
        } else {
            let sender = CloudFolderSender(exporters: [], outputDirectory: dir.appendingPathComponent("out"))
            menu = nextcloud.menuEntry(for: files, folders: [], sender: sender, defaults: InMemoryPreferences())
        }
        let entry = try #require(menu?.children.first { $0.id == "share.nextcloud.\(kind)" }?.children.first { $0.id.hasSuffix(size) })
        do { try await entry.perform?(context) } catch { context.present(error) }
    }
    private func usePrivateFolder(removeLocation: Bool) throws {
        try nextcloud.setPrivateFolder(cloud.appendingPathComponent("Disk/Family"))
        try nextcloud.setRemovesPrivateLocation(removeLocation)
    }
    /// Path and contents of what isn't the phone's.
    private var copies: [String: Data] {
        Dictionary(uniqueKeysWithValues: server.files.filter { !$0.key.hasPrefix("Phone/") }.map { ($0.key.removingPercentEncoding!, $0.value) })
    }
    private var copyNames: [String] { copies.keys.map { ($0 as NSString).lastPathComponent }.sorted() }
    private func copy(_ name: String) throws -> Data { try #require(copies.first { $0.key.hasSuffix("/" + name) }?.value) }
    private func properties(_ name: String) throws -> [CFString: Any] {
        let source = try #require(CGImageSourceCreateWithData(try copy(name) as CFData, nil))
        return CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] ?? [:]
    }
    private func hasGPS(_ name: String) throws -> Bool { try properties(name)[kCGImagePropertyGPSDictionary] != nil }
    /// Nothing but reading and copying was ever asked of the phone's folder, and its files are as they were.
    private func expectSourcesUntouched(_ before: [String: Data], line: Int = #line) {
        let asked = Set(server.calls.filter { $0.url.hasPrefix(FakeNextcloud.root + "/Phone") }.map(\.method))
        #expect(asked.isSubset(of: ["PROPFIND", "COPY"]), "line \(line)")
        #expect(before.allSatisfy { server.files["Phone/" + NextcloudAPI.encoded($0.key)] == $0.value }, "line \(line)")
        #expect(server.calls("COPY").allSatisfy { !$0.headers["Destination"]!.contains("/Phone/") }, "line \(line)")
    }
    private func wait(_ condition: () -> Bool) async throws {
        for _ in 0..<1000 where !condition() { try await Task.sleep(for: .milliseconds(5)) }
        try #require(condition())
    }

    // MARK: Copying on the server

    @Test(arguments: ["public", "password", "private"], [true, false])
    func originalsAreCopiedThere(kind: String, isAlbum: Bool) async throws {
        let before = ["a b#.heic": try addOnline("a b#.heic"), "b.mov": try addOnline("b.mov", width: 41)]
        try usePrivateFolder(removeLocation: true)
        context.passwords = [LinkPassword(password: "x", endDate: nil)]
        try await share(["a b#.heic", "b.mov"], album: isAlbum ? "Trip" : nil, kind: kind)
        #expect(context.presented.isEmpty && context.copied.count == 1)
        #expect(context.confirms.count == 1 && context.buttons.isEmpty)  // today's question: their format keeps it
        #expect(originals.fetched.isEmpty && server.calls("PUT").isEmpty && server.calls("COPY").count == 2)
        #expect(try copy("a b#.heic") == before["a b#.heic"] && copy("b.mov") == before["b.mov"])
        #expect(server.calls("COPY").allSatisfy { $0.headers["Overwrite"] == "F" && $0.headers["Destination"]!.hasPrefix(FakeNextcloud.root + "/") })
        expectSourcesUntouched(before)

        // Recorded as an upload is, so the copies can be deleted, and only they.
        let link = try #require(nextcloud.links.first)
        #expect(link.copy?.files.map(\.name) == ["a b#.heic", "b.mov"])
        #expect(link.copy?.files.allSatisfy { file in server.ids.contains { $0.key.hasSuffix(NextcloudAPI.encoded(file.name)) && $0.value == file.id } } == true)
        try await nextcloud.stopSharingAndDeleteCopy(link, context)
        #expect(copies.isEmpty && nextcloud.links.isEmpty && context.presented.isEmpty)
        expectSourcesUntouched(before)
    }

    @Test func videosAreCopiedInEverySize() async throws {
        try addOnline("b.mov")
        for size in ["small", "hq"] {
            let before = server.calls("COPY").count
            try await share(["b.mov"], size: size)
            #expect(server.calls("COPY").count == before + 1 && originals.fetched.isEmpty)
        }
    }

    @Test func aTakenNameGetsTheNextNumber() async throws {
        let before = try addOnline("a.heic")
        server.folders.insert("Loupe%20Shares")
        server.files["Loupe%20Shares/a.heic"] = Data("other".utf8)
        try await share(["a.heic"], album: nil)
        #expect(copyNames == ["a (2).heic", "a.heic"])
        #expect(try copy("a.heic") == Data("other".utf8) && copy("a (2).heic") == before && originals.fetched.isEmpty)
    }

    @Test func theNoticeSaysWhatHappens() async throws {
        try addOnline("a.heic")
        try addOnline("b.heic", width: 41)
        try TestImages.makeJPEG(at: library.appendingPathComponent("c.jpg"), width: 42, height: 30, gps: true)
        server.hangs = { $0.method == "COPY" && $0.url.hasSuffix("b.heic") }
        let running = Task { try await share(["a.heic", "b.heic", "c.jpg"]) }
        try await wait { server.calls("COPY").count == 2 }
        #expect(nextcloud.progress == LinkProgress(text: "Copying 2 of 3 in Nextcloud…"))
        nextcloud.cancelLink()
        try await running.value
        // In the middle: the copies go, the originals stay.
        #expect(context.notices.last == "Cancelled. Nothing was left in Nextcloud.")
        #expect(copies.isEmpty && server.folders == ["Phone", "Disk", "Disk/Family", "Loupe%20Shares"] && server.files.count == 2)
        #expect(context.copied.isEmpty && nextcloud.links.isEmpty)

        server.hangs = nil
        try await share(["a.heic", "b.heic", "c.jpg"])
        #expect(copyNames == ["a.heic", "b.heic", "c.jpg"] && server.calls("PUT").count == 1 && originals.fetched.isEmpty)
        #expect(try !hasGPS("c.jpg"))
    }

    // MARK: The location

    @Test func removingTheLocationDownloads() async throws {
        let before = ["a.jpg": try addOnline("a.jpg")]
        context.choices = [0]
        try await share(["a.jpg"], album: nil)
        #expect(context.buttons == [["Remove Location", "Keep Location"]])
        #expect(context.confirms == ["""
            Remove the location from a.jpg? 1 original isn't on this Mac. To remove the location, Loupe downloads it first. With \
            the location, Nextcloud copies it, which is faster, but anyone with the link can see where it was taken, if the \
            camera saved it.
            """])
        #expect(originals.fetched == ["a.jpg"] && originals.texts == ["Downloading a.jpg…"] && server.calls("COPY").isEmpty)
        #expect(try !hasGPS("a.jpg") && context.copied.count == 1)
        expectSourcesUntouched(before)
    }

    /// One question for all; what is on this Mac never keeps its location.
    @Test func keepingTheLocationCopies() async throws {
        let before = ["a.jpg": try addOnline("a.jpg"), "v.mov": try addOnline("v.mov", width: 41)]
        try TestImages.makeJPEG(at: library.appendingPathComponent("here.jpg"), width: 42, height: 30, gps: true)
        context.choices = [1]
        try await share(["a.jpg", "v.mov", "here.jpg"])
        #expect(context.confirms.count == 1 && context.buttons.count == 1 && context.confirms[0].hasPrefix("Share 3 photos from Trip?"))
        #expect(context.confirms[0].contains("1 of them keeps its location") && context.confirms[0].contains("1 original isn't on this Mac"))
        #expect(originals.fetched.isEmpty && server.calls("COPY").count == 2 && server.calls("PUT").count == 1)
        #expect(try copy("a.jpg") == before["a.jpg"] && hasGPS("a.jpg") && !hasGPS("here.jpg"))
        expectSourcesUntouched(before)
    }

    @Test func cancellingTheQuestionDoesNothing() async throws {
        try addOnline("a.jpg")
        context.choices = [nil]
        try await share(["a.jpg"])
        #expect(copies.isEmpty && originals.fetched.isEmpty && context.copied.isEmpty && context.presented.isEmpty)
        #expect(server.calls("COPY").isEmpty && server.calls("MKCOL").isEmpty)
    }

    @Test func aPrivateFolderThatKeepsLocationsDoesntAsk() async throws {
        let before = try addOnline("a.jpg")
        try usePrivateFolder(removeLocation: false)
        try await share(["a.jpg"], album: nil, kind: "private")
        #expect(context.confirms.isEmpty && originals.fetched.isEmpty)
        #expect(try copy("a.jpg") == before)
        try usePrivateFolder(removeLocation: true)
        context.choices = [0]
        try await share(["a.jpg"], album: "Trip", kind: "private")
        #expect(context.confirms.count == 1 && context.confirms[0].contains("everyone who can open the folder") && originals.fetched == ["a.jpg"])
    }

    @Test func aRotationIsStillApplied() async throws {
        try addOnline("a.jpg")
        try usePrivateFolder(removeLocation: false)
        try await share(["a.jpg"], album: nil, kind: "private", rotation: 6)
        #expect(server.calls("COPY").isEmpty && originals.fetched == ["a.jpg"])
        #expect(try properties("a.jpg")[kCGImagePropertyOrientation] as? Int == 6)
        // HEIC is sent without it today, and the menu says so.
        try addOnline("b.heic")
        try await share(["b.heic"], album: nil, kind: "private", rotation: 6)
        #expect(server.calls("COPY").count == 1 && originals.fetched == ["a.jpg"])
    }

    // MARK: When the server doesn't copy

    @Test(arguments: [403, 404, 405, 409, 500, 501, 503])
    func aRefusalDownloads(status: Int) async throws {
        let before = ["a.jpg": try addOnline("a.jpg"), "b.heic": try addOnline("b.heic", width: 41)]
        server.answer = { $0.method == "COPY" ? (status, [:], "") : nil }
        context.choices = [1]
        try await share(["a.jpg", "b.heic"])
        #expect(originals.fetched == ["a.jpg", "b.heic"] && copyNames == ["a.jpg", "b.heic"] && context.copied.count == 1)
        #expect(originals.texts[0] == "Nextcloud can't copy 1 of 2, so downloading it…")
        #expect(try copy("a.jpg") == before["a.jpg"])  // as chosen
        #expect(context.presented.isEmpty && !context.logs.joined().contains("Phone"))
        expectSourcesUntouched(before)
    }

    @Test func anotherFileIsNotCopied() async throws {
        let data = try addOnline("a.heic")
        for (size, modified) in [(Int64(data.count) + 1, day), (Int64(data.count), day.addingTimeInterval(1)), (Int64(data.count), day.addingTimeInterval(-60))] {
            originals.fetched = []
            originals.sources["a.heic"]?.size = size
            originals.sources["a.heic"]?.modified = modified
            try await share(["a.heic"])
            #expect(server.calls("COPY").isEmpty && originals.fetched == ["a.heic"] && server.calls("PUT").count > 0)
        }
        #expect(context.copied.count == 3)
    }

    @Test func anotherCloudIsNotAsked() async throws {
        try addOnline("a.heic")
        originals.sources["a.heic"]?.url = dir.appendingPathComponent("CloudStorage/OtherDrive-test/Phone/a.heic")
        try await share(["a.heic"])
        #expect(originals.fetched == ["a.heic"] && server.calls("COPY").isEmpty && server.calls("PROPFIND", "/Phone").isEmpty)
    }

    /// The server copied it, but the answer got lost.
    @Test func aLostAnswerIsNotRepeated() async throws {
        let data = try addOnline("a.heic")
        server.answer = { [server] call in
            guard call.method == "COPY" else { return nil }
            server.files[String(call.headers["Destination"]!.dropFirst(FakeNextcloud.root.count + 1))] = data
            throw URLError(.networkConnectionLost)
        }
        try await share(["a.heic"])
        #expect(server.calls("COPY").count == 1 && originals.fetched.isEmpty && copyNames == ["a.heic"] && context.copied.count == 1)
    }

    /// The server says it failed three times, but finishes the copy while the original is downloaded.
    @Test func aCopyThatArrivesLateIsNotUploadedAgain() async throws {
        let data = try addOnline("a.heic")
        let fetch = nextcloud.fetchOriginal
        server.answer = { $0.method == "COPY" ? (504, [:], "") : nil }
        nextcloud.fetchOriginal = { [server] in
            server.files[String(server.calls("COPY")[0].headers["Destination"]!.dropFirst(FakeNextcloud.root.count + 1))] = data
            try await fetch($0)
        }
        try await share(["a.heic"])
        #expect(server.calls("COPY").count == 3 && server.calls("PUT").isEmpty && copyNames == ["a.heic"])
        #expect(nextcloud.links.first?.copy?.files.map(\.name) == ["a.heic"])
    }

    @Test func aWrongCopyIsNotShared() async throws {
        try addOnline("a.heic")
        server.answer = { [server] call in
            if call.method == "COPY" { server.files["Phone/a.heic"] = Data("changed".utf8) }
            return nil
        }
        try await share(["a.heic"])
        #expect(context.copied.isEmpty && nextcloud.links.isEmpty && context.presented.count == 1 && context.presented[0].contains("changed"))
        #expect(copies.isEmpty && server.files["Phone/a.heic"] != nil)
    }

    @Test func aFullServerEndsIt() async throws {
        try addOnline("a.heic")
        server.answer = { $0.method == "COPY" ? (507, [:], "") : nil }
        try await share(["a.heic"])
        #expect(originals.fetched.isEmpty && context.presented.count == 1 && context.presented[0].contains("full"))
    }

    @Test func withoutTheCloudTheRestIsNotDownloaded() async throws {
        let names = (1...6).map { "\($0).jpg" }
        for name in names { try addOnline(name) }
        struct Offline: Error {}
        originals.error = Offline()
        context.choices = [0]
        try await share(names)
        #expect(originals.fetched.count == 3 && context.presented.count == 1 && context.copied.isEmpty && copies.isEmpty)
    }

    // MARK: Smaller pictures

    private func addPreview(_ name: String, width: Int, height: Int, pixels: Int?) throws {
        let file = dir.appendingPathComponent(UUID().uuidString + ".jpg"), preview = dir.appendingPathComponent(UUID().uuidString + ".heic")
        try TestImages.makeJPEG(at: file, width: width, height: height, gps: true)
        let source = try #require(CGImageSourceCreateWithURL(file as CFURL, nil))
        try CloudPreview.write(try #require(ImageLoader.image(from: source, maxPixelSize: 5000, rotation: nil)), to: preview)
        originals.sources[name]?.preview = preview
        originals.sources[name]?.pixels = pixels
    }

    @Test(arguments: [
        // size, the preview's long side, the original's, and whether that is enough
        ("small", 2560, 6000, true), ("small", 2560, nil, true), ("small", 2048, 6000, true), ("small", 1200, 1200, true),
        ("small", 1200, 6000, false), ("small", 1200, nil, false),
        ("hq", 2560, 6000, false), ("hq", 2560, nil, false), ("hq", 2000, 2000, true), ("original", 2000, 2000, false),
    ] as [(String, Int, Int?, Bool)])
    func previewsAreUsedIfLargeEnough(size: String, width: Int, pixels: Int?, isEnough: Bool) async throws {
        try addOnline("a.jpg", width: 80)
        try addPreview("a.jpg", width: width, height: width / 2, pixels: pixels)
        context.choices = [0]
        try await share(["a.jpg"], album: nil, size: size, rotation: 6)
        #expect(originals.fetched == (isEnough ? [] : ["a.jpg"]) && context.presented.isEmpty && copyNames == ["a.jpg"])
        #expect(try !hasGPS("a.jpg"))
        guard isEnough else { return }
        #expect(context.confirms.isEmpty && server.calls("COPY").isEmpty)
        let made = try properties("a.jpg"), long = min(width, size == "small" ? 2048 : .max)
        #expect(made[kCGImagePropertyPixelWidth] as? Int == long / 2 && made[kCGImagePropertyPixelHeight] as? Int == long)  // turned
    }

    @Test func aDamagedPreviewIsNotUsed() async throws {
        try addOnline("a.jpg")
        try addPreview("a.jpg", width: 2048, height: 100, pixels: nil)
        try Data("no picture".utf8).write(to: originals.sources["a.jpg"]!.preview!)
        try await share(["a.jpg"], size: "small")
        #expect(originals.fetched == ["a.jpg"] && copyNames == ["a.jpg"])
    }
}
