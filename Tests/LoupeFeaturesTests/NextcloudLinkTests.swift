import Foundation
import ImageIO
import LoupeCore
import LoupeTestSupport
import Testing
import UniformTypeIdentifiers
@testable import LoupeFeatures

/// Preferences that can be searched for anything that doesn't belong there.
private final class ReadablePreferences: PreferenceStore, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: Any] = [:]
    var dump: String { lock.withLock { "\(values)" } }
    func string(forKey key: String) -> String? { lock.withLock { values[key] as? String } }
    func bool(forKey key: String) -> Bool? { lock.withLock { values[key] as? Bool } }
    func set(_ value: String?, forKey key: String) { lock.withLock { values[key] = value } }
    func set(_ value: Bool, forKey key: String) { lock.withLock { values[key] = value } }
}

@MainActor @Suite struct NextcloudLinkTests {
    let dir: URL, library: URL, synced: URL
    let server = FakeNextcloud()
    let secrets = MemorySecrets()
    let time = FakeTime()
    let nextcloud: Nextcloud
    let context = LinkContext()
    private let preferences = ReadablePreferences()
    let fm = FileManager.default
    let shares = "Loupe%20Shares"

    init() throws {
        dir = fm.temporaryDirectory.appendingPathComponent("loupe-nextcloud-\(UUID().uuidString)")
        library = dir.appendingPathComponent("library")
        synced = dir.appendingPathComponent("CloudStorage/Nextcloud-test/Fotky z léta")
        for url in [library, synced] { try fm.createDirectory(at: url, withIntermediateDirectories: true) }
        nextcloud = Nextcloud(secrets: secrets, transport: server, time: time.time, open: { _ in })
        try nextcloud.use(FakeNextcloud.account)
    }

    // MARK: Helpers

