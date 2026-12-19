import Foundation
import GRDB
import Testing
import LoupeCore
import LoupeMedia
import LoupeTestSupport
import LoupeXMP
@testable import LoupeIndex

// One at a time: they copy and read whole libraries, and other suites measure time.
@Suite(.serialized) struct OriginalRemovalTests {
    /// `IMG_1.jpg` backed up, and nothing that keeps it here.
    private func env() async throws -> (RemovalEnv, Data) {
        let e = try await RemovalEnv()
        let data = try Data(contentsOf: e.lib.addJPEG("Trip/IMG_1.jpg"))
        try await e.backUp()
        return (e, data)
    }

    private func expectKept(_ e: RemovalEnv, _ data: Data, _ report: RemovalReport, sourceLocation: SourceLocation = #_sourceLocation) {
        #expect(report.photos == 0 && report.files == 0, sourceLocation: sourceLocation)
        #expect(e.bytes("Trip/IMG_1.jpg") == data, sourceLocation: sourceLocation)
        #expect(e.held().isEmpty, sourceLocation: sourceLocation)
    }

    // MARK: - Removing and bringing back

    @Test func anOriginalGoesToTheHoldingFolderAndComesBackWithoutADownload() async throws {
        let e = try await RemovalEnv()
        let jpeg = try Data(contentsOf: e.lib.addJPEG("Trip/IMG_1.jpg", width: 80, height: 60))
        let raw = try Data(contentsOf: e.lib.addFakeRaw("Trip/IMG_1.CR2"))
        try e.lib.addSidecar("Trip/IMG_1.xmp", rating: 4, tags: ["Sea"])
        try await e.backUp()
        let seen = Log()
        let report = await e.remove()
        #expect(report.photos == 1 && report.files == 2 && report.bytes == Int64(jpeg.count + raw.count) && report.problem == nil)
        #expect(e.held() == ["Trip/IMG_1.jpg": jpeg, "Trip/IMG_1.CR2": raw])
        #expect(!e.exists("Trip/IMG_1.jpg") && !e.exists("Trip/IMG_1.CR2") && e.exists("Trip/IMG_1.xmp"))
        #expect(try e.isCloudOnly("Trip/IMG_1") && e.index.photo(key: "Trip/IMG_1")?.rating == 4)
        #expect(try String(contentsOf: e.removed.appendingPathComponent("README.txt"), encoding: .utf8).contains("Quit Loupe"))
        #expect(await e.library.holdingStatus().photos == 1)

        // Neither scanned nor uploaded.
        try await e.backUp()
        #expect(try e.index.allPhotos().map(\.key) == ["Trip/IMG_1"])
        let copies = try FileManager.default.subpathsOfDirectory(atPath: e.cloud.root.path)
        #expect(copies.sorted() == ["Trip", "Trip/IMG_1.CR2", "Trip/IMG_1.jpg", "Trip/IMG_1.xmp"])

        try await e.library.downloadOriginals(of: e.id("Trip/IMG_1"), provider: e.provider)
        #expect(e.bytes("Trip/IMG_1.jpg") == jpeg && e.bytes("Trip/IMG_1.CR2") == raw)
        #expect(e.provider.downloads.isEmpty && e.held().isEmpty)
        #expect(try !e.isCloudOnly("Trip/IMG_1"))
        #expect(try await e.library.cloud.readBack().entries.isEmpty)
        #expect(try FileManager.default.contentsOfDirectory(atPath: e.removed.path).sorted() == [".clock.json", "README.txt"])
        // It stays for 30 days from now, though it is old.
        e.nextHour()
        e.day = 29
        #expect(await e.remove(days: 1).photos == 0)
        e.day = 31
        e.nextHour()
        #expect(await e.remove(days: 1).photos == 1)

        let lines = seen.lines.joined(separator: "\n")
        #expect(lines.contains("Removed 2 originals of 1 photo") && lines.contains("Put back 2 originals"))
        #expect(!lines.contains("IMG_1") && !lines.contains("/"))
    }

