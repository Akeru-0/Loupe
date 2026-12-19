import Foundation

/// Why a photo's original stays on this Mac.
public enum KeepReason: Hashable, Sendable, CaseIterable {
    case favorite, edited, recent, markedKeep, recentlyDeleted, notInCloud
    /// It was only in the cloud and was brought back not long ago.
    case downloaded
    /// Something about the photo isn't known.
    case unknown
    /// Another app's sidecar per file (`IMG_1.CR2.xmp`): such a photo always stays.
    case otherApp
}

/// Which originals may be only in the cloud. Pure; what removes them is `OriginalRemoval`.
public enum KeepRule {
    /// What the rule looks at; nil is "not known".
    public struct Facts: Equatable, Sendable {
        public var isFavorite: Bool?
        /// An edited version or LightCraft edits, however old.
        public var isEdited: Bool?
        public var takenAt: Date?
        public var addedAt: Date?
        public var keepsLocal: Bool?
        public var isDeleted: Bool?
        /// The cloud confirmed every version as it is now.
        public var isInCloud: Bool?
        /// When the original was last brought back from the cloud; nil: never, as far as is known.
        public var downloadedAt: Date?

        public init(
            isFavorite: Bool?, isEdited: Bool?, takenAt: Date?, addedAt: Date?, keepsLocal: Bool?, isDeleted: Bool?,
            isInCloud: Bool?, downloadedAt: Date? = nil
        ) {
            self.isFavorite = isFavorite
            self.isEdited = isEdited
            self.takenAt = takenAt
            self.addedAt = addedAt
            self.keepsLocal = keepsLocal
            self.isDeleted = isDeleted
            self.isInCloud = isInCloud
            self.downloadedAt = downloadedAt
        }

        /// For Keep Only in Cloud: as if the photo were old. Dates that aren't known stay unknown.
        public var withoutAge: Facts {
            var facts = self
            facts.takenAt = takenAt.map { _ in .distantPast }
            facts.addedAt = addedAt.map { _ in .distantPast }
            facts.downloadedAt = nil
            return facts
        }
    }

    /// What always stays, as chosen for a library in Settings ▸ Cloud. Both are on unless the user turns one off. Off, such
    /// photos are treated like any other; marks, Recently Deleted and every check still count.
    public struct Choices: Codable, Equatable, Sendable {
        public var favorites: Bool
        /// Photos with LightCraft edits or an edited version (`IMG_1-edited.jpg`).
        public var edited: Bool

        public init(favorites: Bool = true, edited: Bool = true) {
            self.favorites = favorites
            self.edited = edited
        }
    }

    public static let defaultDays = 30
    public static let daysRange = 1...365
    /// How long a downloaded original stays before the rule looks at it again.
    public static let downloadedDays = 30

    /// The first reason to keep the original here; nil: it may be only in the cloud. `days` outside `daysRange` count as
    /// the nearest one in it. A date in the future is recent.
    public static func reason(_ facts: Facts, days: Int, now: Date) -> KeepReason? {
        if facts.isFavorite == true { return .favorite }
        if facts.isEdited == true { return .edited }
        if facts.keepsLocal == true { return .markedKeep }
        if facts.isDeleted == true { return .recentlyDeleted }
        let days = min(max(days, daysRange.lowerBound), daysRange.upperBound)
        let limit = now.addingTimeInterval(-Double(days) * 86400)
        if [facts.takenAt, facts.addedAt].contains(where: { $0.map { $0 >= limit } == true }) { return .recent }
        if let downloaded = facts.downloadedAt, !(downloaded < now.addingTimeInterval(-Double(downloadedDays) * 86400)) {
            return .downloaded
        }
        if facts.isInCloud == false { return .notInCloud }
        guard facts.isFavorite != nil, facts.isEdited != nil, facts.keepsLocal != nil, facts.isDeleted != nil,
            facts.isInCloud != nil, let taken = facts.takenAt, let added = facts.addedAt, taken < limit, added < limit
        else { return .unknown }
        return nil
    }
}

/// Where a photo's original is.
public enum CloudState: Hashable, Sendable {
    /// Not in the cloud (yet).
    case none
    /// The cloud has every version, and so has this Mac.
    case inCloud
    /// At least one file is missing here; Loupe shows a preview for it.
    case onlyInCloud
}
