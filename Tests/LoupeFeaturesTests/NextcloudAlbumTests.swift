import Foundation
import ImageIO
import LoupeCore
import LoupeTestSupport
import Testing
@testable import LoupeFeatures

/// Links for whole albums, the folder copies go to, and deleting copies again.
@MainActor @Suite struct NextcloudAlbumTests {
    let dir: URL, library: URL, cloud: URL
    let server = FakeNextcloud()
    let secrets = MemorySecrets()
    let time = FakeTime()
    let nextcloud: Nextcloud
    let context = LinkContext()
    let fm = FileManager.default

    init() throws {
        dir = fm.temporaryDirectory.appendingPathComponent("loupe-nextcloudalbum-\(UUID().uuidString)")
        library = dir.appendingPathComponent("library")
        cloud = dir.appendingPathComponent("CloudStorage/Nextcloud-test")
        for url in [library, cloud.appendingPathComponent("Disk/Shared"), cloud.appendingPathComponent("Disk/Backup/Album")] {
            try fm.createDirectory(at: url, withIntermediateDirectories: true)
        }
        nextcloud = Nextcloud(secrets: secrets, transport: server, time: time.time, open: { _ in })
        try nextcloud.use(FakeNextcloud.account)
    }

    // MARK: Helpers

    private func selection(_ paths: [String]) -> ActionSelection {
        var photos: [PhotoRecord] = [], versions: [Int64: [VersionRecord]] = [:]
        for (i, path) in paths.enumerated() {
            let id = Int64(i + 1)
            let kind = MediaClassifier.baseKind(forExtension: (path as NSString).pathExtension) ?? .jpeg
            photos.append(PhotoRecord(id: id, locationId: "l", folderPath: "", stem: path, stemKey: path, addedDate: Date()))
            versions[id] = [VersionRecord(photoId: id, path: path, kind: kind, size: 1, modified: Date(), isDisplay: true)]
        }
        return ActionSelection(photos: photos, versions: versions, root: library)
    }
    /// Makes each picture (of its own width, so none are the same) unless it is there.
    private func makePictures(_ paths: [String]) throws {
        for (i, path) in paths.enumerated() where !fm.fileExists(atPath: library.appendingPathComponent(path).path) {
            let url = library.appendingPathComponent(path)
            try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try TestImages.makeJPEG(at: url, width: 40 + i, height: 30, gps: true)
        }
    }
    private func share(_ title: String, _ paths: [String], id: String = "public", size: String = "original") async throws {
        try makePictures(paths)
        let menu = try #require(nextcloud.menuEntry(
            forAlbum: title, isEmpty: false, exportingTo: dir.appendingPathComponent("out")) { self.selection(paths) })
        let entry = try #require(menu.children.first { $0.id == "share.nextcloud.\(id)" }?.children.first { $0.id.hasSuffix(size) })
        do { try await entry.perform?(context) } catch { context.present(error) }
    }
    private func encoded(_ path: String) -> String {
        path.split(separator: "/").map { NextcloudAPI.encoded(String($0)) }.joined(separator: "/")
    }
    private var names: [String] { server.files.keys.map { $0.removingPercentEncoding! }.sorted() }
    /// The fake clock's day.
    private var day: String { time.time.now().formatted(Date.ISO8601FormatStyle(timeZone: .current).year().month().day()) }
    private func wait(_ condition: () -> Bool) async throws {
        for _ in 0..<1000 where !condition() { try await Task.sleep(for: .milliseconds(5)) }
        try #require(condition())
    }

    // MARK: The folder for copies

    @Test func copiesGoToTheChosenFolder() async throws {
        #expect(nextcloud.sharesFolder == "Loupe Shares")
        try nextcloud.setSharesFolder(cloud.appendingPathComponent("Disk/Shared"))
        #expect(nextcloud.sharesFolder == "Disk/Shared")
        server.folders = ["Disk", "Disk/Shared"]
        try await share("Trip", ["a.jpg", "b.jpg"])
        #expect(context.presented.isEmpty && names == ["Disk/Shared/Trip \(day)/a.jpg", "Disk/Shared/Trip \(day)/b.jpg"])
        #expect(!server.folders.contains("Loupe%20Shares"))

        // Kept per account, over a relaunch.
        let again = Nextcloud(secrets: secrets, transport: server, time: time.time, open: { _ in })
        await again.load()
        #expect(again.sharesFolder == "Disk/Shared" && again.links.count == 1)
        var other = FakeNextcloud.account
        other.userID = "someone else"
        try nextcloud.use(other)
        #expect(nextcloud.sharesFolder == "Loupe Shares")
        try nextcloud.use(FakeNextcloud.account)
        #expect(nextcloud.sharesFolder == "Disk/Shared")
    }

    @Test func aMissingFolderNeverFallsBackToTheRoot() async throws {
        try nextcloud.setSharesFolder(cloud.appendingPathComponent("Disk/Shared"))
        try await share("Trip", ["a.jpg"])
        #expect(context.presented.count == 1 && context.presented[0].contains("Disk/Shared"))
        #expect(server.files.isEmpty && server.calls("PUT").isEmpty && server.calls("MKCOL").isEmpty && context.confirms.isEmpty)
        // Nor when the server can't tell.
        server.answer = { $0.method == "PROPFIND" ? (503, [:], "") : nil }
        try await share("Trip", ["a.jpg"])
        #expect(context.presented.count == 2 && server.calls("PUT").isEmpty && server.calls("MKCOL").isEmpty)
    }

    @Test func foldersElsewhereAreRefused() throws {
        nextcloud.foldersInUse = { ([self.cloud.appendingPathComponent("Disk/Backup")], []) }
        let link = cloud.appendingPathComponent("link")
        try fm.createSymbolicLink(at: link, withDestinationURL: library)
        for url in [library, dir, cloud, link, cloud.appendingPathComponent("Disk/Backup"), cloud.appendingPathComponent("Disk/Backup/Album")] {
            #expect(throws: (any Error).self, "\(url.path)") { try nextcloud.setSharesFolder(url) }
        }
        #expect(nextcloud.sharesFolder == "Loupe Shares")
        // Next to the backup, or around it, is fine: a link only ever opens a new folder in it.
        try nextcloud.setSharesFolder(cloud.appendingPathComponent("Disk"))
    }

    @Test func copiesNeverGoIntoAConnectedFolder() async throws {
        let phone = cloud.appendingPathComponent("Disk/Shared")
        #expect(!nextcloud.putsCopies(in: phone))
        try nextcloud.setSharesFolder(phone)
        #expect(nextcloud.putsCopies(in: phone) && nextcloud.putsCopies(in: cloud.appendingPathComponent("Disk")))
        nextcloud.connectedFolders = { [phone] }
        #expect(throws: (any Error).self) { try nextcloud.setSharesFolder(phone.appendingPathComponent("New")) }
        // Not even if it was chosen before.
        try await share("Trip", ["a.jpg"])
        #expect(context.presented.count == 1 && context.presented[0].contains("connected folder"))
        #expect(server.calls("PUT").isEmpty && server.calls("MKCOL").isEmpty)
    }

    /// What 1.6 kept in the Keychain has no folders and no copies.
    @Test func anAccountKeptBeforeThisStillLoads() async throws {
        try secrets.write(Data("""
            {"account":{"server":"https://cloud.example.com","loginName":"login@example.com","userID":"user 1",\
            "appPassword":"app-key-secret"},"links":[{"id":"7","name":"a.jpg","url":"https://cloud.example.com/s/x",\
            "hasPassword":false,"created":1,"owner":"https://cloud.example.com user 1"}]}
            """.utf8))
        let old = Nextcloud(secrets: secrets, transport: server, time: time.time, open: { _ in })
        await old.load()
        #expect(old.problem == nil && old.account == FakeNextcloud.account && old.links.count == 1)
        #expect(old.links.first?.canDeleteCopy == false && old.sharesFolder == "Loupe Shares")
    }

    // MARK: Albums

    @Test func anAlbumIsOneNewFolder() async throws {
        try await share("Trip", ["a.jpg"])
        #expect(names == ["Loupe Shares/Trip \(day)/a.jpg"])  // a folder even for one photo
        #expect(context.confirms.count == 1)
        #expect(context.confirms[0] == "Share 1 photo from Trip? Anyone with the link can see them. Photos added later aren't included.")
        #expect(nextcloud.links.map(\.name) == ["Trip \(day)"] && context.copied.count == 1)
        context.passwords = [LinkPassword(password: "x", endDate: nil)]
        try await share("Trip", ["a.jpg", "b.jpg"], id: "password")
        #expect(context.confirms[1].hasPrefix("Share 2 photos from Trip? Anyone with the link and the password"))
        #expect(names.contains("Loupe Shares/Trip \(day) (2)/b.jpg"))

        context.confirmAnswer = false
        let uploads = server.calls("PUT").count
        try await share("Trip", ["a.jpg"])
        #expect(server.calls("PUT").count == uploads && context.copied.count == 2)
    }

    @Test func theLocationQuestionIsPartOfTheSameOne() async throws {
        try Data("movie".utf8).write(to: library.appendingPathComponent("clip.mov"))
        try await share("Trip", ["a.jpg", "clip.mov"])
        #expect(context.confirms.count == 1 && context.confirms[0].contains("1 of them keeps its location"))
    }

    @Test func emptyAlbumsAndTurnedOffLinksAreNotOffered() async throws {
        let empty = nextcloud.menuEntry(forAlbum: "Trip", isEmpty: true) { self.selection([]) }
        #expect(empty?.isEnabled == false)
        try await share("Trip", [])  // emptied since the menu was made
        #expect(context.presented.count == 1 && server.calls("MKCOL").isEmpty && context.confirms.isEmpty)
        server.publicLinks = #"{"enabled":false}"#
        await nextcloud.refreshRules()
        #expect(nextcloud.menuEntry(forAlbum: "Trip", isEmpty: false) { self.selection([]) } == nil)
    }

    @Test func photosWithTheSameNameAllArrive() async throws {
        let paths = (1...4).map { "\($0)/IMG_1.jpg" } + ["5/img_1.JPG"]
        try await share("Trip", paths)
        let folder = "Loupe Shares/Trip \(day)/"
        #expect(Set(names) == Set(["IMG_1.jpg", "IMG_1 (2).jpg", "IMG_1 (3).jpg", "IMG_1 (4).jpg", "img_1 (5).JPG"].map { folder + $0 }))
        #expect(server.calls("PUT").count == 5)  // no big file is sent only to learn that its name is taken
        #expect(Set(server.files.values).count == 5)
    }

    @Test(arguments: [
        ("Trip", "Trip"), ("Výlet do Žďáru", "Výlet do Žďáru"), ("a/b\\c:d*?\"<>|e", "a-b-c-d------e"), ("..", "Photos"),
        ("...hidden. ", "hidden"), ("  ", "Photos"), ("/", "-"), ("line\nbreak", "line-break"), (".htaccess", "htaccess"),
    ])
    func folderNamesAreSafe(title: String, name: String) {
        #expect(Nextcloud.folderName(for: title) == name)
    }

    @Test func longFolderNamesAreCut() {
        for letter in ["a", "ž", "👩‍👩‍👧"] {
            let name = Nextcloud.folderName(for: String(repeating: letter, count: 400))
            #expect(name.utf8.count <= 180 && name.utf8.count > 140 && Set(name.map(String.init)) == [letter])
        }
        let decomposed = "Žďár".decomposedStringWithCanonicalMapping
        #expect(Array(Nextcloud.folderName(for: decomposed).utf8) == Array("Žďár".precomposedStringWithCanonicalMapping.utf8))
    }

    // MARK: Trouble

    @Test func aFailedUploadIsTriedAgain() async throws {
        for status in [500, 503, 423] {
            let before = server.calls("PUT").count
            server.answer = { [server] in
                $0.method == "PUT" && server.calls("PUT").count - before <= 2 ? (status, [:], "") : nil
            }
            try await share("Trip", ["a.jpg"])
            #expect(server.calls("PUT").count - before == 3)
        }
        #expect(context.copied.count == 3 && context.presented.isEmpty)
        // Not for what trying again can't change.
        let before = server.calls("PUT").count
        server.answer = { $0.method == "PUT" ? (413, [:], "") : nil }
        try await share("Trip", ["a.jpg"])
        #expect(server.calls("PUT").count - before == 1 && context.presented.count == 1 && context.copied.count == 3)
    }

    /// The connection broke after the server had the whole file.
    @Test func anUploadThatArrivedAfterAllIsNotRepeated() async throws {
        server.answer = { [server] call in
            guard call.method == "PUT", server.calls("PUT").count == 1 else { return nil }
            let path = String(call.url.dropFirst(FakeNextcloud.root.count + 1))
            server.files[path] = try Data(contentsOf: call.file!)
            throw URLError(.networkConnectionLost)
        }
        try await share("Trip", ["a.jpg"])
        #expect(names == ["Loupe Shares/Trip \(day)/a.jpg"] && server.calls("PUT").count == 1 && context.copied.count == 1)
    }

    @Test func theRestCanBeShared() async throws {
        server.answer = { $0.method == "PUT" && $0.url.hasSuffix("b.jpg") ? (500, [:], "") : nil }
        try await share("Trip", ["a.jpg", "b.jpg", "c.jpg"])
        #expect(context.confirms.count == 2 && context.confirms[1].hasPrefix("1 of 3 photos couldn't be uploaded. Share the rest?"))
        #expect(names.count == 2 && context.copied.count == 1 && context.presented.isEmpty)
        // All of them: an error, no question.
        server.answer = { $0.method == "PUT" ? (500, [:], "") : nil }
        try await share("Trip", ["a.jpg", "b.jpg"])
        #expect(context.confirms.count == 3 && context.copied.count == 1 && context.presented.count == 1)
    }

    @Test(arguments: [401, 507]) func someErrorsEndItAtOnce(status: Int) async throws {
        server.answer = { $0.method == "PUT" && $0.url.hasSuffix("b.jpg") ? (status, [:], "") : nil }
        try await share("Trip", ["a.jpg", "b.jpg", "c.jpg"])
        #expect(server.calls("PUT").count == 2 && context.confirms.count == 1 && context.copied.isEmpty)
        #expect(context.presented.count == 1 && !context.presented[0].contains("Loupe Shares"))
        #expect(server.files.isEmpty && server.folders == ["Loupe%20Shares"])
    }

    @Test func aLostConnectionIsNotTriedForEveryPhoto() async throws {
        server.answer = { if $0.method == "PUT", !$0.url.hasSuffix("/1.jpg") { throw URLError(.notConnectedToInternet) }; return nil }
        context.confirmAnswer = true
        try await share("Trip", (1...20).map { "\($0).jpg" })
        #expect(server.calls("PUT").count == 1 + 3 * 3)
        #expect(context.confirms.last?.hasPrefix("19 of 20 photos couldn't be uploaded") == true)
    }

    @Test func cancelling() async throws {
        server.hangs = { $0.method == "PUT" && $0.url.hasSuffix("b.jpg") }
        let running = Task { try await share("Trip", ["a.jpg", "b.jpg", "c.jpg"]) }
        try await wait { nextcloud.progress?.text == "Uploading 2 of 3 to Nextcloud…" && server.calls("PUT").count == 2 }
        #expect(nextcloud.progress?.canCancel == true)

        // Meanwhile a second one isn't started.
        try await share("Other", ["a.jpg"])
        #expect(context.presented.count == 1 && context.presented[0].contains("Another link"))
        #expect(nextcloud.progress != nil)

        nextcloud.cancelLink()
        try await running.value
        #expect(nextcloud.progress == nil && context.copied.isEmpty && server.calls("POST").isEmpty && context.presented.count == 1)
        #expect(context.notices.last == "Cancelled. Nothing was left in Nextcloud." && context.logs.last == context.notices.last)
        #expect(server.files.isEmpty && server.folders == ["Loupe%20Shares"])
        #expect(try fm.contentsOfDirectory(atPath: dir.appendingPathComponent("out").path).isEmpty)

        server.hangs = nil
        try await share("Trip", ["a.jpg"])
        #expect(context.copied.count == 1)
    }

    @Test func cancellingAPrivateLinkSaysWhereTheCopiesAre() async throws {
        try makePictures(["a.jpg"])
        let folder = CloudFolder(path: cloud.appendingPathComponent("Disk/Shared").path, name: "Family", size: .original, removeLocation: false)
        let sender = CloudFolderSender(exporters: [OriginalExporter()], outputDirectory: dir.appendingPathComponent("out"))
        let menu = try #require(nextcloud.menuEntry(
            for: [(library.appendingPathComponent("a.jpg"), .jpeg, nil)], folders: [folder], sender: sender, defaults: InMemoryPreferences()))
        let entry = try #require(menu.children.first { $0.id.hasPrefix("share.nextcloud.private") })
        server.hangs = { $0.method == "PROPFIND" }
        let running = Task { try await entry.perform?(context) }
        try await wait { server.calls("PROPFIND").count == 1 }
        nextcloud.cancelLink()
        try await running.value
        #expect(context.notices.last?.contains("stay in Family") == true && context.copied.isEmpty)
    }

    /// Once the link is being made it's too late: it could exist without Loupe knowing it.
    @Test func makingTheLinkCantBeCancelled() async throws {
        server.hangs = { $0.method == "POST" }
        let running = Task { try await share("Trip", ["a.jpg"]) }
        try await wait { server.calls("POST").count == 1 }
        #expect(nextcloud.progress?.canCancel == false)
        nextcloud.cancelLink()
        #expect(!running.isCancelled && nextcloud.progress != nil)
        running.cancel()
    }

    // MARK: Deleting copies

    private func sharedAlbum(_ paths: [String] = ["a.jpg", "b.jpg"]) async throws -> NextcloudLink {
        try await share("Trip", paths)
        context.confirms = []
        return try #require(nextcloud.links.first)
    }
    private var tripFolder: String { encoded("Loupe Shares/Trip \(day)") }
    private func delete(_ link: NextcloudLink) async -> String? {
        do { try await nextcloud.stopSharingAndDeleteCopy(link, context) } catch { return error.localizedDescription }
        return nil
    }

    @Test func aLinkAndItsCopiesGo() async throws {
        let link = try await sharedAlbum()
        #expect(link.canDeleteCopy)
        let message = await delete(link)
        #expect(message == nil)
        #expect(context.confirms[0].hasPrefix("Stop sharing Trip \(day) and delete its 2 copies from Nextcloud? The photos in your library stay."))
        #expect(context.confirms[0].contains("trash"))
        #expect(server.files.isEmpty && server.folders == ["Loupe%20Shares"] && server.shares.isEmpty && nextcloud.links.isEmpty)
        // The share first, then each file, and the folder last.
        #expect(server.calls("DELETE").map { $0.url.components(separatedBy: "/").last } == [
            "7", "a.jpg", "b.jpg", NextcloudAPI.encoded("Trip \(day)"),
        ])
        #expect(fm.fileExists(atPath: library.appendingPathComponent("a.jpg").path))
    }

    @Test func aSingleCopyGoesFromItsMenu() async throws {
        try makePictures(["a.jpg"])
        let action = ShareAction(exporters: [OriginalExporter()], outputDirectory: dir.appendingPathComponent("out"),
                                 defaults: InMemoryPreferences(), nextcloud: nextcloud)
        func children() throws -> [ActionMenuEntry] {
            try #require(action.entries(for: selection(["a.jpg"])).first?.children.first { $0.id == "share.nextcloud" }).children
        }
        try await children().first?.children.first?.perform?(context)
        let items = try #require(try children().first { $0.id == "share.nextcloud.links" }?.children.first?.children)
        #expect(items.map(\.title) == ["Copy Link", "Stop Sharing", "Stop Sharing and Delete Copy…"])
        server.files["Loupe%20Shares/other.jpg"] = Data("other".utf8)
        context.confirmAnswer = false
        try await items[2].perform?(context)
        #expect(server.calls("DELETE").isEmpty && nextcloud.links.count == 1)
        context.confirmAnswer = true
        try await items[2].perform?(context)
        #expect(context.confirms.last?.hasPrefix("Stop sharing a.jpg and delete its copy from Nextcloud?") == true)
        #expect(names == ["Loupe Shares/other.jpg"] && server.folders == ["Loupe%20Shares"] && nextcloud.links.isEmpty)
    }

    @Test func plainStopSharingKeepsTheCopies() async throws {
        let link = try await sharedAlbum()
        try await nextcloud.stopSharing(link)
        #expect(names.count == 2 && server.calls("DELETE").count == 1)
    }

    @Test func aFailedShareDeletionDeletesNothing() async throws {
        let link = try await sharedAlbum()
        server.answer = { $0.method == "DELETE" && $0.url.contains("/shares/") ? (503, [:], "") : nil }
        let message = await delete(link)
        #expect(message?.contains("still shared") == true && nextcloud.links == [link])
        #expect(names.count == 2 && server.calls("DELETE").count == 1)
    }

    @Test func aForeignFileAndTheFolderSurvive() async throws {
        let link = try await sharedAlbum()
        server.files[tripFolder + "/theirs.txt"] = Data("theirs".utf8)
        let message = await delete(link)
        #expect(names == ["Loupe Shares/Trip \(day)/theirs.txt"] && server.folders.contains(tripFolder))
        #expect(message?.contains("Loupe Shares/Trip \(day)") == true && message?.contains("ther files") == true)
        #expect(nextcloud.links.isEmpty && server.shares.isEmpty)
    }

    /// Also one that only arrives while the copies are being deleted.
    @Test func aLateForeignFileSurvives() async throws {
        let link = try await sharedAlbum()
        let folder = tripFolder
        server.answer = { [server] in
            if $0.method == "DELETE", $0.url.hasSuffix("b.jpg") { server.files[folder + "/late.txt"] = Data("late".utf8) }
            return nil
        }
        #expect(await delete(link) != nil)
        #expect(names == ["Loupe Shares/Trip \(day)/late.txt"])
    }

    @Test func aForeignSubfolderSurvives() async throws {
        let link = try await sharedAlbum()
        server.folders.insert(tripFolder + "/Sub")
        #expect(await delete(link) != nil)
        #expect(server.folders.contains(tripFolder + "/Sub") && server.files.isEmpty)
    }

    @Test func replacedFilesSurvive() async throws {
        let link = try await sharedAlbum()
        server.ids[tripFolder + "/a.jpg"] = "999"                          // another file with the same name
        server.files[tripFolder + "/b.jpg"] = Data("edited".utf8)           // the same one, changed
        let message = await delete(link)
        #expect(names.count == 2 && message?.contains("changed") == true && server.calls("DELETE").count == 1)
    }

    @Test func aReplacedFolderSurvives() async throws {
        let link = try await sharedAlbum()
        server.ids[tripFolder] = "999"
        #expect(await delete(link) != nil)
        #expect(names.count == 2 && server.calls("DELETE").count == 1)
    }

    @Test func aReplacedSingleFileSurvives() async throws {
        for change in ["id", "size"] {
            let copy = try await uploadedSingle()
            if change == "id" { server.ids["Loupe%20Shares/a.jpg"] = "999" } else { server.files["Loupe%20Shares/a.jpg"] = Data("x".utf8) }
            #expect(await delete(copy) != nil)
            #expect(names == ["Loupe Shares/a.jpg"])
            (server.files, server.ids) = ([:], [:])
        }
    }
    private func uploadedSingle() async throws -> NextcloudLink {
        try makePictures(["a.jpg"])
        let sender = CloudFolderSender(exporters: [OriginalExporter()], outputDirectory: dir.appendingPathComponent("out"))
        let menu = try #require(nextcloud.menuEntry(
            for: [(library.appendingPathComponent("a.jpg"), .jpeg, nil)], folders: [], sender: sender, defaults: InMemoryPreferences()))
        try await menu.children[0].children[0].perform?(context)
        return try #require(nextcloud.links.first)
    }

    @Test func copiesAlreadyGoneAreFine() async throws {
        let link = try await sharedAlbum()
        server.files[tripFolder + "/a.jpg"] = nil
        #expect(await delete(link) == nil)
        let again = try await sharedAlbum()
        (server.files, server.folders) = ([:], ["Loupe%20Shares"])
        #expect(await delete(again) == nil)
        #expect(nextcloud.links.isEmpty)
    }

    @Test func copiesAnotherShareUsesStay() async throws {
        // One made in Nextcloud, on the folder or on one file in it.
        for shared in [tripFolder, tripFolder + "/a.jpg"] {
            let link = try await sharedAlbum()
            server.sharedElsewhere = [shared]
            #expect(await delete(link)?.contains("shared in Nextcloud") == true)
            #expect(names.count == 2)
            (server.files, server.folders, server.sharedElsewhere) = ([:], ["Loupe%20Shares"], [])
        }
        // One of Loupe's own.
        let link = try await sharedAlbum()
        var second = link
        second.id = "8"
        try nextcloud.add(second)
        #expect(await delete(link)?.contains("nother link") == true)
        #expect(names.count == 2 && nextcloud.links == [second])
    }

    /// When Loupe can't find out, it deletes nothing.
    @Test func anUnclearAnswerKeepsTheCopies() async throws {
        let answers: [@Sendable (FakeNextcloud.Call) throws -> FakeNextcloud.Reply?] = [
            { $0.url.contains("shares?path=") ? (500, [:], "") : nil },
            { $0.url.contains("shares?path=") ? FakeNextcloud.ocs(#"{"x":1}"#) : nil },
            { $0.url.contains("shares?path=") ? FakeNextcloud.ocs("[]", code: 404, message: "Could not lock node", http: 404) : nil },
            { $0.method == "PROPFIND" ? (207, [:], "junk") : nil },
            { if $0.method == "PROPFIND" { throw URLError(.timedOut) }; return nil },
            { $0.headers["Depth"] == "1" ? (207, [:], FakeNextcloud.multistatus([])) : nil },
            {  // a list that doesn't say it is of this folder
                guard $0.headers["Depth"] == "1", let url = URL(string: $0.url) else { return nil }
                let file = url.path(percentEncoded: true) + "/a.jpg"
                return (207, [:], FakeNextcloud.multistatus([FakeNextcloud.entry(href: file, id: "1", size: 1, isFolder: false)]))
            },
        ]
        for answer in answers {
            server.answer = nil
            let link = try await sharedAlbum()
            let folder = try #require(link.copy?.path)
            server.answer = answer
            let message = await delete(link)
            #expect(message?.contains(folder) == true && server.files.count == 2 && nextcloud.links.isEmpty)
            (server.files, server.folders) = ([:], ["Loupe%20Shares"])
        }
    }

    @Test func aFailureHalfwayNamesTheFolder() async throws {
        let link = try await sharedAlbum()
        server.answer = { $0.method == "DELETE" && $0.url.hasSuffix("b.jpg") ? (500, [:], "") : nil }
        let message = await delete(link)
        #expect(message?.contains("Loupe Shares/Trip \(day)") == true && nextcloud.links.isEmpty)
        #expect(names == ["Loupe Shares/Trip \(day)/b.jpg"])
    }

    /// Wherever such a record came from: nothing is deleted, not even the share.
    @Test(arguments: [
        "", "/", ".", "..", "Loupe Shares", "Loupe Shares/", "/Loupe Shares/x", "Loupe Shares/..", "Loupe Shares/../x",
        "Loupe Shares/./x", "Loupe Shares//x", "Disk/Shared", "Disk", "Disk/Backup", "Disk/Backup/Album", "disk/backup/x",
        "Disk/Photos", "Disk/Photos/x", "x",
    ])
    func dangerousPathsAreRefused(path: String) async throws {
        try nextcloud.setSharesFolder(cloud.appendingPathComponent("Disk/Shared"))
        nextcloud.foldersInUse = {
            ([self.cloud.appendingPathComponent("Disk/Backup")], [self.cloud.appendingPathComponent("Disk/Photos")])
        }
        server.files = [encoded(path): Data("x".utf8)]
        for isFolder in [true, false] {
            let link = NextcloudLink(
                id: "7", name: "x", url: "https://cloud.example.com/s/x", hasPassword: false, created: Date(),
                owner: Nextcloud.owner(FakeNextcloud.account),
                copy: .init(path: path, id: "42", isFolder: isFolder, files: [.init(name: "x", id: "42", size: 1)]))
            try nextcloud.add(link)
            #expect(await delete(link) != nil)
            #expect(nextcloud.links.contains(link))
            try await nextcloud.stopSharing(link)  // still possible
        }
        #expect(server.calls.allSatisfy { $0.method != "DELETE" || $0.url.contains("/shares/7") })
        #expect(server.calls("DELETE").count == 2)
    }

    @Test func dangerousFileNamesAreRefused() async throws {
        for name in ["", ".", "..", "../x", "a/b"] {
            let link = NextcloudLink(
                id: "7", name: "x", url: "u", hasPassword: false, created: Date(), owner: Nextcloud.owner(FakeNextcloud.account),
                copy: .init(path: "Loupe Shares/Trip", id: "42", isFolder: true, files: [.init(name: name, id: "42", size: 1)]))
            try nextcloud.add(link)
            #expect(await delete(link) != nil)
            try await nextcloud.stopSharing(link)
        }
        let api = try #require(nextcloud.api)
        for path in ["", "/", ".", "..", "a/..", "a//b", "a"] {
            await #expect(throws: (any Error).self) { try await api.delete(path) }
        }
        #expect(server.calls("DELETE", "/remote.php").isEmpty)
    }

    // MARK: Private links through a folder others can open

    private func usePrivateFolder() throws {
        try nextcloud.setPrivateFolder(cloud.appendingPathComponent("Disk/Family"))
        server.folders = ["Disk", "Disk/Family"]
    }
    private func shareMenu(_ paths: [String], folders: [CloudFolder] = []) throws -> ActionMenuEntry {
        try makePictures(paths)
        let sender = CloudFolderSender(exporters: [OriginalExporter()], outputDirectory: dir.appendingPathComponent("out"))
        return try #require(nextcloud.menuEntry(
            for: paths.map { (library.appendingPathComponent($0), .jpeg, nil) }, folders: folders, sender: sender,
            defaults: InMemoryPreferences()))
    }
    private func sharedPrivately(_ paths: [String] = ["a.jpg", "b.jpg"]) async throws -> NextcloudLink {
        try usePrivateFolder()
        try await share("Trip", paths, id: "private")
        context.confirms = []
        return try #require(nextcloud.links.first)
    }
    private var familyTrip: String { encoded("Disk/Family/Trip \(day)") }
    private func hasGPS(_ name: String) throws -> Bool {
        let data = try #require(server.files[encoded(name)])
        let source = try #require(CGImageSourceCreateWithData(data as CFData, nil))
        let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        return properties?[kCGImagePropertyGPSDictionary] != nil
    }

    @Test func thePrivateFolderIsKeptPerAccount() async throws {
        nextcloud.foldersInUse = { ([self.cloud.appendingPathComponent("Disk/Backup")], []) }
        for url in [library, dir, cloud, cloud.appendingPathComponent("Disk/Backup"), cloud.appendingPathComponent("Disk/Backup/Album")] {
            #expect(throws: (any Error).self, "\(url.path)") { try nextcloud.setPrivateFolder(url) }
        }
        #expect(nextcloud.privateFolder == nil)
        try usePrivateFolder()
        #expect(nextcloud.privateFolder == .init(path: "Disk/Family", removeLocation: true) && nextcloud.sharesFolder == "Loupe Shares")
        try nextcloud.setRemovesPrivateLocation(false)
        let again = Nextcloud(secrets: secrets, transport: server, time: time.time, open: { _ in })
        await again.load()
        #expect(again.privateFolder == .init(path: "Disk/Family", removeLocation: false))
        // Another folder keeps the choice about locations; another account has neither.
        try nextcloud.setPrivateFolder(cloud.appendingPathComponent("Disk/Friends"))
        #expect(nextcloud.privateFolder == .init(path: "Disk/Friends", removeLocation: false))
        var other = FakeNextcloud.account
        other.userID = "someone else"
        try nextcloud.use(other)
        #expect(nextcloud.privateFolder == nil)
        try nextcloud.use(FakeNextcloud.account)
        try nextcloud.clearPrivateFolder()
        #expect(nextcloud.privateFolder == nil)
        secrets.error = SecretStoreError(status: -1)
        #expect(throws: (any Error).self) { try nextcloud.setPrivateFolder(cloud.appendingPathComponent("Disk/Family")) }
        #expect(nextcloud.privateFolder == nil)
    }

    @Test func privateLinksAreOfferedOnceThereIsAFolder() async throws {
        let saved = CloudFolder(path: cloud.appendingPathComponent("Disk/Shared").path, name: "Family", size: .original, removeLocation: false)
        func album() -> [String] {
            nextcloud.menuEntry(forAlbum: "Trip", isEmpty: false) { self.selection([]) }?.children.map(\.title) ?? []
        }
        #expect(album() == ["Public Link", "Link with Password"])
        let old = try shareMenu(["a.jpg"], folders: [saved]).children.last
        #expect(old?.title == "Private Link" && old?.children.isEmpty == true)  // the way through the cloud folder

        try usePrivateFolder()
        #expect(album() == ["Public Link", "Link with Password", "Private Link"])
        let menu = try shareMenu(["a.jpg"], folders: [saved, saved]).children
        #expect(menu.map(\.title) == album())
        #expect(menu.last?.children.map(\.title) == ["Original", "High Quality", "Small"])
        // They aren't public links, so the server may turn those off.
        server.publicLinks = #"{"enabled":false}"#
        await nextcloud.refreshRules()
        #expect(album() == ["Private Link"])
        try await share("Trip", ["a.jpg"], id: "private")
        #expect(context.copied.count == 1 && context.presented.isEmpty)
    }

    @Test func aPrivateAlbumIsOneFolderWithoutAShare() async throws {
        try usePrivateFolder()
        try await share("Trip", ["1/a.jpg", "2/a.jpg"], id: "private")
        #expect(context.presented.isEmpty && context.confirms.count == 1)
        #expect(context.confirms[0].hasPrefix("Share 2 photos from Trip? Everyone who can open “Disk/Family” in Nextcloud can see them."))
        #expect(names == ["Disk/Family/Trip \(day)/a (2).jpg", "Disk/Family/Trip \(day)/a.jpg"])
        let id = try #require(server.ids[familyTrip])
        #expect(context.copied == ["https://cloud.example.com/index.php/f/\(id)"])
        #expect(server.calls("POST").isEmpty && server.shares.isEmpty && context.passwords.isEmpty)
        #expect(nextcloud.links.first?.isPrivate == true && nextcloud.links.first?.name == "Trip \(day)")
        #expect(!context.logs.joined().contains("/f/"))
    }

    @Test func aPrivateSelection() async throws {
        try usePrivateFolder()
        try await shareMenu(["a.jpg"]).children.last?.children.first?.perform?(context)
        #expect(names == ["Disk/Family/a.jpg"] && context.confirms.isEmpty)
        #expect(context.copied == ["https://cloud.example.com/index.php/f/\(try #require(server.ids["Disk/Family/a.jpg"]))"])
        try await shareMenu(["a.jpg", "b.jpg"]).children.first { $0.title == "Private Link" }?.children.first?.perform?(context)
        #expect(names.contains("Disk/Family/Photos \(day)/b.jpg") && context.copied.count == 2)
        // It says who sees a location that stays.
        try Data("movie".utf8).write(to: library.appendingPathComponent("clip.mov"))
        try await shareMenu(["clip.mov"]).children.first { $0.title == "Private Link" }?.children.first?.perform?(context)
        #expect(context.confirms.count == 1 && context.confirms[0].contains("Everyone who can open “Disk/Family” in Nextcloud"))
        #expect(!context.confirms[0].contains("Anyone with the link"))
    }

    @Test func privateLocationsFollowTheirSetting() async throws {
        try usePrivateFolder()
        try makePictures(["a.jpg"])
        try Data("movie".utf8).write(to: library.appendingPathComponent("clip.mov"))
        for size in ["original", "highQuality"] {
            for removes in [true, false] {
                (server.files, server.folders, context.confirms) = ([:], ["Disk", "Disk/Family"], [])
                try nextcloud.setRemovesPrivateLocation(removes)
                let raw = size == "original" ? CloudFolder.Size.original.rawValue : CloudFolder.Size.hq.rawValue
                try await share("Trip", ["a.jpg", "clip.mov"], id: "private", size: raw)
                let name = try #require(names.first { $0.contains("/a") })
                #expect(try hasGPS(name) == !removes, "\(size)")
                #expect(context.confirms.count == 1 && context.confirms[0].contains("1 of them keeps its location") == removes)
                #expect(context.confirms[0].contains("Locations aren't removed") == !removes)
            }
        }
        // Not asked for a selection then: it is what the user set.
        context.confirms = []
        try await shareMenu(["clip.mov"]).children.first { $0.title == "Private Link" }?.children.first?.perform?(context)
        #expect(context.confirms.isEmpty)
    }

    @Test func aMissingPrivateFolderStopsIt() async throws {
        try nextcloud.setPrivateFolder(cloud.appendingPathComponent("Disk/Family"))
        try await share("Trip", ["a.jpg"], id: "private")
        #expect(context.presented.count == 1 && context.presented[0].contains("Disk/Family"))
        #expect(server.calls("MKCOL").isEmpty && server.calls("PUT").isEmpty && nextcloud.links.isEmpty)
        // Public links don't need it.
        try await share("Trip", ["a.jpg"])
        #expect(context.copied.count == 1 && names == ["Loupe Shares/Trip \(day)/a.jpg"])
    }

    @Test func aFolderWithoutAnIdIsFoundOutBeforeUploading() async throws {
        try usePrivateFolder()
        let folder = familyTrip
        for (i, status) in [500, 404].enumerated() {
            server.folders = ["Disk", "Disk/Family"]
            server.answer = { $0.method == "PROPFIND" && $0.url.hasSuffix(folder) ? (status, [:], "") : nil }
            try await share("Trip", ["a.jpg"], id: "private")
            #expect(context.presented.count == i + 1 && server.calls("PUT").isEmpty && context.copied.isEmpty)
        }
    }

    @Test func privateUploadsAskAboutTheRest() async throws {
        try usePrivateFolder()
        server.answer = { $0.method == "PUT" && $0.url.hasSuffix("b.jpg") ? (500, [:], "") : nil }
        try await share("Trip", ["a.jpg", "b.jpg"], id: "private")
        #expect(context.confirms.count == 2 && context.confirms[1].hasPrefix("1 of 2 photos couldn't be uploaded. Share the rest?"))
        #expect(context.copied.count == 1 && nextcloud.links.first?.copy?.files.map(\.name) == ["a.jpg"])
    }

    @Test func aPrivateCopyIsDeletedFromItsMenu() async throws {
        let link = try await sharedPrivately()
        let items = try #require(try shareMenu(["a.jpg"]).children.first { $0.id == "share.nextcloud.links" }?.children)
        #expect(items[0].title == "Trip \(day) (private)" && items[0].children.map(\.title) == ["Copy Link", "Delete Copy…"])
        context.confirmAnswer = false
        try await items[0].children[1].perform?(context)
        #expect(nextcloud.links == [link] && server.calls("DELETE").isEmpty)
        context.confirmAnswer = true
        try await items[0].children[1].perform?(context)
        #expect(context.confirms.last?.hasPrefix("Delete the 2 copies of Trip \(day) from Nextcloud?") == true)
        #expect(context.confirms.last?.contains("lose access") == true)
        #expect(nextcloud.links.isEmpty && server.files.isEmpty && server.folders == ["Disk", "Disk/Family"])
        #expect(server.calls("DELETE", "/shares/").isEmpty)
    }

    /// The folder it is in is shared with others, which is the point of it; the copy itself isn't.
    @Test func aSharedParentDoesntKeepAPrivateCopy() async throws {
        server.sharedElsewhere = ["Disk/Family", "Disk"]
        let link = try await sharedPrivately()
        #expect(await delete(link) == nil)
        #expect(server.files.isEmpty && nextcloud.links.isEmpty)
        for shared in [familyTrip, familyTrip + "/a.jpg"] {
            (server.files, server.folders) = ([:], ["Disk", "Disk/Family"])
            let link = try await sharedPrivately()
            server.sharedElsewhere.insert(shared)
            #expect(await delete(link)?.contains("shared in Nextcloud") == true)
            #expect(names.count == 2 && nextcloud.links == [link])
            server.sharedElsewhere = []
            try nextcloud.forget(link)
        }
    }

    /// Others still see what stays, so it stays listed and can be tried again.
    @Test func privateCopiesThatStayAreStillListed() async throws {
        let link = try await sharedPrivately()
        server.answer = { $0.method == "DELETE" && $0.url.hasSuffix("b.jpg") ? (500, [:], "") : nil }
        let message = await delete(link)
        #expect(message?.contains("Disk/Family/Trip \(day)") == true && message?.contains("still") == true)
        #expect(message?.contains("no longer shared") == false && nextcloud.links == [link])
        server.answer = nil
        #expect(await delete(link) == nil)
        #expect(server.files.isEmpty && nextcloud.links.isEmpty)

        let replaced = try await sharedPrivately()
        server.ids[familyTrip + "/a.jpg"] = "999"
        #expect(await delete(replaced)?.contains("changed") == true)
        #expect(names == ["Disk/Family/Trip \(day)/a.jpg"] && nextcloud.links == [replaced])
    }

    @Test func othersFilesInAPrivateFolderSurvive() async throws {
        let link = try await sharedPrivately()
        server.files[familyTrip + "/theirs.jpg"] = Data("theirs".utf8)
        #expect(await delete(link)?.contains("ther files") == true)
        #expect(names == ["Disk/Family/Trip \(day)/theirs.jpg"])
        #expect(nextcloud.links.isEmpty)  // none of Loupe's copies are left
    }

    @Test func aPrivateCopyMovedAwayIsNotCalledDeleted() async throws {
        let link = try await sharedPrivately()
        (server.files, server.folders) = ([:], ["Disk", "Disk/Family"])
        #expect(await delete(link) == nil)
        #expect(context.notices.last?.contains("no longer in Disk/Family") == true && nextcloud.links.isEmpty)
    }

    @Test func aPrivateLinkHasNoShareToStop() async throws {
        let link = try await sharedPrivately()
        await #expect(throws: (any Error).self) { try await nextcloud.stopSharing(link) }
        #expect(nextcloud.links == [link] && server.calls("DELETE").isEmpty)
    }

    @Test(arguments: ["Disk/Family", "disk/family", "Disk", "Disk/Other", "Disk/Backup/x", "Disk/Family/../x"])
    func thePrivateFolderIsNeverDeleted(path: String) async throws {
        try nextcloud.setPrivateFolder(cloud.appendingPathComponent("Disk/Family/Deep"))
        if path.lowercased() != "disk/family" { try usePrivateFolder() }
        nextcloud.foldersInUse = { ([self.cloud.appendingPathComponent("Disk/Backup")], [self.cloud.appendingPathComponent("Disk/Other")]) }
        server.files = [encoded(path): Data("x".utf8)]
        for (isPrivate, isFolder) in [(true, true), (true, false), (false, true), (false, false)] {
            let link = NextcloudLink(
                id: "x\(isPrivate)\(isFolder)", name: "x", url: "u", hasPassword: false, created: Date(),
                owner: Nextcloud.owner(FakeNextcloud.account),
                copy: .init(path: path, id: "42", isFolder: isFolder, files: [.init(name: "x", id: "42", size: 1)]), isPrivate: isPrivate)
            try nextcloud.add(link)
            let message = await delete(link)
            #expect(message != nil && message?.contains("Stop Sharing") == !isPrivate)
            #expect(nextcloud.links.contains(link))
        }
        #expect(server.calls("DELETE").isEmpty && context.confirms.isEmpty)
    }

    // MARK: Removing what an upload left when no link comes of it

    private let nothingLeft = "Cancelled. Nothing was left in Nextcloud."
    /// Cancels `work` once the server has been asked to take `file`.
    private func cancel(at file: String, _ work: @escaping @MainActor () async throws -> Void) async throws {
        let before = server.calls("PUT").count
        if server.hangs == nil { server.hangs = { $0.method == "PUT" && $0.url.hasSuffix(file) } }
        let running = Task { try await work() }
        try await wait { server.calls("PUT").count > before && server.calls("PUT").last?.url.hasSuffix(file) == true }
        nextcloud.cancelLink()
        try await running.value
        server.hangs = nil
    }
    private func shareOne(_ path: String = "a.jpg", private isPrivate: Bool = false) async throws {
        let menu = try shareMenu([path]).children
        let entry = menu.first { $0.id == (isPrivate ? "share.nextcloud.private" : "share.nextcloud.public") }
        do { try await entry?.children.first?.perform?(context) } catch { context.present(error) }
    }

    @Test func cancellingRemovesOnlyThisUpload() async throws {
        server.folders = ["Loupe%20Shares", tripFolder]
        server.files = [tripFolder + "/a.jpg": Data("before".utf8), "Loupe%20Shares/b.jpg": Data("before".utf8)]
        for id in ["public", "password"] {
            context.passwords = [LinkPassword(password: "x", endDate: nil)]
            try await cancel(at: "b.jpg") { try await share("Trip", ["a.jpg", "b.jpg"], id: id) }
            #expect(context.notices.last == nothingLeft)
            #expect(names == ["Loupe Shares/Trip \(day)/a.jpg", "Loupe Shares/b.jpg"] && server.folders == ["Loupe%20Shares", tripFolder])
        }
        try usePrivateFolder()
        try await cancel(at: "b.jpg") { try await share("Trip", ["a.jpg", "b.jpg"], id: "private") }
        #expect(context.notices.last == nothingLeft && server.folders == ["Disk", "Disk/Family"])
        #expect(context.copied.isEmpty && nextcloud.links.isEmpty && context.presented.isEmpty)
    }

    @Test func decliningTheRestRemovesWhatArrived() async throws {
        server.answer = { $0.method == "PUT" && $0.url.hasSuffix("b.jpg") ? (500, [:], "") : nil }
        context.answers = [true, false]
        try await share("Trip", ["a.jpg", "b.jpg"])
        #expect(context.confirms.count == 2 && context.notices.last == nothingLeft && context.presented.isEmpty)
        #expect(server.files.isEmpty && server.folders == ["Loupe%20Shares"])
    }

    @Test func givingUpOnThePasswordRemovesTheCopies() async throws {
        server.answer = { $0.method == "POST" ? FakeNextcloud.ocs("[]", code: 400, message: "Too weak") : nil }
        context.passwords = [LinkPassword(password: "x", endDate: nil)]  // and none when asked again
        try await share("Trip", ["a.jpg"], id: "password")
        #expect(context.presented.count == 1 && context.presented[0].contains("Too weak") && context.presented[0].contains("removed"))
        #expect(server.files.isEmpty && server.folders == ["Loupe%20Shares"])
    }

    @Test func aSingleCopyIsRemovedWhenNoLinkIsMade() async throws {
        server.files["Loupe%20Shares/other.jpg"] = Data("other".utf8)
        server.answer = { $0.method == "POST" ? FakeNextcloud.ocs("[]", code: 403, message: "No") : nil }
        try await shareOne()
        #expect(names == ["Loupe Shares/other.jpg"] && context.presented.count == 1)
    }

    /// The share was made, but the answer got lost: it may be in use.
    @Test func copiesOfALostLinkStay() async throws {
        for single in [true, false] {
            let path = single ? "Loupe%20Shares/a.jpg" : tripFolder
            server.answer = { [server] in
                guard $0.method == "POST" else { return nil }
                server.sharedElsewhere = [path]
                throw URLError(.networkConnectionLost)
            }
            if single { try await shareOne() } else { try await share("Trip", ["a.jpg"]) }
            #expect(server.files[single ? path : path + "/a.jpg"] != nil)
            #expect(context.presented.last?.contains("shared in Nextcloud") == true)
            #expect(context.presented.last?.contains(path.removingPercentEncoding!.components(separatedBy: "/a.jpg")[0]) == true)
        }
        #expect(server.calls("DELETE").isEmpty)
    }

    /// When that can't be found out either.
    @Test func copiesStayWhenSharesCantBeChecked() async throws {
        server.answer = {
            if $0.method == "POST" { throw URLError(.networkConnectionLost) }
            return $0.url.contains("shares?path=") ? (500, [:], "") : nil
        }
        try await share("Trip", ["a.jpg"])
        #expect(names.count == 1 && server.calls("DELETE").isEmpty && context.presented[0].contains("Loupe Shares/Trip \(day)"))
    }

    /// The server had all of it when the cancel came, so it is there without Loupe knowing its id.
    @Test func aCutOffFileIsFoundInTheNewFolder() async throws {
        server.hangs = { [server] in
            guard $0.method == "PUT", $0.url.hasSuffix("b.jpg") else { return false }
            server.files[String($0.url.dropFirst(FakeNextcloud.root.count + 1))] = try? Data(contentsOf: $0.file!)
            return true
        }
        try await cancel(at: "b.jpg") { try await share("Trip", ["a.jpg", "b.jpg"]) }
        #expect(context.notices.last == nothingLeft && server.files.isEmpty && server.folders == ["Loupe%20Shares"])
    }

    @Test func anotherFileAtThatNameStays() async throws {
        let folder = tripFolder
        server.hangs = { [server] in
            guard $0.method == "PUT", $0.url.hasSuffix("b.jpg") else { return false }
            server.files[folder + "/b.jpg"] = Data("theirs".utf8)
            return true
        }
        try await cancel(at: "b.jpg") { try await share("Trip", ["a.jpg", "b.jpg"]) }
        #expect(names == ["Loupe Shares/Trip \(day)/b.jpg"])
        #expect(context.notices.last?.contains("Loupe Shares/Trip \(day)") == true)
    }

    /// Straight in the shares folder it could be anyone's.
    @Test func aCutOffSingleFileStaysAndIsNamed() async throws {
        for isPrivate in [false, true] {
            if isPrivate { try usePrivateFolder() }
            let parent = isPrivate ? "Disk/Family" : "Loupe Shares"
            server.hangs = { [server] in
                guard $0.method == "PUT" else { return false }
                server.files[String($0.url.dropFirst(FakeNextcloud.root.count + 1))] = try? Data(contentsOf: $0.file!)
                return true
            }
            try await cancel(at: "a.jpg") { try await shareOne(private: isPrivate) }
            #expect(names.contains(parent + "/a.jpg") && server.calls("DELETE").isEmpty)
            #expect(context.notices.last?.contains("a.jpg") == true && context.notices.last?.contains(parent) == true)
        }
        // One that never arrived needs no mention.
        server.files = [:]
        try await cancel(at: "a.jpg") { try await shareOne() }
        #expect(context.notices.last == nothingLeft)
    }

    /// A name that was taken before isn't this upload's.
    @Test func aTakenNameIsNotSuspected() async throws {
        server.files["Loupe%20Shares/a.jpg"] = Data("before".utf8)
        try await cancel(at: NextcloudAPI.encoded("a (2).jpg")) { try await shareOne() }
        #expect(names == ["Loupe Shares/a.jpg"] && context.notices.last == nothingLeft)
    }

    @Test func whatOthersDidMeanwhileStays() async throws {
        let folder = tripFolder
        let changes: [@Sendable (FakeNextcloud) -> Void] = [
            { $0.files[folder + "/theirs.txt"] = Data("theirs".utf8) }, { $0.ids[folder + "/a.jpg"] = "999" },
            { $0.files[folder + "/a.jpg"] = Data("edited".utf8) }, { $0.ids[folder] = "999" },
            { $0.sharedElsewhere = [folder + "/a.jpg"] },
        ]
        for change in changes {
            server.hangs = { [server] in
                guard $0.method == "PUT", $0.url.hasSuffix("b.jpg") else { return false }
                change(server)
                return true
            }
            try await cancel(at: "b.jpg") { try await share("Trip", ["a.jpg", "b.jpg"]) }
            #expect(server.files.count == 1 && server.folders.contains(folder))
            #expect(context.notices.last?.contains("Loupe Shares/Trip \(day)") == true)
            (server.files, server.folders, server.sharedElsewhere) = ([:], ["Loupe%20Shares"], [])
        }
    }

    /// The same places are off limits as for Delete Copy.
    @Test func nothingIsRemovedInACloudFolder() async throws {
        try usePrivateFolder()
        nextcloud.foldersInUse = { ([], [self.cloud.appendingPathComponent("Disk/Family")]) }
        try await cancel(at: "b.jpg") { try await share("Trip", ["a.jpg", "b.jpg"], id: "private") }
        #expect(server.calls("DELETE").isEmpty && names == ["Disk/Family/Trip \(day)/a.jpg"])
        #expect(context.notices.last?.contains("Disk/Family/Trip \(day)") == true && context.notices.last?.contains("cloud folder") == true)
    }

    @Test func removingKeepsTheSlotAndCantBeCancelled() async throws {
        server.hangs = { $0.method == "PUT" && $0.url.hasSuffix("b.jpg") || $0.method == "DELETE" }
        nextcloud.cleanupLimit = .milliseconds(600)
        let running = Task { try await share("Trip", ["a.jpg", "b.jpg"]) }
        try await wait { server.calls("PUT").count == 2 }
        nextcloud.cancelLink()
        try await wait { server.calls("DELETE").count == 1 }
        #expect(nextcloud.progress == LinkProgress(text: "Removing what was uploaded…", canCancel: false))
        nextcloud.cancelLink()
        try await shareOne()
        #expect(context.presented.count == 1 && context.presented[0].contains("Another link"))
        // It ends by itself, and says what may be there.
        try await running.value
        #expect(nextcloud.progress == nil && context.notices.last?.contains("Loupe Shares/Trip \(day)") == true)
        #expect(context.notices.last?.contains("too long") == true && names.count == 1)
    }

    @Test func removingIsTriedAgain() async throws {
        server.answer = { [server] in $0.method == "DELETE" && server.calls("DELETE").count < 3 ? (423, [:], "") : nil }
        try await cancel(at: "b.jpg") { try await share("Trip", ["a.jpg", "b.jpg"]) }
        #expect(context.notices.last == nothingLeft && server.files.isEmpty)
    }

    /// Cancelled while the folder was being made: it is finished first, so that Loupe knows it.
    @Test func theNewFolderGoesToo() async throws {
        let nextcloud = nextcloud, folder = tripFolder
        server.answer = { call in
            if call.method == "MKCOL", call.url.hasSuffix(folder) { DispatchQueue.main.sync { nextcloud.cancelLink() } }
            return nil
        }
        try await share("Trip", ["a.jpg", "b.jpg"])
        #expect(context.notices.last == nothingLeft && server.folders == ["Loupe%20Shares"] && server.files.isEmpty)
    }
}
