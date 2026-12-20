import Foundation
import LoupeCore
import LoupeIndex

/// Library, Favorites and Recently Added.
struct LibrarySidebarSection: SidebarSection {
    let id = "library"
    let title: String? = nil
    let order = 0

    func items(index: LibraryIndex, root: URL, settings: LibrarySettings, context: SidebarContext) throws -> [SidebarItem] {
        [
            SidebarItem(id: "library", title: "Library", systemImage: "photo.on.rectangle", scope: .all),
            SidebarItem(id: "favorites", title: "Favorites", systemImage: "heart", scope: .favorites),
            SidebarItem(
                id: "recent", title: "Recently Added", systemImage: "clock",
                scope: .recentlyAdded(days: settings.recentlyAddedDays)),
        ]
    }
}

/// Videos, Panoramas and RAW: smart filters, listed only for types the library has.
struct MediaTypesSidebarSection: SidebarSection {
    let id = "mediaTypes"
    let title: String? = "Media Types"
    let order = 50

    func items(index: LibraryIndex, root: URL, settings: LibrarySettings, context: SidebarContext) throws -> [SidebarItem] {
        let all: [(MediaType, String, String, String)] = [
            (.videos, "videos", "Videos", "video"),
            (.panoramas, "panoramas", "Panoramas", "pano"),
            (.raw, "raw", "RAW", "camera.aperture"),
        ]
        return try all.filter { try index.hasMedia($0.0) }.map {
            SidebarItem(id: "media:\($0.1)", title: $0.2, systemImage: $0.3, scope: .mediaType($0.0))
        }
    }
}

/// The connected cloud folders, with their icons; People (the people and pets face recognition found, with how many; it
/// opens their grid), Edited (every edited photo), Not in an Album, Backed Up and Not Backed Up (with their number) while
/// cloud upload is on, Only in Cloud, Kept on This Mac while Free up space is on, Leaving Soon, Duplicates (with the number
/// of sets once there are any), Imports, Hidden and Recently Deleted (both locked in the app), and Unable to Upload, only
/// while some photos' cloud upload failed (with their number). The views about the cloud and albums are listed only while
/// they have photos.
struct UtilitiesSidebarSection: SidebarSection {
    let id = "utilities"
    let title: String? = "Utilities"
    let order = 60

    func items(index: LibraryIndex, root: URL, settings: LibrarySettings, context: SidebarContext) throws -> [SidebarItem] {
        let people = try index.faceGroups().count
        let duplicates = try index.duplicateSetCount()
        let failed = try index.uploadFailurePhotoCount()
        let connected = try index.connectedFolders().map {
            SidebarItem(id: "connected:\($0.id)", title: $0.name, systemImage: $0.symbol, scope: .connectedFolder($0.id))
        }
        var optional = [
            SidebarItem(id: "not-in-album", title: "Not in an Album", systemImage: "tray", scope: .notInAlbum)
        ]
        if let backup = context.backup {
            optional.append(SidebarItem(id: "backed-up", title: "Backed Up", systemImage: "checkmark.icloud", scope: .backedUp(backup)))
            let notBackedUp = try index.photoCount(in: .notBackedUp(backup))
            optional.append(SidebarItem(
                id: "not-backed-up", title: "Not Backed Up", systemImage: "icloud.slash", scope: .notBackedUp(backup),
                badge: notBackedUp > 0 ? notBackedUp : nil))
        }
        optional.append(SidebarItem(id: "cloud-only", title: "Only in Cloud", systemImage: "icloud", scope: .onlyInCloud))
        if let keeping = context.keeping {
            optional.append(SidebarItem(id: "kept-local", title: "Kept on This Mac", systemImage: "pin", scope: .keptOnThisMac(keeping)))
        }
        if !context.leaving.isEmpty {
            optional.append(SidebarItem(
                id: "leaving-soon", title: "Leaving Soon", systemImage: "hourglass", scope: .leavingSoon(context.leaving)))
        }
        let filled = try index.hasPhotos(in: optional.map(\.scope))
        return connected + [
            SidebarItem(
                id: "people", title: "People", systemImage: "person.crop.square", scope: .people,
                badge: people > 0 ? people : nil),
            SidebarItem(
                id: "edited", title: "Edited", systemImage: "slider.horizontal.3",
                scope: .edited),
        ] + zip(optional, filled).filter(\.1).map(\.0) + [
            SidebarItem(
                id: "duplicates", title: "Duplicates", systemImage: "square.on.square", scope: .duplicates,
                badge: duplicates > 0 ? duplicates : nil),
            SidebarItem(id: "imports", title: "Imports", systemImage: "square.and.arrow.down", scope: .imports),
            SidebarItem(id: "hidden", title: "Hidden", systemImage: "eye.slash", scope: .hidden),
            SidebarItem(id: "deleted", title: "Recently Deleted", systemImage: "trash", scope: .recentlyDeleted),
        ] + (failed > 0 ? [
            SidebarItem(
                id: "upload-failed", title: "Unable to Upload", systemImage: "exclamationmark.icloud",
                scope: .unableToUpload, badge: failed),
        ] : [])
    }
}

