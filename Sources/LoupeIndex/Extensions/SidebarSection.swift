import Foundation
import LoupeCore

/// Where photos dragged onto a sidebar item go.
public enum DropTarget: Hashable, Sendable {
    /// Root-relative folder path (`""` is the root).
    case folder(String)
    case album(String)
}

public struct SidebarItem: Identifiable, Hashable, Sendable {
    public var id: String
    public var title: String
    public var systemImage: String
    public var scope: PhotoQuery.Scope
    public var children: [SidebarItem]
    public var dropTarget: DropTarget?
    /// A count shown at the row's trailing edge (nil: none).
    public var badge: Int?
    /// A cloud album: the row has a cloud mark.
    public var isInCloud: Bool

    public init(
        id: String, title: String, systemImage: String, scope: PhotoQuery.Scope, children: [SidebarItem] = [],
        dropTarget: DropTarget? = nil, badge: Int? = nil, isInCloud: Bool = false
    ) {
        self.id = id
        self.title = title
        self.systemImage = systemImage
        self.scope = scope
        self.children = children
        self.dropTarget = dropTarget
        self.badge = badge
        self.isInCloud = isInCloud
    }
}

/// What the sidebar needs to know beyond the library: how the app backs it up.
public struct SidebarContext: Sendable {
    /// Where the library is backed up; nil while cloud upload is off.
    public var backup: CloudBackup?
    /// What Free up space on this Mac keeps here; nil while it is off.
    public var keeping: KeepRule.Choices?
    /// The cloud entries of the photos whose originals wait in the holding folder.
    public var leaving: [String]

    public init(backup: CloudBackup? = nil, keeping: KeepRule.Choices? = nil, leaving: [String] = []) {
        self.backup = backup
        self.keeping = keeping
        self.leaving = leaving
    }
}

/// A group of sidebar items. `items` may read the disk and the index; the app calls it off the main thread.
public protocol SidebarSection: Sendable {
    var id: String { get }
    /// Section header; nil for the untitled top section.
    var title: String? { get }
    /// Sections are shown in ascending order.
    var order: Int { get }
    func items(index: LibraryIndex, root: URL, settings: LibrarySettings, context: SidebarContext) throws -> [SidebarItem]
}

extension SidebarSection {
    /// Without cloud upload.
    public func items(index: LibraryIndex, root: URL, settings: LibrarySettings) throws -> [SidebarItem] {
        try items(index: index, root: root, settings: settings, context: SidebarContext())
    }
}
