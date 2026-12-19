import Foundation

/// A smart filter over the media itself, listed in the sidebar's Media Types section.
public enum MediaType: Hashable, Sendable, CaseIterable {
    case videos, panoramas, raw
}

/// Where the library is backed up: the upload folder's real path, and the connected cloud folders (by id) whose files count
/// as copies in the cloud.
public struct CloudBackup: Hashable, Sendable {
    public var folder: String
    public var covering: [String]

    public init(folder: String, covering: [String] = []) {
        self.folder = folder
        self.covering = covering
    }
}

/// What the grid shows: a scope, filters, a sort and a date grouping. Pure value; the index turns it into SQL.
public struct PhotoQuery: Hashable, Sendable {
    public enum Scope: Hashable, Sendable {
        case all
        case favorites
        case recentlyAdded(days: Int)
        case album(String)
        case tag(String)
        /// Non-recursive: photos whose folder path equals this one.
        case folder(String)
        /// Photos loose in the library root.
        case unsorted
        /// Recursive: photos in this folder and in every folder below it (a group).
        case folderTree(String)
        case mediaType(MediaType)
        /// Every edited photo (`PhotoRecord.lastEditedAt`).
        case edited
        /// Photos with a byte-identical copy in another photo group (Utilities ▸ Duplicates).
        case duplicates
        /// Hidden photos, which every other scope leaves out.
        case hidden
        /// Photos imported from cards, grouped by import day.
        case imports
        /// Photos in the Recently Deleted folder, which every other scope leaves out.
        case recentlyDeleted
        /// Photos whose last cloud upload failed.
        case unableToUpload
        /// Utilities ▸ People: photos showing any of the people and pets found (shown as their grid first).
        case people
        /// Photos showing one person or pet: a face group (`face_group.id`).
        case faceGroup(Int64)
        /// The photos matching a smart album's rules.
        case smartAlbum(SmartAlbum)
        /// The photos of a connected cloud folder, by its id.
        case connectedFolder(String)
        /// Photos loose at the top of the library or in the Photos folder imports go to (or below it): in no album.
        case notInAlbum
        /// Photos whose every file the cloud has in the upload folder (or a connected cloud folder), or whose originals are
        /// only in the cloud.
        case backedUp(CloudBackup)
        /// The library's other photos.
        case notBackedUp(CloudBackup)
        /// Photos whose originals aren't on this Mac.
        case onlyInCloud
        /// Photos Free up space leaves here: marked Keep on This Mac, and favorites and edited photos as chosen.
        case keptOnThisMac(KeepRule.Choices)
        /// Photos whose originals wait in the holding folder, by their entries in the cloud manifest.
        case leavingSoon([String])
    }
    public enum KindFilter: String, Codable, Hashable, Sendable {
        case any, hasRaw, withoutRaw, videos, lightCraftEdited
    }
    public enum SortField: String, Codable, Hashable, Sendable { case captureDate, added, name, rating, edited }
    public enum Grouping: Hashable, Sendable { case none, day, month, year }
    public struct SortOrder: Codable, Hashable, Sendable {
        public var field: SortField
        public var ascending: Bool
    }
    /// The toolbar's filters and sort: the part of the query that is remembered between launches.
    public struct ViewSettings: Codable, Hashable, Sendable {
        public var minRating: Int
        public var kind: KindFilter
        public var camera: String?
        public var lens: String?
        public var sort: SortField
        public var ascending: Bool
        public var sortBeforeEdited: SortOrder?
    }

    public var scope: Scope
    public var searchText = ""
    public var minRating = 0
    public var kind: KindFilter = .any
    public var camera: String?
    public var lens: String?
    public var sort: SortField = .captureDate
    public var ascending = true
    /// In Edited: the sort to return to when leaving it.
    public private(set) var sortBeforeEdited: SortOrder?
    public var grouping: Grouping = .none

    public init(scope: Scope = .all) { self.scope = scope }

    public var viewSettings: ViewSettings {
        get {
            ViewSettings(
                minRating: minRating, kind: kind, camera: camera, lens: lens, sort: sort, ascending: ascending,
                sortBeforeEdited: sortBeforeEdited)
        }
        set {
            (minRating, kind, camera, lens) = (newValue.minRating, newValue.kind, newValue.camera, newValue.lens)
            (sort, ascending, sortBeforeEdited) = (newValue.sort, newValue.ascending, newValue.sortBeforeEdited)
        }
    }

    /// Shows `scope` (a sidebar item was picked). Edited starts newest edit first; leaving it restores the
    /// sort from before, as the edit time means nothing elsewhere. Any other switch keeps the user's sort.
    public mutating func select(_ scope: Scope) {
        let wasEdited = if case .edited = self.scope { true } else { false }
        self.scope = scope
        if case .edited = scope {
            if !wasEdited {
                sortBeforeEdited = SortOrder(field: sort, ascending: ascending)
                (sort, ascending) = (.edited, false)
            }
        } else {
            if sort == .edited {
                let before = sortBeforeEdited ?? SortOrder(field: .captureDate, ascending: true)
                (sort, ascending) = (before.field, before.ascending)
            }
            sortBeforeEdited = nil
        }
    }
}

public struct PhotoSection: Hashable, Sendable {
    public var id: String
    public var title: String
    public var photoIDs: [Int64]
    /// Each photo's capture date, parallel to `photoIDs` (empty when not loaded).
    public var captureDates: [Date?]

    public init(id: String, title: String, photoIDs: [Int64], captureDates: [Date?] = []) {
        self.id = id
        self.title = title
        self.photoIDs = photoIDs
        self.captureDates = captureDates
    }
}
