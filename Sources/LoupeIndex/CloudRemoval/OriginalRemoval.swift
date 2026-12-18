import Foundation

/// The only code that takes an original out of the library, or deletes one. It has one way to do each:
/// `moveToHolding` and `deleteFromHolding`. Both check everything again themselves, whatever the caller has checked,
/// and throw without having touched the file when anything isn't as it must be.
///
/// Neither copies: a move is a rename on the same volume, so an original is always whole in exactly one place.
enum OriginalRemoval {
    enum Refusal: Error, Equatable {
        /// The file isn't the one that was read through any more.
        case fileChanged
        /// The cloud's copy isn't there, isn't as it was recorded, or isn't confirmed as uploaded.
        case notInCloud
        /// The manifest or the holding folder's record on the disk doesn't have the file.
        case notRecorded
        case tooEarly
        case system(Int32)
    }

    /// Why an original in the holding folder may be deleted.
    enum Proof {
        case cloud(CloudManifestOnDisk, any CloudProvider)
        /// The library has the same file again.
        case library(HashedFile)
    }

    /// Moves one original from the library to its place in the holding folder.
    static func moveToHolding(
        _ original: HashedFile, _ file: HeldPhoto.File, of held: Held, in holding: HoldingFolder,
        manifest: CloudManifestOnDisk, provider: any CloudProvider
    ) throws(Refusal) {
        guard original.url == Library.url(file.path, in: holding.root), original.sha256 == file.sha256,
            holding.isOnDisk(held), held.photo.files.contains(file), held.photo.countedFrom == nil
        else { throw .notRecorded }
        try check(file, of: held, manifest, provider)
        guard original.isUnchanged else { throw .fileChanged }
        let target = held.url(of: file)
        guard renamex_np(original.url.path, target.path, UInt32(RENAME_EXCL)) == 0 else { throw .system(errno) }
        // Written to in the very last moment: it goes back.
        guard let moved = HashedFile.Identity(of: target), moved.hasSameContent(as: original.identity) else {
            _ = renamex_np(target.path, original.url.path, UInt32(RENAME_EXCL))
            throw .fileChanged
        }
    }

    /// Deletes one original from the holding folder, for good.
    static func deleteFromHolding(
        _ original: HashedFile, _ file: HeldPhoto.File, of held: Held, in holding: HoldingFolder, clock: HoldingClock,
        proof: Proof
    ) throws(Refusal) {
        guard original.url == held.url(of: file), original.sha256 == file.sha256, holding.isOnDisk(held),
            held.photo.files.contains(file), holding.contains(original.url)
        else { throw .notRecorded }
        guard let waited = clock.waited(held.photo), waited >= HoldingFolder.waitingTime else { throw .tooEarly }
        switch proof {
        case .cloud(let manifest, let provider): try check(file, of: held, manifest, provider)
        case .library(let copy):
            guard copy.sha256 == file.sha256, copy.isUnchanged, !holding.contains(copy.url),
                copy.identity.inode != original.identity.inode
            else { throw .fileChanged }
        }
        guard original.isUnchanged else { throw .fileChanged }
        guard unlink(original.url.path) == 0 else { throw .system(errno) }
    }

    /// The manifest on the disk leads to the cloud's copy, which is there, as it was left, and uploaded, as of now.
    private static func check(
        _ file: HeldPhoto.File, of held: Held, _ manifest: CloudManifestOnDisk, _ provider: any CloudProvider
    ) throws(Refusal) {
        guard manifest.isCurrent, let recorded = manifest.file(file, of: held.photo) else { throw .notRecorded }
        let copy = Library.MissingOriginal(cloudFolder: held.photo.cloudFolder, file: recorded)
        guard recorded.cloudSize == recorded.size, copy.isAsRecorded, provider.isUploaded(copy.cloudURL),
            provider.tracksUploads(URL(fileURLWithPath: held.photo.cloudFolder, isDirectory: true))
        else { throw .notInCloud }
    }
}

/// A file that was read through, and what tells whether it has been touched since.
struct HashedFile: Sendable {
    struct Identity: Equatable, Sendable {
        var device: Int32, inode: UInt64, size: Int64
        var modified: [Int], changed: [Int]

        /// Nil for anything but an ordinary file whose content is on this Mac. Links aren't followed.
        init?(of url: URL) {
            var st = stat()
            guard lstat(url.path, &st) == 0, st.st_mode & S_IFMT == S_IFREG, st.st_flags & UInt32(SF_DATALESS) == 0 else { return nil }
            (device, inode, size) = (st.st_dev, st.st_ino, Int64(st.st_size))
            modified = [st.st_mtimespec.tv_sec, st.st_mtimespec.tv_nsec]
            changed = [st.st_ctimespec.tv_sec, st.st_ctimespec.tv_nsec]
        }

        /// A rename changes `changed`.
        func hasSameContent(as other: Identity) -> Bool {
            device == other.device && inode == other.inode && size == other.size && modified == other.modified
        }
    }

    let url: URL
    let identity: Identity
    let sha256: String

    /// Reads the file from the disk, not from memory. Nil if it isn't there, can't be read, or changes meanwhile.
    @concurrent static func read(_ url: URL) async -> HashedFile? {
        guard let before = Identity(of: url), let sha = try? FileHash.sha256(of: url, uncached: true), Identity(of: url) == before
        else { return nil }
        return HashedFile(url: url, identity: before, sha256: sha)
    }

    private init(url: URL, identity: Identity, sha256: String) {
        (self.url, self.identity, self.sha256) = (url, identity, sha256)
    }

    var isUnchanged: Bool { Identity(of: url) == identity }
}