    /// A picture that says where it was taken, as GPS and as text.
    private func picture(
        _ name: String, type: UTType = .jpeg, gps: Bool = true, city: String? = nil, width: Int = 64, height: Int = 48
    ) throws {
        let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        var properties: [CFString: Any] = [:]
        if gps {
            properties[kCGImagePropertyGPSDictionary] = [
                kCGImagePropertyGPSLatitude: 64.1466, kCGImagePropertyGPSLatitudeRef: "N",
                kCGImagePropertyGPSLongitude: 21.9426, kCGImagePropertyGPSLongitudeRef: "W",
            ] as [CFString: Any]
        }
        if let city { properties[kCGImagePropertyIPTCDictionary] = [kCGImagePropertyIPTCCity: city] }
        let destination = try #require(CGImageDestinationCreateWithURL(
            library.appendingPathComponent(name) as CFURL, type.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, context.makeImage()!, properties as CFDictionary)
        try #require(CGImageDestinationFinalize(destination))
    }
    private func entries(_ names: [String]) throws -> [ActionMenuEntry] {
        var photos: [PhotoRecord] = [], versions: [Int64: [VersionRecord]] = [:]
        for (i, name) in names.enumerated() {
            let id = Int64(i + 1)
            let kind = try #require(MediaClassifier.baseKind(forExtension: (name as NSString).pathExtension))
            photos.append(PhotoRecord(id: id, locationId: "l", folderPath: "", stem: name, stemKey: name, addedDate: Date()))
            versions[id] = [VersionRecord(photoId: id, path: name, kind: kind, size: 1, modified: Date(), isDisplay: true)]
        }
        let action = ShareAction(
            exporters: [OriginalExporter(), JPEGExporter.highQuality, JPEGExporter.small],
            outputDirectory: dir.appendingPathComponent("out"), defaults: preferences, nextcloud: nextcloud)
        let share = try #require(action.entries(for: ActionSelection(photos: photos, versions: versions, root: library)).first)
        return share.children.first { $0.id == "share.nextcloud" }?.children ?? []
    }
    /// Runs a menu item as the app does: what it throws is presented.
    private func run(_ id: String, _ names: [String], size: CloudFolder.Size = .original) async throws {
        var entry = try #require(try entries(names).first { $0.id == "share.nextcloud.\(id)" })
        if !entry.children.isEmpty { entry = try #require(entry.children.first { $0.id.hasSuffix(".\(size.rawValue)") }) }
        do { try await entry.perform?(context) } catch { context.present(error) }
    }
    private func hasGPS(_ data: Data) -> Bool {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return true }
        return (CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])?[kCGImagePropertyGPSDictionary] != nil
    }
    private var form: [String: String] {
        let body = server.calls("POST", "/api/v1/shares").last?.body ?? ""
        return Dictionary(uniqueKeysWithValues: body.split(separator: "&").map { pair in
            let parts = pair.split(separator: "=", maxSplits: 1).map { String($0).removingPercentEncoding! }
            return (parts[0], parts.count > 1 ? parts[1] : "")
        })
    }

    // MARK: Menu

    @Test func theMenuFollowsTheConnectionAndTheServersRules() async throws {
        func titles() throws -> [String] { try entries(["a.jpg"]).map(\.title) }
        #expect(try titles() == ["Public Link", "Link with Password"])
        CloudFolders.add(dir.appendingPathComponent("elsewhere"), in: preferences)
        #expect(try titles() == ["Public Link", "Link with Password"])
        CloudFolders.add(synced, in: preferences)
        #expect(try titles() == ["Public Link", "Link with Password", "Private Link"])
        CloudFolders.add(synced.deletingLastPathComponent(), in: preferences)
        #expect(try entries(["a.jpg"]).last?.children.map(\.title) == ["Nextcloud ▸ Fotky z léta", "Nextcloud"])

        server.publicLinks = #"{"enabled":true,"password":{"enforced":true}}"#
        await nextcloud.refreshRules()
        #expect(try titles() == ["Link with Password", "Private Link"])
        server.publicLinks = #"{"enabled":false}"#
        await nextcloud.refreshRules()
        #expect(try titles() == ["Private Link"])
        await nextcloud.disconnect()
        #expect(try titles() == [])
    }

    @Test func linksOfferSizes() throws {
        func titles(_ name: String) throws -> [[String]] { try entries([name]).map { $0.children.map(\.title) } }
        #expect(try titles("a.jpg") == [["Original", "High Quality", "Small"], ["Original…", "High Quality…", "Small…"]])
        #expect(try titles("a.heic").first?.first == "Original (location kept)")
    }

    // MARK: Public links

    @Test(arguments: ["public", "password"])
    func theSizeReachesTheExporter(id: String) async throws {
        try picture("a.jpg", width: 3000, height: 1500)
        for (size, width) in [(CloudFolder.Size.original, 3000), (.hq, 3000), (.small, 2048)] {
            server.files = [:]
            context.passwords = [LinkPassword(password: "x", endDate: nil)]
            try await run(id, ["a.jpg"], size: size)
            let data = try #require(server.files["\(shares)/a.jpg"])
            let source = try #require(CGImageSourceCreateWithData(data as CFData, nil))
            let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
            #expect(properties?[kCGImagePropertyPixelWidth] as? Int == width)
            #expect(!hasGPS(data))
        }
        #expect(context.confirms.isEmpty && context.presented.isEmpty)
    }

    /// Never converted, and never published with its location without asking.
    @Test func aHEICOriginalIsSharedOnlyAfterAWarning() async throws {
        try picture("a.heic", type: .heic)
        try picture("b.jpg")
        context.confirmAnswer = false
        try await run("public", ["b.jpg", "a.heic"])
        #expect(context.confirms.count == 1 && context.confirms[0].contains("a.heic") && context.confirms[0].contains("location"))
        #expect(server.files.isEmpty && server.calls("PUT").isEmpty && context.copied.isEmpty && context.presented.isEmpty)
        context.confirmAnswer = true
        try await run("public", ["a.heic"])
        #expect(try server.files["\(shares)/a.heic"] == Data(contentsOf: library.appendingPathComponent("a.heic")))
        #expect(context.copied.count == 1)
        for size in [CloudFolder.Size.hq, .small] { try await run("public", ["a.heic"], size: size) }
        #expect(context.confirms.count == 2 && context.copied.count == 3)  // these remove it: nothing to ask
    }

    @Test func aPhotoGetsAReadOnlyLinkWithoutItsLocation() async throws {
        try picture("a.jpg")
        try await run("public", ["a.jpg"])
        #expect(context.presented.isEmpty && context.copied == [FakeNextcloud.shareURL])
        #expect(Array(server.files.keys) == ["\(shares)/a.jpg"])
        #expect(!hasGPS(try #require(server.files["\(shares)/a.jpg"])))
        #expect(form == ["path": "/Loupe Shares/a.jpg", "shareType": "3", "permissions": "1"])
        let put = try #require(server.calls("PUT").first)
        #expect(put.fromFile && put.headers["If-None-Match"] == "*")
        #expect(put.headers["Authorization"] == "Basic " + Data("login@example.com:app-key-secret".utf8).base64EncodedString())
        #expect(server.calls.allSatisfy { $0.headers["User-Agent"] == "Loupe" })
        #expect(nextcloud.links.map(\.name) == ["a.jpg"] && nextcloud.links.first?.hasPassword == false)
        // The original still has its location, and no copy is left on the Mac.
        #expect(hasGPS(try Data(contentsOf: library.appendingPathComponent("a.jpg"))))
        #expect(try fm.contentsOfDirectory(atPath: dir.appendingPathComponent("out").path).isEmpty)
    }

    @Test func heicBecomesAJPEGWithoutLocation() async throws {
        try picture("a.heic", type: .heic)
        #expect(hasGPS(try Data(contentsOf: library.appendingPathComponent("a.heic"))))
        try await run("public", ["a.heic"], size: .hq)
        let data = try #require(server.files["\(shares)/a.jpg"])
        #expect(!hasGPS(data) && data.starts(with: [0xFF, 0xD8]))
    }

    /// LightCraft writes the city as text; dropping GPS alone would leave it.
    @Test func aPlaceNameIsRemovedToo() async throws {
        try picture("a.jpg", gps: false, city: "Reykjavik")
        #expect(try Data(contentsOf: library.appendingPathComponent("a.jpg")).range(of: Data("Reykjavik".utf8)) != nil)
        try await run("public", ["a.jpg"])
        #expect(try #require(server.files["\(shares)/a.jpg"]).range(of: Data("Reykjavik".utf8)) == nil)
    }

    @Test func pathsAreEncoded() async throws {
        let name = "Žluťoučký kůň #1 100%? a+b&c.jpg"
        try picture(name)
        try await run("public", [name])
        #expect(context.presented.isEmpty)
        let encoded = "%C5%BDlu%C5%A5ou%C4%8Dk%C3%BD%20k%C5%AF%C5%88%20%231%20100%25%3F%20a%2Bb%26c.jpg"
        #expect(Array(server.files.keys) == ["\(shares)/\(encoded)"])
        #expect(form["path"] == "/Loupe Shares/" + name.precomposedStringWithCanonicalMapping)
    }

    @Test func nothingOnTheServerIsReplaced() async throws {
        try picture("a.jpg")
        server.folders = [shares]
        server.files = ["\(shares)/a.jpg": Data("someone's".utf8)]
        try await run("public", ["a.jpg"])
        #expect(server.files["\(shares)/a.jpg"] == Data("someone's".utf8))
        #expect(server.files["\(shares)/a%20%282%29.jpg"] != nil)
        #expect(form["path"] == "/Loupe Shares/a (2).jpg")
    }

    @Test func severalPhotosShareOneNewFolder() async throws {
        try picture("a.jpg")
        try picture("b.jpg")
        try await run("public", ["a.jpg", "b.jpg"])
        try await run("public", ["a.jpg", "b.jpg"])
        #expect(context.copied.count == 2 && server.calls("POST", "/api/v1/shares").count == 2)
        let folders = server.folders.subtracting([shares]).sorted()
        #expect(folders.count == 2 && folders.contains { $0.hasSuffix("%20%282%29") })
        #expect(Set(server.files.keys) == Set(folders.flatMap { ["\($0)/a.jpg", "\($0)/b.jpg"] }))
        #expect(form["path"] == "/" + (try #require(folders.first { $0.hasSuffix("%29") }?.removingPercentEncoding)))
    }

    @Test func aFailureMeansNoLinkUnlessTheRestIsWanted() async throws {
        try picture("a.jpg")
        try Data("junk".utf8).write(to: library.appendingPathComponent("junk.heic"))
        context.confirmAnswer = false
        try await run("public", ["a.jpg", "junk.heic"], size: .hq)
        #expect(context.copied.isEmpty && server.shares.isEmpty && nextcloud.links.isEmpty && context.presented.isEmpty)
        #expect(context.confirms.count == 1 && context.confirms[0].contains("junk.heic"))
        #expect(context.confirms[0].hasPrefix("1 of 2 photos couldn't be uploaded. Share the rest?"))
        #expect(context.notices.last == "Cancelled. Nothing was left in Nextcloud." && server.files.isEmpty && server.folders.count == 1)

        // A full server ends it, and so does nothing arriving whole.
        try picture("b.jpg")
        server.answer = { $0.method == "PUT" && $0.url.hasSuffix("b.jpg") ? (507, [:], "") : nil }
        try await run("public", ["a.jpg", "b.jpg"])
        #expect(context.presented.last?.contains("b.jpg") == true && context.presented.last?.contains("full") == true)
        server.answer = { $0.method == "PROPFIND" ? (207, [:], FakeNextcloud.properties(id: "1", size: 3)) : nil }
        try await run("public", ["a.jpg"])
        #expect(context.presented.last?.contains("a.jpg") == true)
        #expect(context.presented.count == 2 && context.confirms.count == 1 && context.copied.isEmpty && server.calls("POST", "/api/v1/shares").isEmpty)
    }

    @Test func anErrorInsideHTTP200IsAnError() async throws {
        try picture("a.jpg")
        server.answer = { $0.method == "POST" ? FakeNextcloud.ocs("[]", code: 403, message: "Not here, please") : nil }
        try await run("public", ["a.jpg"])
        #expect(context.copied.isEmpty && nextcloud.links.isEmpty)
        let message = try #require(context.presented.first)
        #expect(message.contains("Not here, please") && !message.contains("Loupe Shares") && server.files.isEmpty)
    }

    @Test func aRevokedKeyAsksToConnectAgain() async throws {
        try picture("a.jpg")
        server.answer = { _ in (401, [:], "") }
        try await run("public", ["a.jpg"])
        #expect(context.presented.first?.contains("Connect Nextcloud again in Settings") == true)
    }

    @Test func aRedirectedUploadGoesNowhere() async throws {
        try picture("a.jpg")
        server.answer = { $0.method == "PUT" ? (307, ["Location": "https://evil.example.net/x"], "") : nil }
        try await run("public", ["a.jpg"])
        #expect(context.copied.isEmpty && context.presented.count == 1)
        #expect(server.calls.allSatisfy { $0.url.hasPrefix("https://cloud.example.com/") })
    }

    @Test func videosAreSharedOnlyAfterAWarning() async throws {
        try Data("movie".utf8).write(to: library.appendingPathComponent("clip.mov"))
        context.confirmAnswer = false
        try await run("public", ["clip.mov"])
        #expect(context.confirms.first?.contains("location") == true)
        #expect(server.files.isEmpty && context.copied.isEmpty && context.presented.isEmpty)
        context.confirmAnswer = true
        try await run("public", ["clip.mov"])
        #expect(server.files["\(shares)/clip.mov"] == Data("movie".utf8) && context.copied.count == 1)
    }

    // MARK: The server's rules and passwords

    @Test func rulesAreCheckedBeforeAnythingIsUploaded() async throws {
        try picture("a.jpg")
        // Changed on the server since Loupe last looked: the menu still offers it.
        server.publicLinks = #"{"enabled":true,"password":{"enforced":true}}"#
        try await run("public", ["a.jpg"])
        #expect(context.presented.last?.contains("password") == true)
        try nextcloud.use(FakeNextcloud.account)  // forgets the rules
        server.publicLinks = #"{"enabled":false}"#
        for id in ["public", "password"] {
            try nextcloud.use(FakeNextcloud.account)
            try await run(id, ["a.jpg"])
            #expect(context.presented.last?.contains("turned off") == true)
        }
        #expect(server.files.isEmpty && context.asked.isEmpty && context.presented.count == 3)
    }

    @Test func passwordAndEndDateAreSent() async throws {
        try picture("a.jpg")
        let day = try #require(Calendar(identifier: .gregorian).date(from: DateComponents(year: 2027, month: 3, day: 9)))
        context.passwords = [LinkPassword(password: "p&w=1 +ž", endDate: day)]
        server.publicLinks = #"{"enabled":true,"password":{"enforced":true},"expire_date":{"enabled":true,"days":"7","enforced":true}}"#
        try await run("password", ["a.jpg"])
        #expect(context.asked.first?.maxDays == 7)
        #expect(form["password"] == "p&w=1 +ž" && form["expireDate"] == "2027-03-09")
        #expect(nextcloud.links.first?.hasPassword == true && context.copied.count == 1)
    }

    @Test func anEndDateOnlySuggestedByTheServerIsNotRequired() async throws {
        server.publicLinks = #"{"enabled":true,"password":{"enforced":false},"expire_date":{"enabled":true,"days":7,"enforced":false}}"#
        await nextcloud.refreshRules()
        #expect(nextcloud.rules == LinkRules(publicLinks: true, passwordRequired: false, maxDays: nil))
    }

    @Test func noPasswordNoLink() async throws {
        try picture("a.jpg")
        try await run("password", ["a.jpg"])  // cancelled
        #expect(context.presented.isEmpty)
        context.passwords = [LinkPassword(password: "", endDate: nil)]
        try await run("password", ["a.jpg"])
        #expect(context.copied.isEmpty && server.files.isEmpty && server.shares.isEmpty)
    }

    @Test func aRefusedPasswordIsAskedForAgainWithTheServersReason() async throws {
        try picture("a.jpg")
        context.passwords = [LinkPassword(password: "weak", endDate: nil), LinkPassword(password: "Str0ng-one", endDate: nil)]
        server.answer = {
            $0.method == "POST" && $0.body.contains("password=weak")
                ? FakeNextcloud.ocs("[]", code: 400, message: "Password needs to be at least 10 characters long", http: 400) : nil
        }
        try await run("password", ["a.jpg"])
        #expect(context.asked.map(\.problem) == [nil, "Password needs to be at least 10 characters long"])
        #expect(context.copied.count == 1 && context.presented.isEmpty && server.calls("PUT").count == 1)
    }

    // MARK: Private links

    /// What the Nextcloud app would do: the file appears on the server after `seconds`.
    private func sync(_ name: String, size: Int? = nil, after seconds: Double) throws {
        time.onSleep = { [server, synced] now in
            guard now >= seconds, let data = try? Data(contentsOf: synced.appendingPathComponent(name)) else { return }
            server.files["Fotky%20z%20l%C3%A9ta/\(name)"] = size.map { Data(count: $0) } ?? data
        }
    }

    @Test func aPrivateLinkWaitsForTheFile() async throws {
        CloudFolders.add(synced, in: preferences)
        try picture("a.jpg")
        try sync("a.jpg", after: 30)
        try await run("private", ["a.jpg"])
        #expect(context.presented.isEmpty && context.copied == ["https://cloud.example.com/index.php/f/42"])
        #expect((30...40).contains(time.slept))
        #expect(server.calls("PROPFIND").allSatisfy { $0.headers["Depth"] == "0" })
        #expect(server.calls("PUT").isEmpty && server.calls("POST").isEmpty && nextcloud.links.isEmpty)

        // Already there: the same file again, at once.
        try await run("private", ["a.jpg"])
        #expect(context.copied.count == 2 && time.slept < 40)
        #expect(try fm.contentsOfDirectory(atPath: synced.path) == ["a.jpg"])
    }

    @Test func aFileOfAnotherSizeIsNotLinked() async throws {
        CloudFolders.add(synced, in: preferences)
        try picture("a.jpg")
        try sync("a.jpg", size: 3, after: 0)
        try await run("private", ["a.jpg"])
        #expect(context.copied.isEmpty && (120...130).contains(time.slept))
        let message = try #require(context.presented.first)
        #expect(message.contains("a.jpg") && message.contains("2 minutes"))
    }

    @Test func severalPrivateLinksAreLines() async throws {
        CloudFolders.add(synced, in: preferences)
        try picture("a.jpg")
        try picture("b.jpg", gps: false)
        time.onSleep = { [server, synced] _ in
            for name in ["a.jpg", "b.jpg"] {
                server.files["Fotky%20z%20l%C3%A9ta/\(name)"] = try? Data(contentsOf: synced.appendingPathComponent(name))
            }
        }
        try await run("private", ["a.jpg", "b.jpg"])
        #expect(context.copied.first?.components(separatedBy: "\n").count == 2)

        // One can't be exported: no links at all.
        try Data("junk".utf8).write(to: library.appendingPathComponent("junk.jpg"))
        try await run("private", ["a.jpg", "junk.jpg"])
        #expect(context.copied.count == 1 && context.presented.last?.contains("junk.jpg") == true)
    }

    // MARK: Stop Sharing

    private func shared() async throws -> NextcloudLink {
        try picture("a.jpg")
        try await run("public", ["a.jpg"])
        return try #require(nextcloud.links.first)
    }

    @Test func stopSharingDeletesTheShareOnly() async throws {
        let link = try await shared()
        try await nextcloud.stopSharing(link)
        #expect(server.shares.isEmpty && nextcloud.links.isEmpty && server.files.count == 1)
        #expect(server.calls("DELETE").map(\.url) == ["https://cloud.example.com/ocs/v2.php/apps/files_sharing/api/v1/shares/7"])
    }

    private func sharedLinks() throws -> [ActionMenuEntry] {
        try entries(["a.jpg"]).first { $0.id == "share.nextcloud.links" }?.children ?? []
    }

    @Test func theMenuListsTheNewestLinks() async throws {
        #expect(try sharedLinks().isEmpty)
        for n in 1...16 {
            try nextcloud.add(NextcloudLink(
                id: "\(n)", name: "\(n).jpg", url: "https://cloud.example.com/s/T\(n)", hasPassword: n == 16, created: Date(),
                owner: Nextcloud.owner(FakeNextcloud.account)))
        }
        let items = try sharedLinks()
        #expect(items.map(\.title) == (2...16).reversed().map { "\($0).jpg" } + ["All Links…"])
        #expect(items[0].systemImage == "lock" && items[1].systemImage == nil)
        #expect(items[0].children.map(\.title) == ["Copy Link", "Stop Sharing"])  // made before copies were recorded
        try await items[0].children[0].perform?(context)
        #expect(context.copied == ["https://cloud.example.com/s/T16"] && context.logs.isEmpty)
        try await items[15].perform?(context)
        #expect(context.settingsShown == 1)
        // Links made before they were turned off can still be removed.
        server.publicLinks = #"{"enabled":false}"#
        await nextcloud.refreshRules()
        #expect(try entries(["a.jpg"]).map(\.title) == ["Shared Links"])
    }

    @Test func stopSharingFromTheMenu() async throws {
        let link = try await shared()
        let stop = try #require(try sharedLinks().first?.children.first { $0.title == "Stop Sharing" })
        server.answer = { _ in (503, [:], "") }
        do { try await stop.perform?(context) } catch { context.present(error) }
        #expect(context.presented.count == 1 && context.presented[0].contains("a.jpg is still shared"))
        #expect(nextcloud.links == [link] && context.notices.last != "Link removed")

        server.answer = nil
        try await stop.perform?(context)
        #expect(server.shares.isEmpty && nextcloud.links.isEmpty && context.notices.last == "Link removed")
        #expect(try sharedLinks().isEmpty && context.logs.last == "Stopped sharing a.jpg")
        #expect(!(context.logs + context.presented + context.notices).joined().contains("LINKTOKEN"))
    }

    @Test func aKeychainFailureAfterStoppingDoesNotSayItIsStillShared() async throws {
        let link = try await shared()
        secrets.error = SecretStoreError(status: -1)
        let error = await #expect(throws: (any Error).self) { try await nextcloud.stopSharing(link) }
        #expect(server.shares.isEmpty && nextcloud.links.isEmpty && error?.localizedDescription.contains("still shared") == false)
    }

    @Test func aShareAlreadyGoneLeavesTheList() async throws {
        let link = try await shared()
        server.shares = []
        try await nextcloud.stopSharing(link)
        #expect(nextcloud.links.isEmpty)
    }

    @Test func aFailureKeepsTheLinkListed() async throws {
        let link = try await shared()
        let failures: [@Sendable (FakeNextcloud.Call) throws -> FakeNextcloud.Reply?] = [
            { _ in throw URLError(.notConnectedToInternet) },
            { _ in (503, [:], "") },
            { _ in (404, [:], "<html>not a Nextcloud</html>") },
            { _ in FakeNextcloud.ocs("[]", code: 403, message: "No") },
            // Nextcloud also says 404 when the file is locked; the share is still there.
            { $0.method == "DELETE" ? FakeNextcloud.ocs("[]", code: 404, message: "Could not delete share", http: 404) : nil },
        ]
        for failure in failures {
            server.answer = failure
            await #expect(throws: (any Error).self) { try await nextcloud.stopSharing(link) }
            #expect(nextcloud.links == [link])
        }
    }

    @Test func linksComeBackWithTheSameAccountOnly() async throws {
        let link = try await shared()
        await nextcloud.disconnect()
        #expect(nextcloud.links.isEmpty)
        var other = FakeNextcloud.account
        other.userID = "someone else"
        try nextcloud.use(other)
        #expect(nextcloud.links.isEmpty)
        try nextcloud.use(FakeNextcloud.account)
        #expect(nextcloud.links == [link])
    }

    // MARK: Secrets

    @Test func secretsStayOutOfLogsAndPreferences() async throws {
        CloudFolders.add(synced, in: preferences)
        try picture("a.jpg")
        context.passwords = [LinkPassword(password: "link-password", endDate: nil)]
        try await run("public", ["a.jpg"])
        try await run("password", ["a.jpg"])
        try sync("a.jpg", after: 0)
        try await run("private", ["a.jpg"])
        #expect(context.copied.count == 3 && !context.logs.isEmpty)
        server.answer = { $0.method == "POST" ? (500, [:], "link-password app-key-secret LINKTOKEN") : nil }
        context.passwords = [LinkPassword(password: "link-password", endDate: nil)]
        try await run("password", ["a.jpg"])
        #expect(context.presented.count == 1)
        let seen = (context.logs + context.presented + context.notices).joined(separator: "\n") + preferences.dump
        for secret in ["app-key-secret", "link-password", "LINKTOKEN", "/f/42", "login@example.com"] {
            #expect(!seen.contains(secret), "\(secret)")
        }
        #expect(!String(decoding: try #require(secrets.data), as: UTF8.self).contains("link-password"))
    }
}