    @Test(arguments: [true, false]) func aDamagedCopyDoesntKeepTheOthersAway(isGone: Bool) async throws {
        let e = try await RemovalEnv()
        let jpeg = try Data(contentsOf: e.lib.addJPEG("Trip/IMG_1.jpg"))
        try e.lib.addFakeRaw("Trip/IMG_1.CR2")
        try await e.backUp()
        #expect(await e.remove().files == 2)
        e.uptime.pass(days: 8)
        #expect(await e.remove().deletedFiles == 2)
        let raw = e.cloud.url("Trip/IMG_1.CR2"), id = try e.id("Trip/IMG_1")
        if isGone { try FileManager.default.removeItem(at: raw) } else { try RemovalEnv.corrupt(raw) }

        // Not if the cloud can't be reached at all.
        e.provider.isOffline = true
        await #expect(throws: CloudOriginalError.unavailable) { try await e.library.downloadOriginals(of: id, provider: e.provider) }
        #expect(!e.exists("Trip/IMG_1.jpg"))
        e.provider.isOffline = false
        await #expect(throws: isGone ? CloudOriginalError.unavailable : .changed("IMG_1.CR2")) {
            try await e.library.downloadOriginals(of: id, provider: e.provider)
        }
        #expect(e.bytes("Trip/IMG_1.jpg") == jpeg && !e.exists("Trip/IMG_1.CR2"))
        #expect(try e.isCloudOnly("Trip/IMG_1"))
        #expect(try await e.library.cloud.readBack().entries.values.flatMap(\.files).map(\.path) == ["Trip/IMG_1.CR2"])
    }

    @Test func afterSevenDaysItIsDeletedAndCanBeDownloaded() async throws {
        let (e, data) = try await env()
        #expect(await e.remove().photos == 1)
        e.uptime.pass(days: 6.9)
        #expect(await e.remove().deletedFiles == 0)
        #expect(e.held().count == 1)
        e.uptime.pass(days: 0.2)
        let report = await e.remove()
        #expect(report.deletedFiles == 1 && report.deletedBytes == Int64(data.count) && report.problem == nil)
        #expect(e.held().isEmpty && !e.exists("Trip/IMG_1.jpg"))
        #expect(await e.library.holdingStatus() == HoldingStatus())
        try await e.relaunch(newIndex: true)
        try await e.library.downloadOriginals(of: e.id("Trip/IMG_1"), provider: e.provider)
        #expect(e.bytes("Trip/IMG_1.jpg") == data && e.provider.downloads == ["IMG_1.jpg"])
    }

    @Test func leavingSoonShowsWhatWaitsInTheHoldingFolder() async throws {
        let (e, _) = try await env()
        #expect(e.library.heldEntryIDs().isEmpty)
        #expect(await e.remove().photos == 1)
        let entries = e.library.heldEntryIDs()
        #expect(entries.count == 1)
        #expect(try e.index.sections(for: PhotoQuery(scope: .leavingSoon(entries))).flatMap(\.photoIDs) == [e.id("Trip/IMG_1")])
        e.uptime.pass(days: 7.1)
        #expect(await e.remove().deletedFiles == 1)
        #expect(e.library.heldEntryIDs().isEmpty)  // gone for good: only in the cloud now
    }

    @Test func putAllBackReturnsEverythingWhereItBelongsNow() async throws {
        let e = try await RemovalEnv()
        let a = try Data(contentsOf: e.lib.addJPEG("A/IMG_1.jpg"))
        let b = try Data(contentsOf: e.lib.addJPEG("B/IMG_1.jpg", width: 70))
        let c = try Data(contentsOf: e.lib.addJPEG("IMG_3.jpg", width: 71))
        try await e.backUp()
        #expect(await e.remove().photos == 3)
        #expect(await e.library.move([try e.id("A/IMG_1")], toFolder: "").isEmpty)
        #expect(try await e.library.renameFolder("B", to: "C") == "C")
        let other = try Data(contentsOf: e.lib.addJPEG("IMG_3.jpg", width: 99))  // took its name
        let result = await e.library.putAllBack()
        #expect(result.files == 3 && result.failed == 0 && e.held().isEmpty)
        #expect(e.bytes("IMG_1.jpg") == a && e.bytes("C/IMG_1.jpg") == b)
        #expect(e.bytes("IMG_3.jpg") == other && e.bytes("IMG_3 (1).jpg") == c)
        #expect(try await e.library.cloud.readBack().entries.isEmpty)
        #expect(try e.index.cloudOnlyCount().photos == 0)
        #expect(await e.remove().photos == 0)  // not at once again
    }

    @Test func aHeldPhotoThatIsMovedKeepsItsCloudFileUntilItIsDeleted() async throws {
        let (e, data) = try await env()
        try FileManager.default.createDirectory(at: e.lib.url("Sea"), withIntermediateDirectories: true)
        #expect(await e.remove().photos == 1)
        #expect(await e.library.move([try e.id("Trip/IMG_1")], toFolder: "Sea").isEmpty)
        // The holding folder's record leads to the cloud's copy where it is.
        #expect(FileManager.default.fileExists(atPath: e.cloud.url("Trip/IMG_1.jpg").path))
        e.uptime.pass(days: 8)
        let report = await e.remove()
        #expect(report.deletedFiles == 1 && report.problem == nil && e.held().isEmpty)
        // Then it follows the next move.
        #expect(await e.library.move([try e.id("Sea/IMG_1")], toFolder: "").isEmpty)
        #expect(FileManager.default.fileExists(atPath: e.cloud.url("IMG_1.jpg").path))
        #expect(!FileManager.default.fileExists(atPath: e.cloud.url("Trip").path))
        try await e.library.downloadOriginals(of: e.id("IMG_1"), provider: e.provider)
        #expect(e.bytes("IMG_1.jpg") == data && e.provider.downloads == ["IMG_1.jpg"])
    }

    @Test func aMovedCopyCountsOnlyOnceTheCloudConfirmsItAgain() async throws {
        let (e, data) = try await env()
        try e.lib.addJPEG("Sea/IMG_1.jpg", width: 50)  // the moved photo gets another name
        try await e.backUp()
        e.provider.notUploaded = ["IMG_1 (1).jpg"]
        #expect(await e.library.move([try e.id("Trip/IMG_1")], toFolder: "Sea").isEmpty)
        try await e.backUp()
        #expect(FileManager.default.fileExists(atPath: e.cloud.url("Sea/IMG_1 (1).jpg").path))
        #expect(!FileManager.default.fileExists(atPath: e.cloud.url("Trip").path))
        let record = try #require(try await UploadRow.all(e.index)["Sea/IMG_1 (1).jpg"])
        #expect(record.cloudPath == "Sea/IMG_1 (1).jpg" && record.confirmedAt == nil)
        let id = try e.id("Sea/IMG_1 (1)")
        e.nextHour()
        #expect(await e.remove(only: [id]).photos == 0)
        #expect(e.bytes("Sea/IMG_1 (1).jpg") == data && e.held().isEmpty)

        e.provider.notUploaded = []
        try await e.backUp()
        e.nextHour()
        #expect(await e.remove(only: [id]).photos == 1)
        #expect(e.held() == ["Sea/IMG_1 (1).jpg": data])
    }

    @Test func deletingForGoodTakesTheHeldOriginalToTheTrash() async throws {
        let (e, data) = try await env()
        await e.remove()
        #expect(await e.library.delete([try e.id("Trip/IMG_1")]).isEmpty)
        #expect(await e.library.deletePermanently([try e.id("Recently Deleted/IMG_1")]).isEmpty)
        #expect(e.held().isEmpty)
        let trash = e.support.appendingPathComponent("trash")
        let files = try FileManager.default.contentsOfDirectory(at: trash, includingPropertiesForKeys: nil)
        #expect(try files.map { try Data(contentsOf: $0) } == [data])
        try await e.relaunch()
        #expect(try e.index.allPhotos().isEmpty)
    }

    @Test func staleFinderTagsDontComeBackWithTheFile() async throws {
        var registry = FeatureRegistry()
        let store = RemovalTags()
        registry.metadataStores = [store]
        let e = try await RemovalEnv(registry: registry)
        let url = try e.lib.addJPEG("IMG_1.jpg")
        try e.lib.addSidecar("IMG_1.xmp", tags: ["Sea", "Sun"])
        try await e.backUp()
        #expect(store.tags(url) == ["Sea", "Sun"])
        #expect(await e.remove().photos == 1)
        let id = try e.id("IMG_1")
        #expect(await e.library.apply([.removeTag("Sea")], to: [id]).isEmpty)
        await e.library.putAllBack()
        #expect(try e.index.metadata(ofPhoto: id).tags == ["Sun"])
        #expect(store.tags(url) == ["Sun"])
    }

    @Test func theActivityLogSaysWhatWasDeletedAndWhyItStopped() async throws {
        let seen = Log()
        let (e, _) = try await env()
        await e.remove()
        e.uptime.pass(days: 8)
        #expect(await e.remove().deletedFiles == 1)
        let (other, _) = try await env()
        await other.remove()
        try await Self.apply(.missing, other)
        other.uptime.pass(days: 8)
        #expect(await other.remove().problem == .notInCloud)
        let lines = seen.lines
        #expect(lines.contains { $0.hasPrefix("Deleted 1 original (") && $0.contains("after 7 days") })
        #expect(lines.contains { $0.hasPrefix("Put back 1 original instead of deleting") })
        #expect(lines.contains { $0.hasPrefix("Free up space was stopped. The cloud's copy") })
        #expect(lines.allSatisfy { !$0.contains("IMG_") && !$0.contains(e.lib.root.path) && !$0.contains(e.cloud.root.path) })
    }

    // MARK: - What stays

    @Test func everyReasonToKeepAPhotoKeepsIt() async throws {
        let e = try await RemovalEnv()
        for name in ["favorite", "marked", "edited", "edited-edited", "lightcraft", "broken", "legacy", "free"] { try e.lib.addJPEG("\(name).jpg") }
        try e.lib.addJPEG("deleted.jpg", width: 55)
        try e.lib.addFile("broken.xmp", bytes: Data("<x".utf8))
        try e.lib.addSidecar("legacy.jpg.xmp")
        try await e.backUp()
        #expect(await e.library.apply([.setFavorite(true)], to: [try e.id("favorite")]).isEmpty)
        #expect(await e.library.apply([.setKeepLocal(true)], to: [try e.id("marked")]).isEmpty)
        let edited = try e.id("lightcraft")
        try await e.index.dbPool.write { try $0.execute(sql: "UPDATE photo SET hasLightCraftEdits = 1 WHERE id = ?", arguments: [edited]) }
        #expect(await e.library.delete([try e.id("deleted")]).isEmpty)
        #expect(await e.remove().photos == 1)
        #expect(Set(e.held().keys) == ["free.jpg"])
    }

    /// With a setting off, favorites or edited photos go like any other, all their files together; nothing else changes.
    @Test(arguments: [KeepRule.Choices(), .init(favorites: false), .init(edited: false), .init(favorites: false, edited: false)])
    func favoritesAndEditedPhotosStayAsTheSettingsSay(_ keeping: KeepRule.Choices) async throws {
        let e = try await RemovalEnv()
        for name in ["favorite", "marked", "edited", "edited-edited", "lightcraft", "both", "legacy", "free"] { try e.lib.addJPEG("\(name).jpg") }
        try e.lib.addJPEG("deleted.jpg", width: 55)
        try e.lib.addSidecar("legacy.jpg.xmp")
        try await e.backUp()
        #expect(await e.library.apply([.setFavorite(true)], to: [try e.id("favorite"), try e.id("both"), try e.id("deleted")]).isEmpty)
        #expect(await e.library.apply([.setKeepLocal(true)], to: [try e.id("marked")]).isEmpty)
        for name in ["lightcraft", "both"] {
            let id = try e.id(name)
            try await e.index.dbPool.write { try $0.execute(sql: "UPDATE photo SET hasLightCraftEdits = 1 WHERE id = ?", arguments: [id]) }
        }
        #expect(await e.library.delete([try e.id("deleted")]).isEmpty)
        var going: Set<String> = ["free.jpg"]
        if !keeping.favorites { going.insert("favorite.jpg") }
        if !keeping.edited { going.formUnion(["edited.jpg", "edited-edited.jpg", "lightcraft.jpg"]) }
        if !keeping.favorites && !keeping.edited { going.insert("both.jpg") }
        let savings = try e.index.cloudSavings(
            folder: e.folder, days: 30, keeping: keeping, root: e.lib.root, now: Date().addingTimeInterval(e.day * 86400)) { _ in .distantPast }
        #expect(savings.photos == going.count - (keeping.edited ? 0 : 1))  // edited and its version are one photo
        await e.remove(keeping: keeping)
        #expect(Set(e.held().keys) == going)
        // Keep Only in Cloud: the same.
        let rest = try e.index.allPhotos().filter { $0.cloudID == nil }.compactMap(\.id)
        e.nextHour()
        let report = await e.remove(only: rest, keeping: keeping)
        #expect(report.photos == 0 && Set(e.held().keys) == going)
        #expect(report.kept[.favorite] == (keeping.favorites ? 3 : nil))  // with the deleted one
    }

    /// Turned on again, held ones go back instead of being deleted, and those only in the cloud are wanted here again.
    @Test func favoritesComeBackWhenTheSettingIsOnAgain() async throws {
        let (e, data) = try await env()
        let id = try e.id("Trip/IMG_1")
        #expect(await e.library.apply([.setFavorite(true)], to: [id]).isEmpty)
        let off = KeepRule.Choices(favorites: false)
        expectKept(e, data, await e.remove())
        e.nextHour()
        #expect(await e.remove(keeping: off).photos == 1)
        #expect(try e.index.cloudOnlyPhotos(wanted: off).isEmpty && e.index.cloudOnlyPhotos(wanted: KeepRule.Choices()) == [id])
        e.uptime.pass(days: 8)
        let report = await e.remove()
        #expect(report.returnedFiles == 1 && report.deletedFiles == 0 && e.bytes("Trip/IMG_1.jpg") == data)
        // Off, it is deleted after its 7 days.
        e.nextHour()
        #expect(await e.remove(keeping: off).photos == 1)
        e.uptime.pass(days: 8)
        #expect(await e.remove(keeping: off).deletedFiles == 1)
        #expect(try e.index.cloudOnlyPhotos(wanted: KeepRule.Choices()) == [id])
        try await e.library.downloadOriginals(of: id, provider: e.provider)
        #expect(e.bytes("Trip/IMG_1.jpg") == data)
    }

    /// A favorite that leaves takes its copy in the Favorites folder with it, or no space would be freed; the copy comes back
    /// with the original. A copy that differs from the cloud's stays, and nothing is ever written where the original was.
    @Test func theFavoritesFolderFollowsAFavoriteThatLeaves() async throws {
        let (e, data) = try await env()
        let id = try e.id("Trip/IMG_1"), off = KeepRule.Choices(favorites: false)
        #expect(await e.library.apply([.setFavorite(true)], to: [id]).isEmpty)
        let favorites = FavoritesFolder(index: e.index, root: e.lib.root)
        _ = try favorites.sync()
        #expect(e.bytes("Favorites/IMG_1.jpg") == data)
        #expect(await e.remove(only: [id], keeping: off).photos == 1)
        _ = try favorites.sync()
        #expect(!e.exists("Favorites/IMG_1.jpg") && e.exists("Favorites/IMG_1.xmp") && !e.exists("Trip/IMG_1.jpg"))
        try await e.library.downloadOriginals(of: id, provider: e.provider)
        _ = try favorites.sync()
        #expect(e.bytes("Favorites/IMG_1.jpg") == data && e.bytes("Trip/IMG_1.jpg") == data)

        // A copy that isn't what the cloud has (the original changed since it was made) stays; edited in the folder after the
        // original left, it is never put where the original was.
        let changed = try Data(contentsOf: e.lib.addJPEG("Trip/IMG_1.jpg", width: 60))
        try await e.backUp()
        e.nextHour()
        #expect(await e.remove(only: [id], keeping: off).photos == 1)
        _ = try favorites.sync()
        #expect(e.bytes("Favorites/IMG_1.jpg") == data)
        let edit = Data("edited in another app".utf8)
        try edit.write(to: e.lib.url("Favorites/IMG_1.jpg"))
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(10)], ofItemAtPath: e.lib.url("Favorites/IMG_1.jpg").path)
        for _ in 0..<2 { _ = try favorites.sync() }
        #expect(e.bytes("Favorites/IMG_1.jpg") == edit && !e.exists("Trip/IMG_1.jpg"))
        #expect(await e.library.putAllBack().failed == 0)
        #expect(e.bytes("Trip/IMG_1.jpg") == changed)
    }

    /// A photo whose edited version is only in the cloud, while its original is here; then a new file takes the edit's name.
    /// The edit the cloud has must still be in the library, under a free name, and come back.
    @Test func aNewFileInTheNameOfAnEditOnlyInTheCloud() async throws {
        let (e, data) = try await env()
        let edit = try Data(contentsOf: e.lib.addJPEG("Trip/IMG_1-edited.jpg", width: 50))
        try await e.backUp()
        let off = KeepRule.Choices(edited: false)
        #expect(await e.remove(keeping: off).files == 2)
        // The original is taken back by hand; the edit stays in the holding folder, and after its days is deleted.
        let held = try #require(e.library.holding.all().first)
        let file = try #require(held.present.first { $0.path == "Trip/IMG_1.jpg" })
        try FileManager.default.moveItem(at: held.url(of: file), to: e.lib.url("Trip/IMG_1.jpg"))
        _ = await e.library.initialSync()
        e.uptime.pass(days: 8)
        #expect(await e.remove(keeping: off).deletedFiles == 1)
        #expect(e.bytes("Trip/IMG_1.jpg") == data && !e.exists("Trip/IMG_1-edited.jpg"))
        // Another app saves a new edit under that name.
        let new = try Data(contentsOf: e.lib.addJPEG("Trip/IMG_1-edited.jpg", width: 60))
        _ = await e.library.initialSync()
        _ = await e.library.initialSync()
        #expect(e.bytes("Trip/IMG_1-edited.jpg") == new)
        // The cloud's edit is a photo of its own now, under a free name.
        #expect(try e.index.allPhotos().map(\.key).sorted() == ["Trip/IMG_1", "Trip/IMG_1 (1)-edited"])
        for id in try e.index.cloudOnlyPhotos() { try await e.library.downloadOriginals(of: id, provider: e.provider) }
        #expect(e.bytes("Trip/IMG_1 (1)-edited.jpg") == edit, "the edit the cloud has came back")
        #expect(e.inLibrary().isSuperset(of: [data, new]))
    }

    @Test func editedPhotosAreWantedHereOnlyWhileTheSettingSaysSo() async throws {
        let (e, data) = try await env()
        let edit = try Data(contentsOf: e.lib.addJPEG("Trip/IMG_1-edited.jpg", width: 50))
        try await e.backUp()
        let id = try e.id("Trip/IMG_1"), off = KeepRule.Choices(edited: false)
        #expect(await e.remove(keeping: off).files == 2)
        #expect(e.held() == ["Trip/IMG_1.jpg": data, "Trip/IMG_1-edited.jpg": edit])
        #expect(try e.index.cloudOnlyPhotos(wanted: off).isEmpty && e.index.cloudOnlyPhotos(wanted: KeepRule.Choices()) == [id])
        #expect(try e.index.staysAnyway(among: [id], KeepRule.Choices()) == [id: .edited])
        #expect(try e.index.staysAnyway(among: [id], off).isEmpty)
        e.uptime.pass(days: 8)
        #expect(await e.remove().returnedFiles == 2)
        #expect(e.bytes("Trip/IMG_1.jpg") == data && e.bytes("Trip/IMG_1-edited.jpg") == edit)
    }

    /// Remove older photos automatically off: only chosen photos go, and the holding folder is still emptied.
    @Test func withoutRemovingOldPhotosOnlyChosenOnesGo() async throws {
        let (e, data) = try await env()
        let other = try Data(contentsOf: e.lib.addJPEG("Trip/IMG_2.jpg", width: 50))
        try await e.backUp()
        let report = await e.remove(removingOld: false)
        #expect(report.photos == 0 && report.block == nil && report.problem == nil && e.held().isEmpty)
        #expect(await e.remove(only: [try e.id("Trip/IMG_2")], removingOld: false).photos == 1)
        #expect(e.held() == ["Trip/IMG_2.jpg": other] && e.bytes("Trip/IMG_1.jpg") == data)
        e.uptime.pass(days: 8)
        #expect(await e.remove(removingOld: false).deletedFiles == 1)
        #expect(e.held().isEmpty && e.bytes("Trip/IMG_1.jpg") == data)
        // On, the old one goes too.
        e.nextHour()
        #expect(await e.remove(removingOld: true).photos == 1)
        #expect(e.held() == ["Trip/IMG_1.jpg": data])
    }

    @Test func takenOrAddedRecently() async throws {
        let (e, data) = try await env()
        e.day = 29
        expectKept(e, data, await e.remove())
        // Keep Only in Cloud asks for everything but the age.
        let id = try e.id("Trip/IMG_1")
        #expect(await e.library.apply([.setFavorite(true)], to: [id]).isEmpty)
        let report = await e.remove(only: [id])
        #expect(report.kept == [.favorite: 1])
        expectKept(e, data, report)
        #expect(await e.library.apply([.setFavorite(false)], to: [id]).isEmpty)
        #expect(await e.remove(only: [id]).photos == 1)
        #expect(e.held() == ["Trip/IMG_1.jpg": data])
    }

    @Test func aPhotoThatIsOpenStays() async throws {
        let (e, data) = try await env()
        let id = try e.id("Trip/IMG_1")
        expectKept(e, data, await e.remove { [id] })
        e.nextHour()
        expectKept(e, data, await e.remove { nil })
    }

    @Test func whatTheIndexDoesntKnowYet() async throws {
        // A favorite, set by another app a moment ago.
        do {
            let (e, data) = try await env()
            let xmp = e.lib.url("Trip/IMG_1.xmp")
            _ = await AtStep(e.library, .previewMade) {
                try? Data("<x:xmpmeta xmlns:x=\"adobe:ns:meta/\"/>".utf8).write(to: xmp)
            }
            let report = await e.remove()
            #expect(report.skipped == 1)
            expectKept(e, data, report)
        }
        // An edit just saved next to it.
        do {
            let (e, data) = try await env()
            let edit = e.lib.url("Trip/IMG_1-edited.jpg")
            _ = await AtStep(e.library, .previewMade) { try? data.write(to: edit) }
            expectKept(e, data, await e.remove())
        }
        // Locked in Finder.
        do {
            let (e, data) = try await env()
            chflags(e.lib.url("Trip/IMG_1.jpg").path, UInt32(UF_IMMUTABLE))
            defer { chflags(e.lib.url("Trip/IMG_1.jpg").path, 0) }
            let report = await e.remove()
            #expect(report.problem == nil && report.skipped == 1)
            expectKept(e, data, report)
        }
    }

    @Test func withoutAPreviewItStays() async throws {
        let e = try await RemovalEnv()
        try e.lib.addFakeRaw("IMG_1.CR2")
        try await e.backUp()
        let report = await e.remove()
        #expect(report.skipped == 1 && report.photos == 0 && report.problem == nil && e.exists("IMG_1.CR2"))
    }

    // MARK: - The cloud

    enum CloudFault: CaseIterable { case missing, size, time, notUploaded, notConfirmed }

    @Test(arguments: CloudFault.allCases)
    func withoutASafeCopyItStays(_ fault: CloudFault) async throws {
        let (e, data) = try await env()
        try await Self.apply(fault, e)
        let report = await e.remove()
        #expect(report.problem == nil)
        expectKept(e, data, report)
    }

    private static func apply(_ fault: CloudFault, _ e: RemovalEnv) async throws {
        let copy = e.cloud.url("Trip/IMG_1.jpg")
        switch fault {
        case .missing: try FileManager.default.removeItem(at: copy)
        case .size:
            let time = try FileManager.default.attributesOfItem(atPath: copy.path)[.modificationDate] as! Date
            try Data("short".utf8).write(to: copy)
            try FileManager.default.setAttributes([.modificationDate: time], ofItemAtPath: copy.path)
        case .time: try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1e9)], ofItemAtPath: copy.path)
        case .notUploaded: e.provider.notUploaded = ["IMG_1.jpg"]
        case .notConfirmed: try await e.index.dbPool.write { try $0.execute(sql: "UPDATE upload_state SET confirmedAt = NULL") }
        }
    }

    @Test func aFileWithOtherContentThanItsBackupTurnsItOff() async throws {
        let e = try await RemovalEnv()
        let url = try e.lib.addFile("Trip/IMG_1.jpg", bytes: Self.jpeg(1))
        try await e.backUp()
        try RemovalEnv.corrupt(url)
        let data = try Data(contentsOf: url)
        let report = await e.remove()
        #expect(report.problem == .contentDiffers)
        expectKept(e, data, report)
        e.nextHour()
        let again = await e.remove()  // one such photo doesn't stop the others for ever
        #expect(again.problem == nil)
        expectKept(e, data, again)
    }

    @Test func aCopyThatWasOnlyFoundIsReadOnce() async throws {
        let (e, data) = try await env()
        try await e.relaunch(newIndex: true)
        try await e.backUp()
        let row = try #require(try e.library.uploadRecord(of: "Trip/IMG_1.jpg", inFolder: e.folder))
        #expect(row["isOurs"] == false && row["sha256"] == nil as String?)
        let size = Int64(data.count)

        var limits = RemovalLimits()
        limits.readBytes = size - 1
        expectKept(e, data, await e.remove(limits: limits))
        e.nextHour()
        e.provider.free = 1000
        expectKept(e, data, await e.remove())
        e.provider.free = nil
        e.nextHour()
        e.provider.isOffline = true
        expectKept(e, data, await e.remove())
        e.provider.isOffline = false
        e.nextHour()
        // Proven, but something else keeps it: it isn't read again later.
        let id = try e.id("Trip/IMG_1"), reads = e.provider.downloads.count
        expectKept(e, data, await e.remove { [id] })
        #expect(e.provider.downloads.count == reads + 1)
        e.nextHour()
        #expect(await e.remove().photos == 1)
        #expect(e.provider.downloads.count == reads + 1)
        #expect(try FileManager.default.contentsOfDirectory(atPath: e.lib.url(".loupe/cloud/downloads").path).isEmpty)
    }

    @Test func aFoundCopyWithOtherContentIsNoBackup() async throws {
        let (e, data) = try await env()
        try RemovalEnv.corrupt(e.cloud.url("Trip/IMG_1.jpg"))
        try await e.relaunch(newIndex: true)
        try await e.backUp()
        let report = await e.remove()
        #expect(report.problem == .contentDiffers)
        expectKept(e, data, report)
        #expect(try e.index.cloudStates(ids: [e.id("Trip/IMG_1")], folder: e.folder).values.first != .inCloud)
        e.nextHour()
        expectKept(e, data, await e.remove())
    }

    @Test func readingStopsAtItsLimit() async throws {
        let e = try await RemovalEnv()
        var size: Int64 = 0
        for n in 1...4 { size = Int64(try Data(contentsOf: e.lib.addFile("IMG_\(n).jpg", bytes: try Self.jpeg(n))).count) }
        try await e.backUp()
        try await e.relaunch(newIndex: true)
        try await e.backUp()
        var limits = RemovalLimits()
        limits.readBytes = size * 2 + size / 2
        let report = await e.remove(limits: limits)
        #expect(e.provider.downloads.count == 2 && report.photos == 2 && report.unproven == 2 && report.hasMore)
        e.nextHour()
        #expect(await e.remove(limits: limits).photos == 2)
    }

    /// The same size for each number.
    private static func jpeg(_ n: Int) throws -> Data {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("loupe-\(UUID().uuidString).jpg")
        defer { try? FileManager.default.removeItem(at: url) }
        try TestImages.makeJPEG(at: url, width: 40, height: 30)
        return try Data(contentsOf: url) + Data("\(n)".utf8)
    }

    // MARK: - Before a run

    @Test func nothingHappensUnlessEverythingIsInOrder() async throws {
        let (e, data) = try await env()
        func expectBlock(_ block: RemovalBlock, _ report: RemovalReport, sourceLocation: SourceLocation = #_sourceLocation) {
            #expect(report.block == block, sourceLocation: sourceLocation)
            expectKept(e, data, report, sourceLocation: sourceLocation)
        }
        expectBlock(.backupUnfinished, await e.remove(finished: false))
        e.provider.tracks = false
        expectBlock(.cannotConfirm, await e.remove())
        e.provider.tracks = true
        let away = e.cloud.root.appendingPathExtension("away")
        try FileManager.default.moveItem(at: e.cloud.root, to: away)
        expectBlock(.folderUnavailable, await e.remove())
        try FileManager.default.moveItem(at: away, to: e.cloud.root)

        let unscanned = try CloudEnv.open(e.lib, e.support)
        expectBlock(.notReady, await unscanned.removeOriginals(
            inCloudFolder: e.cloud.root, days: 30, backupFinished: true, provider: e.provider))

        try FileManager.default.createDirectory(at: e.manifest.deletingLastPathComponent(), withIntermediateDirectories: true)
        for text in ["{", "{\"version\":2,\"photos\":[]}", "{\"version\":1,\"photos\":[{\"id\":\"x\"}]}"] {
            try Data(text.utf8).write(to: e.manifest)
            expectBlock(.listUnusable, await e.remove())
            try FileManager.default.removeItem(at: e.manifest)
        }
        try await e.relaunch()
        #expect(await e.remove().photos == 1)
    }

    @Test func originalsInAnotherFolderEndIt() async throws {
        let (e, _) = try await env()
        #expect(await e.remove().photos == 1)
        let data = try Data(contentsOf: e.lib.addJPEG("IMG_2.jpg", width: 66))
        let other = try TestLibrary()
        _ = await e.library.initialSync()
        _ = try await CloudUploader(index: e.index, root: e.lib.root, destination: other.root, provider: e.provider).run()
        e.nextHour()
        let report = await e.library.removeOriginals(
            inCloudFolder: other.root, days: 30, backupFinished: true, provider: e.provider, now: Date().addingTimeInterval(60 * 86400))
        #expect(report.block == .otherFolder && e.bytes("IMG_2.jpg") == data)
    }

    @Test func aManifestThatCantBeWrittenRemovesNothing() async throws {
        let (e, data) = try await env()
        let folder = e.manifest.deletingLastPathComponent()
        _ = await AtStep(e.library, .checked) { chmod(folder.path, 0o555) }
        defer { chmod(folder.path, 0o755) }
        let report = await e.remove()
        #expect(report.block == .listUnusable)
        expectKept(e, data, report)
    }

    // MARK: - Changes in between

    @Test(arguments: [CloudFault.missing, .size, .time, .notUploaded])
    func theCloudChangesItsAnswerRightBefore(_ fault: CloudFault) async throws {
        let (e, data) = try await env()
        let box = Box(e)
        _ = await AtStep(e.library, .recorded) { try? await Self.apply(fault, box.value) }
        let report = await e.remove()
        #expect(report.problem == .notInCloud)
        expectKept(e, data, report)
        #expect(try await e.library.cloud.readBack().entries.isEmpty)
        #expect(try !e.isCloudOnly("Trip/IMG_1"))
    }

    @Test func aFileEditedInBetweenStays() async throws {
        for (step, isSave) in [RemovalStep.previewMade, .listed, .recorded].flatMap({ [($0, false), ($0, true)] }) {
            let (e, _) = try await env()
            let url = e.lib.url("Trip/IMG_1.jpg")
            _ = await AtStep(e.library, step) {
                if isSave { try? Self.jpeg(2).write(to: url) } else { try? RemovalEnv.corrupt(url) }  // same size and time
            }
            let report = await e.remove()
            #expect(report.photos == 0 && e.held().isEmpty)
            #expect(report.problem == (step == .previewMade ? nil : .moveFailed))
            #expect(e.exists("Trip/IMG_1.jpg"))
            // The photo is the edited one, not that and the one before.
            await e.library.setSettleDelay(0)
            _ = await e.library.initialSync()
            #expect(try e.index.allPhotos().map(\.key) == ["Trip/IMG_1"])
        }
    }

    @Test func allFilesOfAPhotoGoOrNone() async throws {
        let e = try await RemovalEnv()
        let jpeg = try Data(contentsOf: e.lib.addJPEG("IMG_1.jpg")), raw = try Data(contentsOf: e.lib.addFakeRaw("IMG_1.CR2"))
        try await e.backUp()
        let provider = e.provider
        _ = await AtStep(e.library, .moved) { provider.notUploaded = ["IMG_1.CR2"] }  // the RAW goes last
        let report = await e.remove()
        #expect(report.problem == .notInCloud && report.photos == 0 && e.held().isEmpty)
        #expect(e.bytes("IMG_1.jpg") == jpeg && e.bytes("IMG_1.CR2") == raw)
        #expect(try !e.isCloudOnly("IMG_1"))
    }

    @Test func theListIsGoneRightBefore() async throws {
        let (e, data) = try await env()
        let manifest = e.manifest
        _ = await AtStep(e.library, .recorded) { try? FileManager.default.removeItem(at: manifest) }
        let report = await e.remove()
        #expect(report.problem == .notListed)
        expectKept(e, data, report)
    }

    // MARK: - Crashes

    @Test(arguments: [RemovalStep.previewMade, .checked, .listed, .recorded, .moved, .finished, .scanned], [0, 1, 2])
    func aCrashWhileRemoving(_ step: RemovalStep, _ nth: Int) async throws {
        for newIndex in [false, true] {
            let e = try await RemovalEnv()
            let originals = try [
                Data(contentsOf: e.lib.addJPEG("A/IMG_1.jpg")), Data(contentsOf: e.lib.addFakeRaw("A/IMG_1.CR2")),
                Data(contentsOf: e.lib.addJPEG("IMG_2.jpg", width: 70)),
            ]
            try await e.backUp()
            let snapshot = RemovalEnv.Snapshot(), places = e.places, index = e.index
            _ = await AtStep(e.library, step, skipping: nth) { try? snapshot.take(places, index) }
            #expect(await e.remove().photos == 2)
            guard snapshot.exists else { continue }  // fewer such steps
            try await e.crash(to: snapshot, newIndex: newIndex) { #expect(e.lost(originals) == 0) }
            #expect(e.lost(originals) == 0)

            // Each photo is whole in one place, and everybody knows where.
            let held = e.held()
            #expect([0, 2].contains(held.keys.filter { $0.hasPrefix("A/") }.count))
            #expect(try e.index.allPhotos().map(\.key).sorted() == ["A/IMG_1", "IMG_2"])
            #expect(try e.isCloudOnly("A/IMG_1") == (held["A/IMG_1.jpg"] != nil) && e.isCloudOnly("IMG_2") == (held["IMG_2.jpg"] != nil))
            #expect(await e.library.cloud.all().count == e.library.holding.all().count)
            #expect(e.library.holding.all().allSatisfy { $0.photo.countedFrom != nil })
            let previews = (try? FileManager.default.contentsOfDirectory(atPath: e.lib.url(".loupe/cloud/previews").path)) ?? []
            #expect(previews.count == e.library.holding.all().count)

            // And it goes on as if nothing had been.
            if !newIndex {
                e.nextHour()
                await e.remove()
                #expect(e.held().count == 3)
            }
            await e.library.putAllBack()
            #expect(e.inLibrary().isSuperset(of: originals) && e.held().isEmpty)
        }
    }

    @Test(arguments: [RemovalStep.deleting, .deleted, .forgotten], [0, 1])
    func aCrashWhileDeleting(_ step: RemovalStep, _ nth: Int) async throws {
        let e = try await RemovalEnv()
        let originals = try [Data(contentsOf: e.lib.addJPEG("A/IMG_1.jpg")), Data(contentsOf: e.lib.addFakeRaw("A/IMG_1.CR2"))]
        try await e.backUp()
        #expect(await e.remove().files == 2)
        e.uptime.pass(days: 8)
        let snapshot = RemovalEnv.Snapshot(), places = e.places, index = e.index
        _ = await AtStep(e.library, step, skipping: nth) { try? snapshot.take(places, index) }
        #expect(await e.remove().deletedFiles == 2)
        guard snapshot.exists else { return }
        try await e.crash(to: snapshot) { #expect(e.lost(originals) == 0) }
        #expect(e.lost(originals) == 0)
        e.nextHour()
        #expect(await e.remove().problem == nil)
        #expect(e.held().isEmpty && e.library.holding.all().isEmpty)
        try await e.library.downloadOriginals(of: e.id("A/IMG_1"), provider: e.provider)
        #expect(e.inLibrary().isSuperset(of: originals))
    }

    @Test(arguments: [RemovalStep.returning, .returned, .unlisted], [0, 1])
    func aCrashWhilePuttingBack(_ step: RemovalStep, _ nth: Int) async throws {
        let e = try await RemovalEnv()
        let originals = try [Data(contentsOf: e.lib.addJPEG("A/IMG_1.jpg")), Data(contentsOf: e.lib.addFakeRaw("A/IMG_1.CR2"))]
        try await e.backUp()
        #expect(await e.remove().files == 2)
        let snapshot = RemovalEnv.Snapshot(), places = e.places, index = e.index
        _ = await AtStep(e.library, step, skipping: nth) { try? snapshot.take(places, index) }
        #expect(await e.library.putAllBack().files == 2)
        #expect(snapshot.exists)
        try await e.crash(to: snapshot) { #expect(e.lost(originals) == 0) }
        #expect(e.lost(originals) == 0)
        await e.library.putAllBack()
        #expect(e.inLibrary().isSuperset(of: originals) && e.held().isEmpty)
        #expect(try !e.isCloudOnly("A/IMG_1"))
    }

    // MARK: - Limits

    @Test func theLimitsOfAnHour() async throws {
        let e = try await RemovalEnv()
        for n in 1...5 { try e.lib.addFile("IMG_\(n).jpg", bytes: Self.jpeg(n)) }
        let size = Int64(try Self.jpeg(1).count)
        try await e.backUp()
        var limits = RemovalLimits()
        limits.photos = 2
        limits.batch = 1
        let first = await e.remove(limits: limits)
        #expect(first.photos == 2 && first.hasMore)
        #expect(await e.remove(limits: limits).block == .tooSoon)
        // A selection in the same hour has nothing left either.
        #expect(await e.remove(only: try e.index.allPhotos().compactMap(\.id), limits: limits).photos == 0)
        e.uptime.reboot(upFor: 3)  // not known to be an hour
        #expect(await e.remove(limits: limits).block == .tooSoon)
        e.nextHour()
        limits.photos = 200
        limits.bytes = size + size / 2
        #expect(await e.remove(limits: limits).photos == 1)
        e.nextHour()
        limits.bytes = size - 1
        #expect(await e.remove(limits: limits).photos == 0)
        #expect(e.held().count == 3)
    }

    @Test func threeInARowThatArentConfirmedEndIt() async throws {
        let e = try await RemovalEnv()
        for n in 1...5 { try e.lib.addJPEG("IMG_\(n).jpg", width: 40 + n) }
        try await e.backUp()
        e.provider.notUploaded = ["*"]
        let report = await e.remove()
        #expect(report.unconfirmed == 3 && report.photos == 0 && report.problem == nil && e.held().isEmpty)
    }

    // MARK: - The seven days

    @Test func theClockCanOnlyMakeItLonger() async throws {
        let (e, _) = try await env()
        await e.remove()
        // The Mac's date is far ahead: nothing is deleted.
        e.day = 5000
        e.nextHour()
        #expect(await e.remove().deletedFiles == 0)
        // Off, or running before anybody looked: not counted.
        e.uptime.reboot(upFor: 30)
        #expect(await e.remove().deletedFiles == 0)
        e.uptime.pass(days: 3)
        #expect(await e.library.holdingStatus().first > 3.9 * 86400)
        // The clock's file is lost: it starts again.
        try FileManager.default.removeItem(at: e.removed.appendingPathComponent(".clock.json"))
        e.uptime.pass(days: 6.5)
        #expect(await e.remove().deletedFiles == 0)
        e.uptime.pass(days: 6.5)
        #expect(await e.remove().deletedFiles == 0)
        e.day = -5000  // and the date far back doesn't matter either
        e.uptime.pass(days: 0.6)
        #expect(await e.remove().deletedFiles == 1)
    }

    @Test(arguments: [CloudFault.missing, .size, .time, .notUploaded])
    func withoutASafeCopyAtTheEndItGoesBack(_ fault: CloudFault) async throws {
        let (e, data) = try await env()
        await e.remove()
        try await Self.apply(fault, e)
        e.uptime.pass(days: 8)
        let report = await e.remove()
        #expect(report.problem == .notInCloud && report.deletedFiles == 0 && report.returnedFiles == 1)
        #expect(e.bytes("Trip/IMG_1.jpg") == data && e.held().isEmpty)
        #expect(try !e.isCloudOnly("Trip/IMG_1"))
    }

    @Test func anOriginalThatIsntListedGoesBack() async throws {
        let (e, data) = try await env()
        await e.remove()
        for name in ["manifest.json", "manifest.previous.json"] { try? FileManager.default.removeItem(at: e.lib.url(".loupe/cloud/\(name)")) }
        try await e.relaunch(newIndex: true)
        #expect(e.bytes("Trip/IMG_1.jpg") == data && e.held().isEmpty)
        #expect(try e.index.allPhotos().map(\.key) == ["Trip/IMG_1"])
        try await e.backUp()
        #expect(await e.remove().problem == .notListed)  // told with the next run
    }

    // With the index went what was known about the cloud's copy, so size and time aren't enough to delete the original.
    @Test func afterTheIndexWasLostTheCopyIsReadBeforeTheEnd() async throws {
        let (e, data) = try await env()
        await e.remove()
        try await e.relaunch(newIndex: true)
        e.uptime.pass(days: 8)
        e.provider.isOffline = true
        #expect(await e.remove().deletedFiles == 0)
        #expect(e.held() == ["Trip/IMG_1.jpg": data])
        e.provider.isOffline = false
        e.nextHour()
        var limits = RemovalLimits()
        limits.readBytes = Int64(data.count)
        let report = await e.remove(limits: limits)
        #expect(report.deletedFiles == 1 && report.problem == nil && e.provider.downloads.count == 2)
    }

    @Test func aCopyThatChangedUnseenPutsTheOriginalBack() async throws {
        let e = try await RemovalEnv()
        let data = try Self.jpeg(1)
        try e.lib.addFile("Trip/IMG_1.jpg", bytes: data)
        try await e.backUp()
        await e.remove()
        try RemovalEnv.corrupt(e.cloud.url("Trip/IMG_1.jpg"))
        try await e.relaunch(newIndex: true)
        e.uptime.pass(days: 8)
        let report = await e.remove()
        #expect(report.problem == .contentDiffers && report.deletedFiles == 0 && report.returnedFiles == 1)
        #expect(e.bytes("Trip/IMG_1.jpg") == data && e.held().isEmpty)
        // And it isn't taken for a backup later.
        e.day = 100
        e.nextHour()
        let again = await e.remove()
        #expect(again.problem == nil)
        expectKept(e, data, again)
    }

    @Test func puttingBackDoesntProveTheCloudsCopy() async throws {
        let e = try await RemovalEnv()
        let data = try Self.jpeg(1)
        try e.lib.addFile("Trip/IMG_1.jpg", bytes: data)
        try await e.backUp()
        await e.remove()
        try RemovalEnv.corrupt(e.cloud.url("Trip/IMG_1.jpg"))
        try await e.relaunch(newIndex: true)
        await e.library.putAllBack()
        e.day = 100
        e.nextHour()
        let report = await e.remove()
        #expect(report.problem == .contentDiffers)
        expectKept(e, data, report)
    }

    @Test func aDamagedListDoesntBringBackWhatWasDropped() async throws {
        let (e, data) = try await env()
        await e.remove()
        await e.library.putAllBack()
        #expect(await e.library.move([try e.id("Trip/IMG_1")], toFolder: "").isEmpty)
        try Data("{".utf8).write(to: e.manifest)
        try await e.relaunch()
        #expect(try e.index.allPhotos().map(\.key) == ["IMG_1"])
        #expect(e.bytes("IMG_1.jpg") == data)
    }

    @Test func onesThatMustStayNowGoBack() async throws {
        let (e, data) = try await env()
        await e.remove()
        #expect(await e.library.apply([.setFavorite(true)], to: [try e.id("Trip/IMG_1")]).isEmpty)
        e.uptime.pass(days: 8)
        let report = await e.remove()
        #expect(report.returnedFiles == 1 && report.deletedFiles == 0 && report.problem == nil)
        #expect(e.bytes("Trip/IMG_1.jpg") == data)
    }

    @Test func aDamagedFileInTheHoldingFolderIsNeitherDeletedNorPutBack() async throws {
        let (e, data) = try await env()
        await e.remove()
        let held = try #require(e.library.holding.all().first)
        let url = held.url(of: held.photo.files[0])
        try RemovalEnv.corrupt(url)
        e.uptime.pass(days: 8)
        #expect(await e.remove().problem == .holdingDamaged)
        #expect(await e.library.putAllBack().failed == 1)
        e.nextHour()
        #expect(await e.remove().problem == nil)  // told once
        #expect(FileManager.default.fileExists(atPath: url.path) && !e.exists("Trip/IMG_1.jpg"))
        try await e.library.downloadOriginals(of: e.id("Trip/IMG_1"), provider: e.provider)
        #expect(e.bytes("Trip/IMG_1.jpg") == data && e.provider.downloads == ["IMG_1.jpg"])
    }

    @Test func aDamagedRecordBringsTheFileBack() async throws {
        let (e, data) = try await env()
        await e.remove()
        #expect(await e.library.renameFolder2("Trip", "Sea"))
        try Data("{".utf8).write(to: try #require(e.library.holding.all().first).recordURL)
        try await e.relaunch()
        #expect(e.bytes("Sea/IMG_1.jpg") == data && e.held().isEmpty)
        #expect(try e.index.allPhotos().map(\.key) == ["Sea/IMG_1"] && !e.isCloudOnly("Sea/IMG_1"))
    }

    @Test func takenOutByHand() async throws {
        let (e, data) = try await env()
        await e.remove()
        let held = try #require(e.library.holding.all().first)
        try FileManager.default.moveItem(at: held.url(of: held.photo.files[0]), to: e.lib.url("Trip/IMG_1.jpg"))
        try await e.relaunch()
        #expect(e.bytes("Trip/IMG_1.jpg") == data && e.library.holding.all().isEmpty)
        #expect(try !e.isCloudOnly("Trip/IMG_1"))

        // Copied, not moved: the one in the holding folder waits like any other, and goes.
        e.nextHour()
        #expect(await e.remove().photos == 1)
        let again = try #require(e.library.holding.all().first)
        try FileManager.default.copyItem(at: again.url(of: again.photo.files[0]), to: e.lib.url("Trip/IMG_1.jpg"))
        try await e.relaunch()
        #expect(e.held().count == 1 && e.bytes("Trip/IMG_1.jpg") == data)
        e.uptime.pass(days: 8)
        let report = await e.remove(inUse: { nil })
        #expect(report.problem == nil && report.deletedFiles == 1)
        #expect(e.bytes("Trip/IMG_1.jpg") == data && e.held().isEmpty)
    }

    // MARK: - The two entry points

    @Test func theEntryPointsCheckForThemselves() async throws {
        let (e, data) = try await env()
        await e.remove()
        let holding = e.library.holding
        let held = try #require(holding.all().first), file = held.photo.files[0]
        let hashed = try #require(await HashedFile.read(held.url(of: file)))
        let manifest = try await e.library.cloud.readBack()
        func refusal(_ clock: HoldingClock, _ held: Held? = nil, _ proof: OriginalRemoval.Proof? = nil) -> OriginalRemoval.Refusal? {
            do throws(OriginalRemoval.Refusal) {
                try OriginalRemoval.deleteFromHolding(
                    hashed, file, of: held ?? self.same(holding), in: holding, clock: clock, proof: proof ?? .cloud(manifest, e.provider))
                return nil
            } catch { return error }
        }
        let now = try holding.tick()
        #expect(refusal(now) == .tooEarly)
        e.uptime.pass(days: 8)
        let later = try holding.tick()
        var unfinished = held
        unfinished.photo.countedFrom = nil
        #expect(refusal(later, unfinished) == .notRecorded)  // not what is on the disk
        #expect(refusal(later, nil, .library(hashed)) == .fileChanged)  // the file itself is no second copy
        e.provider.notUploaded = ["*"]
        #expect(refusal(later) == .notInCloud)
        e.provider.notUploaded = []
        e.provider.tracks = false
        #expect(refusal(later) == .notInCloud)
        e.provider.tracks = true
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: hashed.url.path)  // touched
        #expect(refusal(later) == .fileChanged)
        #expect(e.held() == ["Trip/IMG_1.jpg": data])
    }

    private func same(_ holding: HoldingFolder) -> Held { holding.all()[0] }
}

/// Lets a test hand its environment to a hook.
final class Box<T>: @unchecked Sendable {
    let value: T
    init(_ value: T) { self.value = value }
}

extension Library {
    func renameFolder2(_ old: String, _ new: String) async -> Bool { (try? await renameFolder(old, to: new)) == new }
}

/// What the library logs, from any library of any test running at the same time: only for `contains`.
final class Log: @unchecked Sendable {
    private let lock = NSLock()
    private var all: [String] = []
    private var observer: (any NSObjectProtocol)?
    var lines: [String] { lock.withLock { all.filter { $0.contains("original") } } }
    init() {
        observer = NotificationCenter.default.addObserver(forName: Library.didLog, object: nil, queue: nil) { [weak self] note in
            guard let self, let line = note.userInfo?["message"] as? String else { return }
            lock.withLock { all.append(line) }
        }
    }
    deinit { if let observer { NotificationCenter.default.removeObserver(observer) } }
}

/// Finder's tags: they go with a file that is moved, as they are on its inode.
private final class RemovalTags: MetadataStore, @unchecked Sendable {
    let id = "tags"
    private let lock = NSLock()
    private var byFile: [UInt64: [String]] = [:]
    private func inode(_ url: URL) -> UInt64 { HashedFile.Identity(of: url)?.inode ?? 0 }
    func tags(_ url: URL) -> [String]? { lock.withLock { byFile[inode(url)] } }
    func push(_ metadata: PhotoMetadata, files: [URL], lastState: Data?) throws -> Data {
        lock.withLock { for file in files { byFile[inode(file)] = metadata.tags } }
        return try JSONEncoder().encode(metadata.tags)
    }
    func pull(files: [URL], lastState: Data?) throws -> [MetadataChange] {
        let last = try lastState.map { try JSONDecoder().decode([String].self, from: $0) } ?? []
        let now = files.compactMap { tags($0) }.first ?? []
        return last.filter { !now.contains($0) }.map(MetadataChange.removeTag)
            + now.filter { !last.contains($0) }.map(MetadataChange.addTag)
    }
}
