import Foundation
import LoupeCore

public struct RemovalLimits: Sendable {
    /// In one hour, removed and deleted each.
    public var photos = 200
    public var bytes: Int64 = 5_000_000_000
    /// Read from the cloud in one hour, to prove that copies Loupe only found there are the same.
    public var readBytes: Int64 = 1_000_000_000
    public var interval: Double = 3600
    /// Photos recorded with one write of the manifest.
    var batch = 20
    /// The cloud no longer confirms so many photos in a row: the run ends.
    var mostUnconfirmedInARow = 3

    public init() {}
}

/// Why nothing was removed. Nothing is wrong with any photo.
public enum RemovalBlock: Equatable, Sendable {
    /// The library hasn't been scanned, or is closing.
    case notReady
    case backupUnfinished
    case folderUnavailable
    /// The upload folder can't say what is uploaded.
    case cannotConfirm
    /// Some originals are in another upload folder.
    case otherFolder
    /// The list of photos that are only in the cloud is damaged, or from a newer Loupe.
    case listUnusable
    /// The holding folder or its clock can't be written.
    case holdingUnusable
    /// This hour's limit is reached.
    case tooSoon

    public var text: String {
        switch self {
        case .notReady: "The library is still being scanned."
        case .backupUnfinished: "The last backup didn't finish."
        case .folderUnavailable: "The upload folder isn't available."
        case .cannotConfirm: "The upload folder can't confirm what is uploaded."
        case .otherFolder: "Some originals are in another upload folder."
        case .listUnusable: "The list of photos that are only in the cloud can't be used right now."
        case .holdingUnusable: "The holding folder can't be written."
        case .tooSoon: "Loupe has removed as much as it does in an hour."
        }
    }
}

/// Something that must not happen: originals aren't removed any more until the user turns it on again.
public enum RemovalProblem: String, Equatable, Sendable, Codable {
    /// Another SHA-256 than when it was backed up, or in the cloud.
    case contentDiffers
    /// The cloud's copy of a removed original is missing, changed or not uploaded any more.
    case notInCloud
    /// A removed original isn't in the list any more.
    case notListed
    case moveFailed
    /// A file in the holding folder was changed or damaged.
    case holdingDamaged

    public var text: String {
        switch self {
        case .contentDiffers: "A photo and its copy in the cloud aren't the same. The photo stays on this Mac."
        case .notInCloud: "The cloud's copy of a removed original was missing, changed or not uploaded. Loupe keeps the original."
        case .notListed: "A removed original was missing from Loupe's list. Loupe keeps the original."
        case .moveFailed: "An original couldn't be moved to the holding folder."
        case .holdingDamaged: "A file in the holding folder was changed or damaged. Loupe doesn't delete it."
        }
    }
}

public struct RemovalReport: Equatable, Sendable {
    /// Moved to the holding folder.
    public var photos = 0
    public var files = 0
    public var bytes: Int64 = 0
    /// Deleted from it after their seven days.
    public var deletedFiles = 0
    public var deletedBytes: Int64 = 0
    /// Brought back from it, as they must stay or weren't safe.
    public var returnedFiles = 0
    /// Photos the keep rule keeps. Only counted for a selection.
    public var kept: [KeepReason: Int] = [:]
    /// Photos the cloud doesn't confirm right now.
    public var unconfirmed = 0
    /// Photos left for another time: in use, just changed, locked, or without a preview.
    public var skipped = 0
    /// Photos whose copies in the cloud must be read first, which this hour's limit doesn't allow.
    public var unproven = 0
    /// More could be removed in the next hour.
    public var hasMore = false
    public var block: RemovalBlock?
    public var problem: RemovalProblem?

    public init() {}
}

/// What is in the holding folder.
public struct HoldingStatus: Equatable, Sendable {
    public var photos = 0
    public var files = 0
    public var bytes: Int64 = 0
    /// Seconds until the first and the last of them may be deleted, while the Mac is on.
    public var first: Double = 0
    public var last: Double = 0

    public init() {}
}

/// Where a removal is; tests look at the disk, or change it, after each.
enum RemovalStep: Equatable, Sendable {
    case previewMade, checked, listed, recorded, moved, finished, scanned
    case deleting, deleted, forgotten
    case returning, returned, unlisted
}