/// Smart albums (`SmartAlbumStore`) first, then the folder albums. Albums are folders: the real folder tree under
/// the root. Albums take dropped photos; groups (folders with only
/// subfolders) show everything below them and take no drops. Keyword albums are not shown, nor are the Photos folder
/// imports go to and Recently Deleted (`LibrarySettings.photosFolderName`, `.recentlyDeletedFolderName`).
struct AlbumsSidebarSection: SidebarSection {
    let id = "albums"
    let title: String? = "Albums"
    let order = 100

    func items(index: LibraryIndex, root: URL, settings: LibrarySettings, context: SidebarContext) throws -> [SidebarItem] {
        let smart = try SmartAlbumStore.load(root: root).map(Self.item)
        return smart + (try index.albumTree(root: root, settings: settings)
            .filter { $0.path != LibrarySettings.photosFolderName && $0.path != LibrarySettings.recentlyDeletedFolderName }
            .map(Self.item))
    }

    /// A smart album: its photos are found by its rules, so it takes no drops.
    static func item(_ album: SmartAlbum) -> SidebarItem {
        SidebarItem(id: "smart:\(album.id)", title: album.name, systemImage: "gearshape", scope: .smartAlbum(album))
    }

    static func item(_ node: AlbumNode) -> SidebarItem {
        // ":" in a name on disk is "/" in Finder.
        let title = node.name.replacingOccurrences(of: ":", with: "/")
        switch node.kind {
        case .album:
            return SidebarItem(
                id: "folder:\(node.path)", title: title, systemImage: "rectangle.stack", scope: .folder(node.path),
                children: node.children.map(item), dropTarget: .folder(node.path), isInCloud: node.isInCloud)
        case .group:
            return SidebarItem(
                id: "folder:\(node.path)", title: title, systemImage: "folder", scope: .folderTree(node.path),
                children: node.children.map(item))
        }
    }
}

struct TagsSidebarSection: SidebarSection {
    let id = "tags"
    let title: String? = "Tags"
    let order = 200

    func items(index: LibraryIndex, root: URL, settings: LibrarySettings, context: SidebarContext) throws -> [SidebarItem] {
        try index.allTags().map { SidebarItem(id: "tag:\($0)", title: $0, systemImage: "tag", scope: .tag($0)) }
    }
}

/// A built-in sidebar item that Settings ▸ Sidebar can hide.
public struct SidebarChoice: Identifiable, Hashable, Sendable {
    public var id: String
    public var title: String
    public var systemImage: String

    public init(id: String, title: String, systemImage: String) {
        self.id = id
        self.title = title
        self.systemImage = systemImage
    }
}

/// The built-in sidebar items, by section, as Settings ▸ Sidebar lists them. Library always shows. A section that
/// `canHideAll` is hidden as a whole by `sectionID`; connected folders (`connected:<id>`) come first under Utilities.
public struct SidebarChoiceGroup: Identifiable, Sendable {
    public var id: String
    public var title: String
    public var canHideAll: Bool
    public var items: [SidebarChoice]

    /// The id hiding a whole section.
    public static func sectionID(_ id: String) -> String { "section:" + id }

    public static let all: [SidebarChoiceGroup] = [
        SidebarChoiceGroup(id: "library", title: "Library", canHideAll: false, items: [
            SidebarChoice(id: "favorites", title: "Favorites", systemImage: "heart"),
            SidebarChoice(id: "recent", title: "Recently Added", systemImage: "clock"),
        ]),
        SidebarChoiceGroup(id: "mediaTypes", title: "Media Types", canHideAll: true, items: [
            SidebarChoice(id: "media:videos", title: "Videos", systemImage: "video"),
            SidebarChoice(id: "media:panoramas", title: "Panoramas", systemImage: "pano"),
            SidebarChoice(id: "media:raw", title: "RAW", systemImage: "camera.aperture"),
        ]),
        SidebarChoiceGroup(id: "utilities", title: "Utilities", canHideAll: false, items: [
            SidebarChoice(id: "people", title: "People", systemImage: "person.crop.square"),
            SidebarChoice(id: "edited", title: "Edited", systemImage: "slider.horizontal.3"),
            SidebarChoice(id: "not-in-album", title: "Not in an Album", systemImage: "tray"),
            SidebarChoice(id: "backed-up", title: "Backed Up", systemImage: "checkmark.icloud"),
            SidebarChoice(id: "not-backed-up", title: "Not Backed Up", systemImage: "icloud.slash"),
            SidebarChoice(id: "cloud-only", title: "Only in Cloud", systemImage: "icloud"),
            SidebarChoice(id: "kept-local", title: "Kept on This Mac", systemImage: "pin"),
            SidebarChoice(id: "leaving-soon", title: "Leaving Soon", systemImage: "hourglass"),
            SidebarChoice(id: "duplicates", title: "Duplicates", systemImage: "square.on.square"),
            SidebarChoice(id: "imports", title: "Imports", systemImage: "square.and.arrow.down"),
            SidebarChoice(id: "hidden", title: "Hidden", systemImage: "eye.slash"),
            SidebarChoice(id: "deleted", title: "Recently Deleted", systemImage: "trash"),
            SidebarChoice(id: "upload-failed", title: "Unable to Upload", systemImage: "exclamationmark.icloud"),
        ]),
        SidebarChoiceGroup(id: "albums", title: "Albums", canHideAll: true, items: []),
        SidebarChoiceGroup(id: "tags", title: "Tags", canHideAll: true, items: []),
    ]
}
