import Foundation
import Testing
@testable import LoupeFeatures

@Suite struct CloudFoldersTests {
    let store = InMemoryPreferences()
    private func url(_ path: String) -> URL { URL(fileURLWithPath: path, isDirectory: true) }

    @Test func theFirstFolderSendsOriginalsWithoutLocation() {
        let folder = CloudFolders.add(url("/x/A"), in: store)
        #expect(folder == CloudFolder(path: "/x/A", name: "A", size: .original, removeLocation: true))
        #expect(CloudFolders.all(in: store) == [folder])
    }

    @Test func aNewFolderStartsWithTheSettingsLastChosen() {
        var a = CloudFolders.add(url("/x/A"), in: store)
        a.name = "Renamed"
        CloudFolders.update(a, in: store)
        let b = CloudFolders.add(url("/x/B"), in: store)
        #expect(b.size == .original && b.removeLocation)

        a.size = .small
        a.removeLocation = false
        CloudFolders.update(a, in: store)
        let c = CloudFolders.add(url("/x/C"), in: store)
        #expect(c.size == .small && !c.removeLocation)

        // Renaming a folder with other settings doesn't choose them again.
        var renamed = b
        renamed.name = "B2"
        CloudFolders.update(renamed, in: store)
        let d = CloudFolders.add(url("/x/D"), in: store)
        #expect(d.size == .small && !d.removeLocation)
        #expect(CloudFolders.all(in: store) == [a, renamed, c, d])
    }

    @Test func addingARemovedFolderAgainBringsItsSettingsBack() {
        var a = CloudFolders.add(url("/x/A"), in: store)
        (a.name, a.size, a.removeLocation) = ("Family", .hq, false)
        CloudFolders.update(a, in: store)
        var b = CloudFolders.add(url("/x/B"), in: store)
        (b.size, b.removeLocation) = (.small, true)
        CloudFolders.update(b, in: store)

        CloudFolders.remove(a, in: store)
        #expect(CloudFolders.all(in: store) == [b])
        #expect(CloudFolders.add(url("/x/A"), in: store) == a)
        #expect(CloudFolders.all(in: store) == [b, a])
    }

    @Test func addingAListedFolderAgainChangesNothing() {
        var a = CloudFolders.add(url("/x/A"), in: store)
        a.name = "Mine"
        CloudFolders.update(a, in: store)
        #expect(CloudFolders.add(url("/x/A"), in: store) == a)
        #expect(CloudFolders.all(in: store) == [a])
    }

    @Test func aBlankNameShowsTheDefaultOne() {
        let folder = CloudFolder(path: "/x/A", name: " ", size: .original, removeLocation: true)
        #expect(folder.title == "A")
    }

    @Test(arguments: [
        ("/Users/u/Library/CloudStorage/Nextcloud-host-User/Photos", "Nextcloud ▸ Photos"),
        ("/Users/u/Library/CloudStorage/ProtonDrive-a@b.c-folder/Family", "Proton Drive ▸ Family"),
        ("/Users/u/Library/CloudStorage/GoogleDrive-a@b.c/My Drive", "Google Drive ▸ My Drive"),
        ("/Users/u/Library/CloudStorage/Dropbox/X", "Dropbox ▸ X"),
        ("/Users/u/Library/Mobile Documents/com~apple~CloudDocs/X", "iCloud Drive ▸ X"),
        ("/Users/u/Library/Mobile Documents/com~apple~CloudDocs", "iCloud Drive"),
        ("/Users/u/Library/CloudStorage/Nextcloud-host-User", "Nextcloud"),
        ("/Users/u/Library/CloudStorage/Nextcloud-host-User/Photos/2026/Trip", "Nextcloud ▸ Trip"),
        ("/Volumes/NAS/Shared", "Shared"),
    ])
    func defaultNames(path: String, name: String) {
        #expect(CloudFolders.defaultName(for: url(path)) == name)
    }
}
