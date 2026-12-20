import CryptoKit
import Foundation
import GRDB
import Testing
import LoupeCore
import LoupeTestSupport
@testable import LoupeIndex

/// Cloud albums (docs/superpowers/specs/2026-12-20-cloud-albums-design.md): album folders whose originals are only in the
/// cloud, and phone photos moved into them on the server.
@Suite struct CloudAlbumsTests {
    private static let jpeg: Data = {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("loupe-\(UUID().uuidString).jpg")
        defer { try? FileManager.default.removeItem(at: url) }
        try! TestImages.makeJPEG(at: url, width: 40, height: 30)
        return try! Data(contentsOf: url)
    }()

    private static func content(_ n: Int) -> Data { jpeg + Data("\(n)".utf8) }

    private func node(_ e: RemovalEnv, _ path: String) throws -> AlbumNode? {
        func find(_ nodes: [AlbumNode]) -> AlbumNode? {
            for node in nodes { if node.path == path { return node } else if let found = find(node.children) { return found } }
            return nil
        }
        return find(try e.index.albumTree(root: e.lib.root, settings: e.library.settings))
    }

    private func keys(_ e: RemovalEnv, _ scope: PhotoQuery.Scope) throws -> [String] {
        try e.index.sections(for: PhotoQuery(scope: scope)).flatMap(\.photoIDs).map { try #require(try e.index.photo(id: $0)).key }.sorted()
    }

    // MARK: - The album

    /// A folder with a mark, which survives a relaunch with a lost index, a rename, and goes with Delete Album.
    @Test func aCloudAlbumIsAFolderWithAMark() async throws {
        let e = try await RemovalEnv()
        let path = try await e.library.createFolder(named: "Iceland", inFolder: "", inCloud: true)
        _ = try await e.library.createFolder(named: "Trip", inFolder: "")
        #expect(path == "Iceland" && e.library.isCloudAlbum("Iceland") && !e.library.isCloudAlbum("Trip"))
        #expect(e.exists("Iceland/" + Library.cloudAlbumMarker))
        #expect(try node(e, "Iceland")?.isInCloud == true && node(e, "Iceland")?.kind == .album && node(e, "Trip")?.isInCloud == false)
        #expect(e.activity.contains(.album, .info, "Iceland now keeps its originals only in the cloud"))
        // Nothing is made in the cloud for an empty album.
        #expect(try FileManager.default.contentsOfDirectory(atPath: e.cloud.root.path).filter { !$0.hasPrefix(".") }.isEmpty)

        try e.lib.addFile("Iceland/IMG_1.jpg", bytes: Self.content(1))
        try await e.backUp()
        #expect(try keys(e, .folder("Iceland")) == ["Iceland/IMG_1"])
        #expect(try keys(e, .notInAlbum).isEmpty)
        let smart = SmartAlbum(name: "Ice", rules: [SmartRule(field: .album, op: .is, value: "Iceland")])
        #expect(try keys(e, .smartAlbum(smart)) == ["Iceland/IMG_1"])

        try await e.relaunch(newIndex: true)
        #expect(try e.library.isCloudAlbum("Iceland") && node(e, "Iceland")?.isInCloud == true)

        #expect(try await e.library.renameFolder("Iceland", to: "Island") == "Island")
        #expect(e.library.isCloudAlbum("Island") && !e.library.isCloudAlbum("Iceland"))

        try await e.library.setCloudAlbum("Island", false)
        #expect(!e.library.isCloudAlbum("Island") && e.activity.contains(.album, .info, "Island now keeps its originals on this Mac"))
        try await e.library.setCloudAlbum("Island", true)
        #expect(await e.library.deleteAlbum("Island").isEmpty)
        #expect(!e.exists("Island") && e.bytes("IMG_1.jpg") == Self.content(1))
        await e.close()
    }

    /// Its photos leave as Keep Only in Cloud has them leave, by the keep settings; what stays in its folder is the mark and
    /// the sidecars. After a rescan they are still in it.
    @Test func itsPhotosLeaveByTheKeepSettings() async throws {
        let e = try await RemovalEnv()
        _ = try await e.library.createFolder(named: "Iceland", inFolder: "", inCloud: true)
        try e.lib.addFile("Iceland/IMG_1.jpg", bytes: Self.content(1))
        try e.lib.addFile("Iceland/IMG_2.jpg", bytes: Self.content(2))
        try e.lib.addSidecar("Iceland/IMG_2.xmp", rating: 1, tags: [])
        try await e.backUp()
        let ids = try ["Iceland/IMG_1", "Iceland/IMG_2"].map(e.id)
        #expect(await e.library.apply([.setFavorite(true)], to: [ids[1]]).isEmpty)
        let report = await e.remove(only: ids, keeping: KeepRule.Choices(favorites: true, edited: true))
        #expect(report.photos == 1 && report.kept[.favorite] == 1)
        #expect(try e.isCloudOnly("Iceland/IMG_1") && !e.isCloudOnly("Iceland/IMG_2"))
        #expect(e.library.isCloudAlbum("Iceland"))
        // With the setting off, the favorite goes too.
        e.nextHour()
        #expect(await e.remove(only: [try e.id("Iceland/IMG_2")], keeping: KeepRule.Choices(favorites: false, edited: true)).photos == 1)
        let left = try FileManager.default.contentsOfDirectory(atPath: e.lib.url("Iceland").path).sorted()
        #expect(left == [Library.cloudAlbumMarker, "IMG_1.xmp", "IMG_2.xmp"] || left == [Library.cloudAlbumMarker, "IMG_2.xmp"])
        _ = await e.library.initialSync()
        #expect(try keys(e, .folder("Iceland")) == ["Iceland/IMG_1", "Iceland/IMG_2"])
        #expect(try e.isCloudOnly("Iceland/IMG_1") && e.isCloudOnly("Iceland/IMG_2"))
        await e.close()
    }

    // MARK: - Phone photos

    /// Moved on the server: nothing downloaded or uploaded, it leaves the phone's folder and is the album's own photo, only
    /// in the cloud, with its rating. It stays so after a relaunch with a lost index, and its download is checked.
    @Test func aPhonePhotoMovesIntoACloudAlbumOnTheServer() async throws {
        let e = try await RemovalEnv()
        let phone = try await e.connectPhone()
        let data = Self.content(7)
        let source = try await e.addToPhone("P1.jpg", bytes: data)
        _ = try await e.library.createFolder(named: "Iceland", inFolder: "", inCloud: true)
        try await e.backUp()
        let id = try e.phoneID("P1")
        #expect(await e.library.apply([.setRating(4)], to: [id]).isEmpty)
        #expect(e.library.canMoveConnected(from: phone.id, into: e.cloud.root, provider: e.provider))

        #expect(await e.library.moveConnected([id], toAlbum: "Iceland", uploadFolder: e.cloud.root, provider: e.provider).isEmpty)
        #expect(!FileManager.default.fileExists(atPath: source.path))
        #expect(try Data(contentsOf: e.cloud.url("Iceland/P1.jpg")) == data)
        #expect(e.provider.downloads.isEmpty)
        #expect(e.activity.contains(.move, .info, "Moved \(phone.name)/P1.jpg → Iceland/P1.jpg"))
        let photo = try #require(try e.index.photo(key: "Iceland/P1"))
        #expect(photo.cloudID != nil && photo.connectedFolder == nil && photo.rating == 4)
        #expect(try e.index.allPhotos().filter { $0.connectedFolder != nil }.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: e.lib.url(".loupe/cloud/phone-moves.json").path))

        // A relaunch, a new index and a backup change nothing: it isn't uploaded again.
        try await e.relaunch(newIndex: true)
        await e.library.scanConnectedFolder(phone.id, provider: e.provider)
        try await e.backUp()
        #expect(try e.index.photo(key: "Iceland/P1")?.cloudID != nil && e.index.allPhotos().count == 1)
        #expect(e.cloudFiles() == ["Iceland/P1.jpg"])

        // Downloaded, it is an ordinary photo whose SHA-256 the backup now has.
        try await e.library.downloadOriginals(of: try e.id("Iceland/P1"), provider: e.provider)
        #expect(e.bytes("Iceland/P1.jpg") == data && e.provider.downloads == ["P1.jpg"])
        let sha = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        let row = try #require(try await UploadRow.all(e.index)["Iceland/P1.jpg"])
        #expect(row.sha256 == sha && row.isOurs && row.cloudPath == "Iceland/P1.jpg")
        await e.close()
    }

    /// A name taken in the album or in the cloud gets a number, as the backup gives them; nothing is replaced.
    @Test func takenNamesGetANumber() async throws {
        let e = try await RemovalEnv()
        try await e.connectPhone()
        try await e.addToPhone("P1.jpg", bytes: Self.content(1))
        try await e.addToPhone("P2.jpg", bytes: Self.content(2))
        _ = try await e.library.createFolder(named: "Iceland", inFolder: "", inCloud: true)
        try e.cloud.addFile("Iceland/P1.jpg", bytes: Self.content(3))  // not Loupe's
        try e.lib.addFile("Iceland/P2.jpg", bytes: Self.content(4))
        try await e.backUp()
        let ids = try ["P1", "P2"].map(e.phoneID)
        #expect(await e.library.moveConnected(ids, toAlbum: "Iceland", uploadFolder: e.cloud.root, provider: e.provider).isEmpty)
        #expect(try Data(contentsOf: e.cloud.url("Iceland/P1.jpg")) == Self.content(3))
        #expect(try Data(contentsOf: e.cloud.url("Iceland/P1 (2).jpg")) == Self.content(1))
        #expect(try e.index.photo(key: "Iceland/P1")?.cloudID != nil)
        #expect(try Data(contentsOf: e.cloud.url("Iceland/P2 (1).jpg")) == Self.content(2) && e.bytes("Iceland/P2.jpg") == Self.content(4))
        #expect(try e.index.photo(key: "Iceland/P2 (1)")?.cloudID != nil && e.index.photo(key: "Iceland/P2")?.cloudID == nil)
        #expect(try e.keys() == ["Iceland/P1", "Iceland/P2", "Iceland/P2 (1)"])
        await e.close()
    }

    /// Not in the same cloud, or not into a cloud album: nothing moves.
    @Test func onlyWithinTheSameCloudAndIntoACloudAlbum() async throws {
        let e = try await RemovalEnv()
        let phone = try await e.connectPhone()
        let source = try await e.addToPhone("P1.jpg", bytes: Self.content(1))
        _ = try await e.library.createFolder(named: "Iceland", inFolder: "", inCloud: true)
        _ = try await e.library.createFolder(named: "Trip", inFolder: "")
        let id = try e.phoneID("P1")
        #expect(await e.library.moveConnected([id], toAlbum: "Trip", uploadFolder: e.cloud.root, provider: e.provider)[id] as? CloudAlbumError == .notCloudAlbum)
        e.provider.sameCloud = false
        #expect(!e.library.canMoveConnected(from: phone.id, into: e.cloud.root, provider: e.provider))
        let errors = await e.library.moveConnected([id], toAlbum: "Iceland", uploadFolder: e.cloud.root, provider: e.provider)
        #expect(errors[id] as? CloudAlbumError == .otherCloud(phone.name))
        #expect(FileManager.default.fileExists(atPath: source.path) && e.cloudFiles().isEmpty && e.provider.downloads.isEmpty)
        #expect(try e.phoneID("P1") == id)
        // The real check: two temp folders aren't in a cloud.
        #expect(!SystemCloudProvider().isSameCloud(e.phone!.root, e.cloud.root))
        await e.close()
    }

    /// Cut off with the move written down and the file not moved, or moved and not recorded: after the relaunch the
    /// photo is in exactly one place, and nothing is lost.
    @Test(arguments: [CloudMoveStep.recorded, .moved])
    func aMoveCutOffIsSettled(_ step: CloudMoveStep) async throws {
        let e = try await RemovalEnv()
        let phone = try await e.connectPhone()
        let data = Self.content(5)
        let source = try await e.addToPhone("P1.jpg", bytes: data)
        _ = try await e.library.createFolder(named: "Iceland", inFolder: "", inCloud: true)
        try await e.backUp()
        let snapshot = RemovalEnv.Snapshot(), places = e.places, index = e.index
        await e.library.setOnCloudMoveStep { reached in
            if reached == step, !snapshot.exists { try? snapshot.take(places, index) }
        }
        _ = await e.library.moveConnected([try e.phoneID("P1")], toAlbum: "Iceland", uploadFolder: e.cloud.root, provider: e.provider)
        try await e.crash(to: snapshot) {
            #expect(FileManager.default.fileExists(atPath: e.lib.url(".loupe/cloud/phone-moves.json").path))
        }
        await e.library.scanConnectedFolder(phone.id, provider: e.provider)
        #expect(!FileManager.default.fileExists(atPath: e.lib.url(".loupe/cloud/phone-moves.json").path))
        if step == .recorded {
            #expect(FileManager.default.fileExists(atPath: source.path) && e.cloudFiles().isEmpty)
            #expect(try e.index.photo(key: "Iceland/P1") == nil && e.phoneID("P1") > 0)
            #expect(e.activity.contains(.move, .info, "An interrupted move hadn't happened: P1.jpg"))
        } else {
            #expect(try !FileManager.default.fileExists(atPath: source.path) && Data(contentsOf: e.cloud.url("Iceland/P1.jpg")) == data)
            #expect(try e.index.photo(key: "Iceland/P1")?.cloudID != nil)
            #expect(try e.index.allPhotos().filter { $0.connectedFolder != nil }.isEmpty)
            #expect(e.activity.contains(.move, .info, "An interrupted move had finished: P1.jpg → Iceland/P1.jpg"))
        }
        await e.close()
    }

    /// Into an ordinary album, a phone photo is downloaded there and kept, and the phone's folder stays its backup.
    @Test func aPhonePhotoIntoAnOrdinaryAlbumIsDownloadedThere() async throws {
        let e = try await RemovalEnv()
        let phone = try await e.connectPhone()
        let data = Self.content(9)
        let source = try await e.addToPhone("P1.jpg", bytes: data)
        _ = try await e.library.createFolder(named: "Trip", inFolder: "")
        let id = try e.phoneID("P1")
        try await e.library.downloadOriginals(of: id, provider: e.provider)
        let result = await e.library.copyToLibrary([id], keeping: true, into: "Trip")
        #expect(result.copied == 1 && result.errors.isEmpty)
        #expect(e.bytes("Trip/P1.jpg") == data && FileManager.default.fileExists(atPath: source.path))
        #expect(try e.index.photo(key: "Trip/P1")?.keepLocal == true)
        _ = try await CloudUploader(
            index: e.index, root: e.lib.root, destination: e.cloud.root, provider: e.provider, covering: [phone.id]
        ).run()
        #expect(e.cloudFiles().allSatisfy { !$0.hasSuffix(".jpg") })
        await e.close()
    }
}
