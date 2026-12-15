import Foundation
import LoupeCore
import LoupeTestSupport
import Testing
@testable import LoupeFeatures
import LoupeIndex
@testable import LoupeUI

/// The app's part of share links: the password question, and where the key is kept.
@MainActor @Suite struct NextcloudModelTests {
    private final class NoPreferences: PreferenceStore, @unchecked Sendable {
        func string(forKey key: String) -> String? { nil }
        func bool(forKey key: String) -> Bool? { nil }
        func set(_ value: String?, forKey key: String) {}
        func set(_ value: Bool, forKey key: String) {}
    }
    private func makeModel(_ nextcloud: Nextcloud? = nil) -> AppModel {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("loupe-nextcloudmodel-\(UUID().uuidString)")
        return AppModel(
            preferences: NoPreferences(), rootOverride: "/lib", supportDirectory: dir, cacheDirectory: dir, nextcloud: nextcloud)
    }

    @Test func thePasswordQuestionIsAnsweredOnce() async throws {
        let model = makeModel()
        func ask() -> Task<LinkPassword?, Never> { Task { await model.askLinkPassword(maxDays: 7, problem: "Too short") } }
        func opened(after old: UUID?) async {
            while model.linkPasswordRequest == nil || model.linkPasswordRequest?.id == old { await Task.yield() }
        }
        let first = ask()
        await opened(after: nil)
        let request = try #require(model.linkPasswordRequest)
        #expect(request.maxDays == 7 && request.problem == "Too short")

        // A second share asks meanwhile: the first one is cancelled, not left waiting.
        let second = ask()
        await opened(after: request.id)
        #expect(await first.value == nil)
        model.answerLinkPassword(LinkPassword(password: "x", endDate: nil))
        model.answerLinkPassword(nil)  // the sheet closing
        #expect(await second.value?.password == "x" && model.linkPasswordRequest == nil)
    }

    @Test func shareUsesTheAppsNextcloud() throws {
        func offersLinks(_ model: AppModel) -> Bool {
            let photo = PhotoRecord(id: 1, locationId: "l", folderPath: "", stem: "a", stemKey: "a", addedDate: Date())
            let version = VersionRecord(photoId: 1, path: "a.jpg", kind: .jpeg, size: 1, modified: Date(), isDisplay: true)
            let selection = ActionSelection(photos: [photo], versions: [1: [version]], root: URL(fileURLWithPath: "/lib"))
            return model.registry.actions.flatMap { $0.entries(for: selection) }.first { $0.id == "share" }?
                .children.contains { $0.id == "share.nextcloud" } == true
        }
        #expect(!offersLinks(makeModel()))
        let nextcloud = Nextcloud()
        try nextcloud.use(NextcloudAccount(
            server: "https://cloud.example.com", loginName: "u", userID: "u", appPassword: "k"))
        #expect(offersLinks(makeModel(nextcloud)))
    }

    /// A size picked in the Share menu is saved by the action; the app must not keep (and save again) the old one.
    @Test func settingsShowASizePickedInTheShareMenu() throws {
        final class Preferences: PreferenceStore, @unchecked Sendable {
            var values: [String: String] = [:]
            func string(forKey key: String) -> String? { values[key] }
            func bool(forKey key: String) -> Bool? { nil }
            func set(_ value: String?, forKey key: String) { values[key] = value }
            func set(_ value: Bool, forKey key: String) {}
        }
        let preferences = Preferences()
        var folder = CloudFolders.add(URL(fileURLWithPath: "/cloud"), in: preferences)
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("loupe-size-\(UUID().uuidString)")
        let model = AppModel(preferences: preferences, rootOverride: "/lib", supportDirectory: dir, cacheDirectory: dir)
        folder.size = .small
        CloudFolders.update(folder, in: preferences)
        model.cloudFoldersChanged()
        #expect(model.cloudFolders == [folder])
    }

    @Test func sharingSettingsOpenOnTheirTab() {
        let model = makeModel()
        model.showSharingSettings()
        #expect(model.settingsTab == .sharing && model.settingsRequests == 1)
    }

