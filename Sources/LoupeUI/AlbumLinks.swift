import Foundation
import LoupeCore
import LoupeFeatures
import LoupeIndex

/// Nextcloud links to all photos of a sidebar item (its right-click menu), and the folder the copies go to.
extension AppModel {
    /// Not what is locked, what isn't a collection of the user's, or what is there to be cleaned up.
    nonisolated static func canLink(_ scope: PhotoQuery.Scope) -> Bool {
        switch scope {
        case .all, .favorites, .recentlyAdded, .edited, .album, .tag, .folder, .folderTree, .unsorted, .mediaType,
            .smartAlbum: true
        case .hidden, .recentlyDeleted, .duplicates, .people, .faceGroup, .unableToUpload, .imports, .connectedFolder, .notInAlbum,
            .backedUp, .notBackedUp, .onlyInCloud, .keptOnThisMac, .leavingSoon: false
        }
    }

    func linkMenu(for item: SidebarItem) -> ActionMenuEntry? {
        guard let library, Self.canLink(item.scope), !isDevice(item) else { return nil }
        return nextcloud.menuEntry(forAlbum: item.title, isEmpty: emptyScopes.contains(item.scope)) {
            try await Self.selection(of: item.scope, in: library)
        }
    }

    /// The photos as the index has them, without the grid's filters and search. Hidden ones are in none of these scopes.
    @concurrent nonisolated static func selection(of scope: PhotoQuery.Scope, in library: Library) async throws -> ActionSelection {
        let ids = try library.index.sections(for: PhotoQuery(scope: scope)).flatMap(\.photoIDs)
        return try library.index.actionSelection(ids: ids, root: library.location.rootURL)
    }

    /// The items without photos, whose link menu is disabled. Off the main thread, with the sidebar.
    nonisolated static func emptyScopes(_ groups: [SidebarGroup], in index: LibraryIndex) -> Set<PhotoQuery.Scope> {
        func scopes(_ items: [SidebarItem]) -> [PhotoQuery.Scope] { items.flatMap { [$0.scope] + scopes($0.children) } }
        let all = scopes(groups.flatMap(\.items)).filter(canLink)
        guard let filled = try? index.hasPhotos(in: all) else { return [] }
        return Set(zip(all, filled).filter { !$0.1 }.map(\.0))
    }

    func setSharesFolder(_ url: URL) { setFolder(url, nextcloud.setSharesFolder) }
    func setPrivateFolder(_ url: URL) { setFolder(url, nextcloud.setPrivateFolder) }

    private func setFolder(_ url: URL, _ set: (URL) throws -> Void) {
        do {
            try CloudFolderSender.checkOverlap(url, libraryRoot: URL(fileURLWithPath: effectiveSettings.rootPath, isDirectory: true))
            try checkNotConnected(url)
            try set(url)
        } catch { present(error) }
    }
}