    @Test func onlySomeSidebarItemsCanBeLinked() {
        let yes: [PhotoQuery.Scope] = [
            .all, .favorites, .recentlyAdded(days: 30), .recentlyEdited(days: 30), .tag("x"), .folder("x"), .folderTree("x"),
            .mediaType(.raw), .smartAlbum(SmartAlbum(name: "x", rules: [])),
        ]
        let no: [PhotoQuery.Scope] = [.hidden, .recentlyDeleted, .duplicates, .people, .unableToUpload, .imports, .faceGroup(1)]
        #expect(yes.allSatisfy(AppModel.canLink) && !no.contains(where: AppModel.canLink))
        let model = makeModel()
        #expect(model.linkMenu(for: SidebarItem(id: "library", title: "Library", systemImage: "x", scope: .all)) == nil)  // not connected
    }

    /// The item's photos, whatever the grid is filtered by; never hidden ones or sidecars.
    @Test func anItemsPhotosComeFromTheIndex() async throws {
        let files = try TestLibrary()
        for path in ["Trip/a.jpg", "Trip/Day 1/b.jpg", "Trip/secret.jpg", "Other/c.jpg"] { try files.addJPEG(path) }
        try files.addFakeRaw("Trip/a.cr2")
        try files.addSidecar("Trip/a.xmp", rating: 1, tags: ["Beach"])
        let support = FileManager.default.temporaryDirectory.appendingPathComponent("loupe-albumlinks-\(UUID().uuidString)")
        let library = try Library(
            location: LocalFolderLocation(rootURL: files.root), settings: LibrarySettings(rootPath: files.root.path),
            registry: FeatureRegistry(), supportDirectory: support, cacheDirectory: support)
        _ = await library.start()
        defer { Task { await library.stop() } }
        let secret = try library.index.sections(for: PhotoQuery(scope: .folder("Trip"))).flatMap(\.photoIDs)
            .first { try library.index.photo(id: $0)?.stem == "secret" }
        _ = await library.apply([.setHidden(true)], to: [try #require(secret)])

        func names(_ scope: PhotoQuery.Scope) async throws -> [String] {
            try await AppModel.selection(of: scope, in: library).targetFiles().map(\.lastPathComponent).sorted()
        }
        #expect(try await names(.folder("Trip")).count == 1)
        #expect(try await names(.folderTree("Trip")).count == 2)
        #expect(try await names(.all).count == 3)
        #expect(try await names(.tag("Beach")).allSatisfy { !$0.hasSuffix("xmp") && $0.hasPrefix("a.") })
        #expect(try library.index.hasPhotos(in: [.folder("Trip"), .folder("Trip/Day 1"), .favorites, .tag("Beach"), .hidden])
            == [true, true, false, true, true])
        _ = await library.apply([.setHidden(true)], to: try library.index.sections(for: PhotoQuery(scope: .folder("Trip"))).flatMap(\.photoIDs))
        #expect(try library.index.hasPhotos(in: [.folder("Trip"), .folderTree("Trip")]) == [false, true])
    }

    @Test func theSharesFolderStaysOutOfTheBackupAndTheLibrary() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("loupe-shares-\(UUID().uuidString)")
        let cloud = dir.appendingPathComponent("CloudStorage/Nextcloud-test")
        let nextcloud = Nextcloud()
        try nextcloud.use(NextcloudAccount(server: "https://cloud.example.com", loginName: "u", userID: "u", appPassword: "k"))
        let model = AppModel(
            preferences: NoPreferences(), rootOverride: cloud.appendingPathComponent("Library").path,
            supportDirectory: dir, cacheDirectory: dir, nextcloud: nextcloud)
        model.uploadFoldersByRoot = ["/another": cloud.appendingPathComponent("Disk/Backup").path]
        for path in ["Library/Trip", "Disk/Backup", "Disk/Backup/Trip"] {
            model.alertMessage = nil
            model.setSharesFolder(cloud.appendingPathComponent(path))
            #expect(model.alertMessage != nil && nextcloud.sharesFolder == "Loupe Shares")
        }
        model.setSharesFolder(cloud.appendingPathComponent("Disk/Shared"))
        #expect(nextcloud.sharesFolder == "Disk/Shared")
        for path in ["Library/Trip", "Disk/Backup", "Disk/Backup/Trip"] {
            model.alertMessage = nil
            model.setPrivateFolder(cloud.appendingPathComponent(path))
            #expect(model.alertMessage != nil && nextcloud.privateFolder == nil)
        }
        model.setPrivateFolder(cloud.appendingPathComponent("Disk/Family"))
        #expect(nextcloud.privateFolder?.path == "Disk/Family")
    }
}
