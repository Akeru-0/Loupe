import Foundation
import GRDB
import LoupeCore

/// One pass of `CloudUploader`: what it knows about the upload folder, and the copies it waits for. Used by one task.
final class CloudUploadPass {
    private typealias Stamp = (size: Int64, modified: Double)

    /// A photo's files, root-relative; the sidecar goes last, so it can follow its photo to a new name.
    private struct Photo {
        var id: Int64
        var versions: [String] = []
        var sidecar: String?
        var files: [String] { versions + (sidecar.map { [$0] } ?? []) }
    }

    /// `upload_state`: what was uploaded, and the copy as Loupe left it.
    private struct Record: Codable, FetchableRecord, PersistableRecord {
        static let databaseTableName = "upload_state"
        static let persistenceConflictPolicy = PersistenceConflictPolicy(insert: .replace, update: .replace)

        var folder: String
        var path: String
        var size: Int64
        var modified: Double
        var uploadedAt = Date().timeIntervalSince1970
        var cloudPath: String
        var cloudSize: Int64
        var cloudModified: Double
        /// False for a copy that was already there: never replaced or evicted.
        var isOurs: Bool
        var confirmedAt: Double?
        var isEvicted = false
        /// What both sides had when the copy was made or compared; nil if they never were.
        var sha256: String?
        /// When the original was last brought back from the cloud.
        var downloadedAt: Double?
        /// How often the copy was sent again because the cloud couldn't upload it.
        var resends = 0

        func isAsLeft(_ stamp: Stamp) -> Bool {
            stamp.size == cloudSize && CloudUploadPass.sameTime(stamp.modified, cloudModified)
        }
    }

    /// What is at a path in the upload folder, for one file of the library.
    private enum Slot {
        case free(String)
        /// The file is there already.
        case same(String, Stamp, sha256: String?)
        /// Loupe's earlier upload of the file, unchanged since.
        case replaceable(String)
        case taken

        var isTaken: Bool { if case .taken = self { true } else { false } }
        var isSame: Bool { if case .same = self { true } else { false } }
    }

    private static let tempPrefix = ".loupe-upload-"
    private static let evictionRounds = 3
    private static let mostRefusalsInARow = 20

    private let index: LibraryIndex
    private let root: URL
    private let destination: URL
    private let folder: String
    private let provider: any CloudProvider
    private let limits: CloudUploadLimits
    private let progress: @Sendable (CloudUploadProgress) -> Void
    private let tracksUploads: Bool
    private let covering: Set<String>
    private let onMove: @Sendable (CloudMoveStep) -> Void
    private let activity: CloudActivity

    private var report = CloudUploadReport()
    private var current = Set<String>()
    private var failing = Set<String>()
    private var records: [String: Record] = [:]
    /// Which library file each cloud path (as `key`) belongs to.
    private var owners: [String: String] = [:]
    /// The names in each cloud folder, by `key`.
    private var names: [String: [String: [String]]] = [:]
    /// Loupe's copies that aren't confirmed yet, and when to ask about them first: a sync app needs a moment to notice.
    private var waiting: [String: Duration] = [:]
    /// Records of Loupe's copies whose files aren't in the library any more, by size: a file that was moved takes its
    /// copy along instead of being uploaded again. Each goes to one file at most.
    private var moved: [Int64: [String]] = [:]
    /// The files in Recently Deleted, by size. A copy with the content of one stays: it may be the deleted photo's.
    private var deleted: [Int64: [String]] = [:]
    private let speed: CloudUploadSpeed
    private let time: CloudUploadTime
    /// The last copy made, which the speed limit spaces the next one from.
    private var lastCopy: (start: Duration, size: Int64)?
    private var lastProgress: Duration
    private var triedEvictionsAgain = false
    /// Copies confirmed in this pass that couldn't be made online-only yet, and when to try them again.
    private var refused = Set<String>()
    private var nextEvictions: Duration
    private var shown = CloudUploadProgress(done: 0, total: 0)
    /// For the pass's last line in Cloud Activity.
    private var confirmedCount = 0, movedCount = 0
    /// Copies the cloud reports an upload error for: since when without a break, and what it says.
    private var erring: [String: (since: Duration, reason: String)] = [:]
    /// When the pass first asked about each copy that waits.
    private var waitingSince: [String: Duration] = [:]
    /// Copies found stuck and sent again; those given up on in an earlier pass, and in this one: these aren't waited for.
    private var stuck = Set<String>(), givenUp = Set<String>(), gaveUp = Set<String>()
    /// The latest confirmation of any copy in the folder (seconds since 1970), and the last in this pass.
    private var latestConfirmation: Double = 0
    private var lastConfirmed: Duration?
    private var photoIDs: [String: Int64] = [:]

    init(
        index: LibraryIndex, root: URL, destination: URL, folder: String, provider: any CloudProvider,
        limits: CloudUploadLimits, speed: CloudUploadSpeed, time: CloudUploadTime, covering: Set<String> = [],
        onMove: @escaping @Sendable (CloudMoveStep) -> Void = { _ in }, activity: CloudActivity = .none,
        progress: @escaping @Sendable (CloudUploadProgress) -> Void
    ) {
        self.activity = activity
        self.onMove = onMove
        self.index = index
        self.root = root
        self.destination = destination
        self.folder = folder
        self.covering = covering
        self.provider = provider
        self.limits = limits
        self.speed = speed
        self.time = time
        self.progress = progress
        tracksUploads = provider.tracksUploads(destination)
        lastProgress = time.now()
        nextEvictions = time.now()
    }

    func run() async throws -> CloudUploadReport {
        let photos = try listPhotos()
        current = Set(photos.flatMap(\.files))
        for photo in photos { for file in photo.files { photoIDs[file] = photo.id } }
        report.total = current.count
        shown.total = current.count
        try loadRecords()
        activity.info(.upload, "Pass started: \(CloudActivity.count(current.count, "file")) in the library, "
            + "\(records.count.formatted()) uploaded before" + (waiting.isEmpty ? "" : ", \(waiting.count.formatted()) not confirmed yet"))
        for record in records.values where !current.contains(record.path) && record.isOurs && record.sha256 != nil {
            moved[record.size, default: []].append(record.path)
        }
        if !moved.isEmpty { deleted = try deletedFiles() }
        if try isFullCheckDue() { try checkEverything() }
        do {
            if tracksUploads { try evictAgain(Array(records.keys)) }  // refused in an earlier pass
            if !waiting.isEmpty {  // copied by an earlier pass
                showWaiting(true)
                _ = try confirm()
                showWaiting(false)
            }
            for photo in photos { try await upload(photo) }
            while !waiting.isEmpty { try await waitForConfirmation() }
            showWaiting(false)
            for _ in 0..<Self.evictionRounds where !refused.isEmpty {
                try await time.sleep(limits.evictionRetryDelay)
                try evictAgain(refused)
            }
        } catch let pause as CloudUploadPause {
            report.paused = pause
            switch pause {
            case .lowDiskSpace:
                activity.warning(.upload, "Paused: low disk space. Less than \(CloudActivity.size(limits.reserve)) would stay free")
            case .noConfirmation: activity.warning(.upload, "Paused: the cloud hasn't confirmed anything for a long time")
            }
        }
        if tracksUploads {
            report.notEvicted = records.values.count { $0.isOurs && $0.confirmedAt != nil && !$0.isEvicted }
        }
        let summary = "\(report.uploaded.formatted()) copied, \(confirmedCount.formatted()) confirmed, \(movedCount.formatted()) moved, "
            + "\(report.failed.formatted()) failed" + (report.notEvicted > 0 ? ", \(report.notEvicted.formatted()) still on this Mac" : "")
        if report.paused != nil {
            activity.warning(.upload, "Pass paused: " + summary)
        } else if report.failed > 0 {
            activity.warning(.upload, "Pass finished: " + summary)
        } else {
            activity.success(.upload, "Pass finished: " + summary)
        }
        // Failures of files that are no longer in the library (moved, deleted) are moot.
        for path in failing where !current.contains(path) { try clearFailure(path) }
        return report
    }

    // MARK: - Uploading

    private func upload(_ photo: Photo) async throws {
        var stamps: [String: Stamp] = [:]
        for file in photo.files {
            // nil: only in the cloud, or gone since indexed
            guard let stamp = FileHash.stamp(Self.url(file, under: root)) else { continue }
            stamps[file] = stamp
            // An original downloaded since the pass began was recorded then.
            if !isUploaded(file, stamp), let now = try storedRecord(file), now.size == stamp.size, now.modified == stamp.modified {
                records[file] = now
                owners[Self.key(now.cloudPath)] = file
            }
        }
        var slots: [String: (number: Int, slot: Slot)] = [:]
        var planError: (any Error)?
        do { slots = try await plan(photo, stamps) } catch {
            if Self.endsPass(error) { throw error }
            planError = error
        }
        for file in photo.files {
            try Task.checkCancellation()
            defer { countDone() }
            guard let stamp = stamps[file] else { continue }
            do {
                if let planError, !isUploaded(file, stamp) { throw planError }
                if let (number, slot) = slots[file] { try await upload(file, stamp, number, slot) }
                if givenUp.contains(file) { report.failed += 1 } else if !gaveUp.contains(file) { try clearFailure(file) }
            } catch {
                if Self.endsPass(error) { throw error }
                recordFailure(file, photoID: photo.id, message: error.localizedDescription)
            }
        }
    }

    /// Where each new or changed file goes. A photo's files get the same number where possible.
    private func plan(_ photo: Photo, _ stamps: [String: Stamp]) async throws -> [String: (number: Int, slot: Slot)] {
        var slots: [String: (number: Int, slot: Slot)] = [:]
        var unplaced: [String] = []
        for file in photo.files {
            guard let stamp = stamps[file], !isUploaded(file, stamp) else { continue }
            if let number = number(of: file) {
                let slot = try await slot(file, stamp, number)
                if !slot.isTaken {
                    slots[file] = (number, slot)
                    continue
                }
            }
            unplaced.append(file)
        }
        var number = photo.files.compactMap { self.number(of: $0) }.max() ?? 1
        while !unplaced.isEmpty {
            var found: [String: Slot] = [:]
            for file in unplaced { found[file] = try await slot(file, stamps[file]!, number) }
            // A version that is there already settles the number, even if another file of the photo is in the way.
            if found.values.allSatisfy({ !$0.isTaken }) || unplaced.contains(where: { $0 != photo.sidecar && found[$0]!.isSame }) {
                for file in unplaced {
                    slots[file] = found[file]!.isTaken
                        ? try await nextSlot(file, stamps[file]!, from: number + 1) : (number, found[file]!)
                }
                break
            }
            number += 1
        }
        // The photo got a new number since its sidecar was uploaded.
        if let sidecar = photo.sidecar, let stamp = stamps[sidecar], let own = slots[sidecar]?.number ?? self.number(of: sidecar) {
            let stem = Self.key((sidecar as NSString).deletingPathExtension)
            let photoNumber = photo.versions.filter { Self.key(($0 as NSString).deletingPathExtension) == stem }
                .compactMap { slots[$0]?.number ?? self.number(of: $0) }.max() ?? 1
            if own < photoNumber { slots[sidecar] = try await nextSlot(sidecar, stamp, from: photoNumber) }
        }
        return slots
    }

    /// Copies the file to a hidden temp name, checks the bytes, then puts it in place.
    private func upload(_ file: String, _ stamp: Stamp, _ number: Int, _ planned: Slot) async throws {
        if case .same(let cloudPath, let cloud, let sha) = planned { return try recordFound(file, stamp, cloudPath, cloud, sha) }
        if case .free(let cloudPath) = planned, try await takeCopyAlong(file, stamp, number, to: cloudPath) { return }
        try await makeRoom(for: stamp.size)
        try checkFolderIsThere()  // or it would be created
        let start = time.now()
        let fm = FileManager.default
        let (temp, sha) = try copyToTemp(file, into: (file as NSString).deletingLastPathComponent)
        defer { try? fm.removeItem(at: temp) }
        // The folder may have changed since it was looked at; then the file gets the next name that fits.
        var (number, slot) = (number, planned)
        while true {
            try Task.checkCancellation()
            switch slot {
            case .same(let cloudPath, let cloud, let known):
                return try recordFound(file, stamp, cloudPath, cloud, known)
            case .replaceable(let cloudPath):
                let target = Self.url(cloudPath, under: destination)
                if let cloud = FileHash.stamp(target), records[file]?.isAsLeft(cloud) == true, try !isOnlyCopy(cloudPath) {
                    // Not `replaceItemAt`, which opens the old copy: one that is only online could be downloaded.
                    guard rename(temp.path, target.path) == 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
                    return try recordCopy(file, stamp, cloudPath, sha, start: start)
                }
            case .free(let cloudPath):
                do {
                    try fm.moveItem(at: temp, to: Self.url(cloudPath, under: destination))  // never replaces a file
                    return try recordCopy(file, stamp, cloudPath, sha, start: start)
                } catch CocoaError.fileWriteFileExists {}
            case .taken: break
            }
            names = [:]
            let next = try await nextSlot(file, stamp, from: number)
            if case .free(let again) = next.slot, case .free(let refused) = slot, again == refused {
                throw CocoaError(.fileWriteFileExists)
            }
            (number, slot) = next
        }
    }

    /// The original copied to a hidden temp name in `cloudFolder`, and checked byte for byte. The caller removes it if it
    /// isn't put in place.
    private func copyToTemp(_ file: String, into cloudFolder: String) throws -> (temp: URL, sha: String) {
        let fm = FileManager.default
        let source = Self.url(file, under: root)
        let folder = Self.url(cloudFolder, under: destination)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let temp = folder.appendingPathComponent(Self.tempPrefix + UUID().uuidString)
        do {
            try fm.copyItem(at: source, to: temp)
            // A photo locked in Finder is copied locked, and could be neither renamed nor removed.
            try fm.setAttributes([.immutable: false], ofItemAtPath: temp.path)
            let sha = try FileHash.sha256(of: source, uncached: true)
            guard try FileHash.sha256(of: temp, uncached: true) == sha else {
                throw CloudUploadError.copyMismatch(source.lastPathComponent)
            }
            return (temp, sha)
        } catch {
            try? fm.removeItem(at: temp)
            throw error
        }
    }

    /// Moves Loupe's copy of a file that has left the library to `cloudPath`, if it has the content of `file`: the file
    /// was moved or renamed. The copy isn't read (it may be online-only), only its record. It never replaces a file: if
    /// the name is taken meanwhile, it gets the next free one. The cloud confirms it again before it counts. False: there
    /// is no such copy, so the file is uploaded.
    private func takeCopyAlong(_ file: String, _ stamp: Stamp, _ number: Int, to cloudPath: String) async throws -> Bool {
        guard let paths = moved[stamp.size], !paths.isEmpty else { return false }
        let sha = try FileHash.sha256(of: Self.url(file, under: root), uncached: true)
        for path in deleted[stamp.size] ?? [] {
            let url = Self.url(path, under: root)
            if try index.cachedSHA256(of: url, hasher: { try FileHash.sha256(of: $0) }) == sha { return false }
        }
        let name = Self.key((file as NSString).lastPathComponent)
        // One of the same name first, as a moved file keeps its name; then the newest.
        let candidates = paths.sorted { a, b in
            let (sameA, sameB) = (Self.key((a as NSString).lastPathComponent) == name, Self.key((b as NSString).lastPathComponent) == name)
            if sameA != sameB { return sameA }
            return (records[a]?.uploadedAt ?? 0) > (records[b]?.uploadedAt ?? 0)
        }
        guard let old = try candidates.first(where: { path in
            guard let record = records[path], record.isOurs, record.sha256 == sha, record.size == stamp.size,
                owners[Self.key(record.cloudPath)] == path, !current.contains(path),
                FileHash.stamp(Self.url(path, under: root)) == nil,  // gone from there
                let cloud = FileHash.stamp(Self.url(record.cloudPath, under: destination)), record.isAsLeft(cloud)
            else { return false }
            return try !isOnlyCopy(record.cloudPath)
        }), let record = records[old] else { return false }
        moved[stamp.size]?.removeAll { $0 == old }
        try checkFolderIsThere()  // or it would be created
        var (number, target) = (number, cloudPath)
        while true {
            try Task.checkCancellation()
            var made: [String] = []
            do {
                made = try Self.makeFolders(for: target, under: destination)
                try Library.moveWithoutReplacing(Self.url(record.cloudPath, under: destination), to: Self.url(target, under: destination))
                break
            } catch CloudOriginalError.nameTaken {
                Self.removeFolders(made, under: destination)
                names = [:]
                let next = try await nextSlot(file, stamp, from: number)
                guard case .free(let again) = next.slot, again != target else { return false }
                (number, target) = (next.number, again)
            } catch {
                Self.removeFolders(made, under: destination)
                return false
            }
        }
        onMove(.moved)
        activity.info(.move, "Moved \(record.cloudPath) → \(target) to follow the library")
        movedCount += 1
        var copy = record
        (copy.path, copy.size, copy.modified, copy.cloudPath, copy.confirmedAt) = (file, stamp.size, stamp.modified, target, nil)
        do { try write(removing: record, adding: copy) } catch {  // the record stays, so the copy goes back
            let (moved, back) = (Self.url(target, under: destination), Self.url(record.cloudPath, under: destination))
            try? Library.moveWithoutReplacing(moved, to: back)
            throw error
        }
        records[old] = nil
        owners[Self.key(record.cloudPath)] = nil
        waiting[old] = nil
        refused.remove(old)
        records[file] = copy
        owners[Self.key(target)] = file
        names = [:]
        Self.removeEmptyFolders(above: record.cloudPath, under: destination)
        if tracksUploads { waiting[file] = time.now() + limits.pollInterval }
        noteProgress()
        return true
    }

    /// Makes the folders `cloudPath` is in. Returns those it made, the outermost first.
    static func makeFolders(for cloudPath: String, under destination: URL) throws -> [String] {
        var made: [String] = []
        var folder = (cloudPath as NSString).deletingLastPathComponent
        while !folder.isEmpty, !FileManager.default.fileExists(atPath: url(folder, under: destination).path) {
            made.insert(folder, at: 0)
            folder = (folder as NSString).deletingLastPathComponent
        }
        try FileManager.default.createDirectory(
            at: url((cloudPath as NSString).deletingLastPathComponent, under: destination), withIntermediateDirectories: true)
        return made
    }

    /// Removes folders `makeFolders` made, if nothing was put in them.
    static func removeFolders(_ made: [String], under destination: URL) {
        for folder in made.reversed() { rmdir(url(folder, under: destination).path) }
    }

    /// Removes the folders around `cloudPath` that are empty now, the deepest first; never the upload folder itself, nor
    /// a folder with anything in it.
    static func removeEmptyFolders(above cloudPath: String, under destination: URL) {
        var folder = (cloudPath as NSString).deletingLastPathComponent
        while !folder.isEmpty, rmdir(url(folder, under: destination).path) == 0 {
            folder = (folder as NSString).deletingLastPathComponent
        }
    }

    // MARK: - Names in the upload folder

    private func nextSlot(_ file: String, _ stamp: Stamp, from first: Int) async throws -> (number: Int, slot: Slot) {
        var number = first
        while true {
            let slot = try await slot(file, stamp, number)
            if !slot.isTaken { return (number, slot) }
            number += 1
        }
    }

    private func slot(_ file: String, _ stamp: Stamp, _ number: Int) async throws -> Slot {
        let wanted = Self.numbered(file, number)
        guard let existing = try existingPath(wanted, preferring: records[file]?.cloudPath) else { return .free(wanted) }
        if let owner = owners[Self.key(existing)], owner != file, current.contains(owner) { return .taken }
        let url = Self.url(existing, under: destination)
        guard let cloud = FileHash.stamp(url) else { return .taken }  // a folder
        guard cloud.size == stamp.size || records[file] != nil else { return .taken }
        if cloud.size == stamp.size, Self.sameTime(cloud.modified, stamp.modified) { return .same(existing, cloud, sha256: nil) }
        if try isOnlyCopy(existing) { return .taken }
        if let record = records[file], record.isOurs, record.cloudPath == existing, record.isAsLeft(cloud) {
            return .replaceable(existing)
        }
        // Only now: reading a file that is only online downloads it.
        guard cloud.size == stamp.size else { return .taken }
        try await waitForSpace(for: cloud.size)
        let sha = try FileHash.sha256(of: url)
        guard try FileHash.sha256(of: Self.url(file, under: root)) == sha else { return .taken }
        return .same(existing, cloud, sha256: sha)
    }

    /// An original that isn't on this Mac: never replaced, nor read for a comparison.
    private func isOnlyCopy(_ cloudPath: String) throws -> Bool { try index.isRecordedOriginal(cloudPath, inFolder: folder) }

    /// The file's path as it is in the upload folder, whatever its case: the volume, or another computer's, may not
    /// tell them apart.
    private func existingPath(_ path: String, preferring own: String?) throws -> String? {
        let folder = (path as NSString).deletingLastPathComponent
        let name = (path as NSString).lastPathComponent
        let found = (try names(in: folder)[Self.key(name)] ?? []).map { folder.isEmpty ? $0 : folder + "/" + $0 }
        return found.first { $0 == own } ?? found.first { $0 == path } ?? found.first
    }

    /// The names in a cloud folder, by `key`, listed once a pass: listing a File Provider folder may ask the server.
    private func names(in folder: String) throws -> [String: [String]] {
        if let known = names[folder] { return known }
        var listed: [String: [String]] = [:]
        do {
            for name in try provider.contents(ofFolder: Self.url(folder, under: destination)) {
                listed[Self.key(name), default: []].append(name)
            }
        } catch CocoaError.fileReadNoSuchFile {}
        names[folder] = listed
        return listed
    }

    /// The number in the file's cloud name; nil if it isn't uploaded.
    private func number(of file: String) -> Int? {
        guard let cloudPath = records[file]?.cloudPath else { return nil }
        guard Self.key(cloudPath) != Self.key(file),
            let match = (cloudPath as NSString).deletingPathExtension.firstMatch(of: /\ \((\d+)\)$/)
        else { return 1 }
        return Int(match.1) ?? 1
    }

    /// `Trip/IMG_1.jpg`, then `Trip/IMG_1 (2).jpg`, `Trip/IMG_1 (3).jpg`…
    static func numbered(_ path: String, _ number: Int) -> String {
        guard number > 1 else { return path }
        let ext = (path as NSString).pathExtension
        return "\((path as NSString).deletingPathExtension) (\(number))" + (ext.isEmpty ? "" : ".\(ext)")
    }

    static func key(_ path: String) -> String { path.precomposedStringWithCanonicalMapping.lowercased() }

    /// Whether `cloudPath` is a name `numbered` gives `path`.
    static func isNamed(_ cloudPath: String, for path: String) -> Bool {
        if key(cloudPath) == key(path) { return true }
        guard let match = (cloudPath as NSString).deletingPathExtension.firstMatch(of: /\ \((\d+)\)$/), let n = Int(match.1)
        else { return false }
        return key(numbered(path, n)) == key(cloudPath)
    }

    /// Also if one of the times is the other in whole seconds, which is all some servers and volumes keep.
    static func sameTime(_ a: Double, _ b: Double) -> Bool {
        abs(a - b) < 0.001 || (abs(a - b) < 1 && (a == a.rounded() || b == b.rounded()))
    }

    private static func url(_ relative: String, under base: URL) -> URL {
        relative.split(separator: "/").reduce(base) { $0.appendingPathComponent(String($1)) }
    }

    // MARK: - Confirmations and space

    /// Waits until the batch has room for the file, the speed limit allows it, and the volume has space for it.
    private func makeRoom(for size: Int64) async throws {
        while !waiting.isEmpty, waiting.count >= limits.maxFiles || waitingBytes + size > maxWaitingBytes {
            try await waitForConfirmation()
        }
        showWaiting(false)
        try await waitForSpeedLimit()
        try await waitForSpace(for: size)
        showWaiting(false)
    }

    /// With a speed limit only ten seconds' worth, or the folder's app would send a whole batch at full speed.
    private var maxWaitingBytes: Int64 {
        speed.bytesPerSecond.map { min(limits.maxBytes, Int64($0 * 10)) } ?? limits.maxBytes
    }

    /// Waits for as long as the last copy takes at the limit, counted from its start. Time lost since then isn't made up
    /// for: each copy counts from when it really began.
    private func waitForSpeedLimit() async throws {
        while let limit = speed.bytesPerSecond, let last = lastCopy {
            let left = last.start + .seconds(Double(last.size) / limit) - time.now()
            guard left > .zero else { return }
            _ = try confirm()
            if !refused.isEmpty, time.now() >= nextEvictions { try evictAgain(refused) }
            let before = time.now()
            try await time.sleep(min(left, .seconds(1)))  // the limit may change
            lastProgress += time.now() - before  // the cloud isn't to blame
        }
    }

    private var waitingBytes: Int64 { waiting.keys.reduce(0) { $0 + (records[$1]?.cloudSize ?? 0) } }

    private func waitForSpace(for size: Int64) async throws {
        var waitedForVolume = false
        while let free = provider.freeSpace(at: destination), free - size < limits.reserve {
            guard tracksUploads else { throw CloudUploadPause.lowDiskSpace }
            if !triedEvictionsAgain {
                triedEvictionsAgain = true
                try evictAgain(Array(records.keys))
            } else if !waiting.isEmpty {
                do { try await waitForConfirmation() } catch CloudUploadPause.noConfirmation {
                    throw CloudUploadPause.lowDiskSpace
                }
            } else if !waitedForVolume {  // it may take a moment to count what was evicted
                waitedForVolume = true
                try await time.sleep(limits.pollInterval)
            } else {
                throw CloudUploadPause.lowDiskSpace
            }
        }
    }

    /// Asks once, and if nothing new was confirmed, waits for a moment.
    private func waitForConfirmation() async throws {
        showWaiting(true)
        let settled = try confirm()
        if !refused.isEmpty, time.now() >= nextEvictions { try evictAgain(refused) }
        if try sendStuckAgain() || settled { return }
        let largest = waiting.keys.compactMap { records[$0]?.cloudSize }.max() ?? 0
        var timeout = max(limits.stallTimeout, .seconds(Double(largest) / limits.slowestUpload))
        // A copy with an error gets the time to be found stuck and sent again.
        if waiting.keys.contains(where: { erring[$0] != nil && records[$0].map(cloudTookOthers) == true }) {
            timeout += limits.stuckAfter
        }
        if time.now() - lastProgress > timeout { throw CloudUploadPause.noConfirmation }
        try await time.sleep(limits.pollInterval)
    }

    /// Sends the stuck copies again, or gives up on those sent `maxResends` times already. Whether there were any.
    private func sendStuckAgain() throws -> Bool {
        let now = time.now()
        var found = false
        for path in waiting.keys.sorted() {
            guard let record = records[path], let reason = stuckReason(path, record, now) else { continue }
            found = true
            activity.warning(.confirm, "\(record.cloudPath) is stuck: \(reason)")
            (erring[path], waitingSince[path]) = (nil, nil)
            guard record.resends < limits.maxResends else {
                giveUp(path, reason)
                continue
            }
            stuck.insert(path)
            shown.stuck = stuck.count
            do { try resend(path, record) } catch {
                if Self.endsPass(error) { throw error }
                if let id = photoIDs[path] { recordFailure(path, photoID: id, message: error.localizedDescription) }
            }
        }
        if found { progress(shown) }
        return found
    }

    /// Why the copy is stuck, if it is: the cloud reported an upload error for `stuckAfter` without a break, or hasn't
    /// confirmed it for far longer than its size needs while it confirms other files. Only once the cloud has confirmed
    /// something since the copy was made: one that is offline or closed confirms nothing, and the pass pauses instead.
    private func stuckReason(_ path: String, _ record: Record, _ now: Duration) -> String? {
        guard record.isOurs, record.confirmedAt == nil, cloudTookOthers(record) else { return nil }
        if let error = erring[path], now - error.since >= limits.stuckAfter { return error.reason }
        guard let since = waitingSince[path], let last = lastConfirmed, last > since, now - last < limits.stuckAfter
        else { return nil }
        let waited = now - since
        guard waited >= (limits.stuckAfter + .seconds(Double(record.cloudSize) / limits.slowestUpload)) * 3 else { return nil }
        let units: Set<Duration.UnitsFormatStyle.Unit> = [.hours, .minutes, .seconds]
        return "the cloud hasn't confirmed it in \(waited.formatted(.units(allowed: units, width: .wide, maximumUnitCount: 2))) "
            + "while it confirms other files"
    }

    /// Whether the cloud has confirmed a copy since this one was made, or the copy was sent again already.
    private func cloudTookOthers(_ record: Record) -> Bool { record.resends > 0 || latestConfirmation > record.uploadedAt }

    /// Removes Loupe's copy and copies the original again to the same name, which the cloud takes as a new file. Only a
    /// copy that is unconfirmed and as Loupe left it, of an original that hasn't changed; otherwise the pass stops
    /// waiting for it, and a later one looks at it again. The try is written down before anything is removed. If Loupe
    /// stops before the new copy is in place, the next pass finds the copy gone and uploads it again (`confirm`).
    private func resend(_ path: String, _ record: Record) throws {
        let target = Self.url(record.cloudPath, under: destination)
        guard let cloud = FileHash.stamp(target), record.isAsLeft(cloud),
            let stamp = FileHash.stamp(Self.url(path, under: root)), stamp.size == record.size, stamp.modified == record.modified,
            try !isOnlyCopy(record.cloudPath)
        else {
            waiting[path] = nil
            stuck.remove(path)
            shown.stuck = stuck.count
            return
        }
        var counted = record
        counted.resends += 1
        try save(counted)
        activity.info(.upload, "Sending \(record.cloudPath) again (\(counted.resends) of \(limits.maxResends))")
        try checkFolderIsThere()
        let start = time.now()
        let fm = FileManager.default
        try fm.removeItem(at: target)
        let (temp, sha) = try copyToTemp(path, into: (record.cloudPath as NSString).deletingLastPathComponent)
        defer { try? fm.removeItem(at: temp) }
        try fm.moveItem(at: temp, to: target)  // never replaces a file
        try recordCopy(path, stamp, record.cloudPath, sha, start: start, resends: counted.resends)
    }

    /// Stops waiting for a copy the cloud couldn't upload even when sent again. It stays as it is, Unable to Upload lists
    /// it with the cloud's reason, and later passes don't wait for it until Retry Upload (`retryGivenUpUploads`).
    private func giveUp(_ path: String, _ reason: String) {
        waiting[path] = nil
        stuck.remove(path)
        shown.stuck = stuck.count
        guard let id = photoIDs[path] else { return }  // no longer in the library
        gaveUp.insert(path)
        report.givenUp += 1
        recordFailure(
            path, photoID: id,
            message: "The cloud couldn't upload it, even sent again \(CloudActivity.count(limits.maxResends, "time")): \(reason)")
    }

    /// Asks about the copies that wait, and makes the confirmed ones online-only. Whether any is settled.
    private func confirm() throws -> Bool {
        let now = time.now()
        var settled = false
        for (path, askAt) in waiting where askAt <= now {
            try Task.checkCancellation()
            guard var record = records[path] else { continue }
            let url = Self.url(record.cloudPath, under: destination)
            if let cloud = FileHash.stamp(url) {
                if !record.isAsLeft(cloud) {
                    record.isOurs = false  // someone else's now
                    activity.warning(.confirm, "\(record.cloudPath) was changed in the upload folder; it is no longer Loupe's copy")
                } else if provider.isUploaded(url) {
                    record.isEvicted = evict(url, record.cloudPath)
                    if !record.isEvicted { refused.insert(path) }
                    record.confirmedAt = Date().timeIntervalSince1970
                    lastConfirmed = now
                    confirmedCount += 1
                    activity.success(
                        .confirm, "Confirmed \(record.cloudPath)" + (record.isEvicted ? ", now online-only" : ", still on this Mac"))
                } else {
                    if waitingSince[path] == nil { waitingSince[path] = now }
                    if let reason = provider.uploadError(url) {
                        erring[path] = (erring[path]?.since ?? now, reason)
                    } else {
                        erring[path] = nil
                    }
                    continue
                }
                try save(record)
            } else {  // removed in the cloud before it was confirmed: uploaded again
                try checkFolderIsThere()
                try forget(record)
                activity.warning(.confirm, "\(record.cloudPath) was removed before the cloud confirmed it; it is uploaded again")
            }
            waiting[path] = nil
            (erring[path], waitingSince[path]) = (nil, nil)
            if stuck.remove(path) != nil { shown.stuck = stuck.count }
            settled = true
            noteProgress()
        }
        return settled
    }

    /// Tries the copies among `paths` that Loupe made, that are confirmed, and that couldn't be made online-only before.
    /// One that isn't as Loupe left it is left alone, and so is one that was evicted and has been opened since.
    private func evictAgain(_ paths: some Sequence<String>) throws {
        var refusedInARow = 0
        for path in paths {
            try Task.checkCancellation()
            guard var record = records[path], record.isOurs, record.confirmedAt != nil, !record.isEvicted else {
                refused.remove(path)
                continue
            }
            let url = Self.url(record.cloudPath, under: destination)
            guard let cloud = FileHash.stamp(url), record.isAsLeft(cloud), provider.isUploaded(url) else { continue }
            if evict(url, record.cloudPath) {
                record.isEvicted = true
                activity.info(.confirm, "Made \(record.cloudPath) online-only")
                try save(record)
                refused.remove(path)
                refusedInARow = 0
            } else {
                refusedInARow += 1
                if refusedInARow == Self.mostRefusalsInARow { break }  // it refuses everything now
            }
        }
        nextEvictions = time.now() + limits.evictionRetryDelay
    }

    /// The first refusal of a pass is logged; later ones are only counted at its end.
    private func evict(_ url: URL, _ cloudPath: String) -> Bool {
        do {
            try provider.evict(url)
            return true
        } catch {
            if report.evictionRefusal == nil {
                let error = error as NSError
                let inner = (error.userInfo[NSUnderlyingErrorKey] as? NSError).map { " (\($0.domain) \($0.code))" } ?? ""
                report.evictionRefusal = "\(error.domain) \(error.code)\(inner)"
                activity.warning(
                    .confirm, "The cloud refused to make \(cloudPath) online-only (\(report.evictionRefusal!)); Loupe tries again later")
            }
            return false
        }
    }

    private func checkFolderIsThere() throws {
        guard FileManager.default.fileExists(atPath: destination.path) else {
            throw CloudUploadError.folderUnavailable(destination)
        }
    }

    // MARK: - Records

    private func isUploaded(_ file: String, _ stamp: Stamp) -> Bool {
        records[file].map { $0.size == stamp.size && $0.modified == stamp.modified } ?? false
    }

    private func storedRecord(_ file: String) throws -> Record? {
        try index.dbPool.read {
            try Record.filter(sql: "folder = ? AND path = ?", arguments: [folder, file]).fetchOne($0)
        }
    }

    /// `resends`: how often the file was sent again, if this is one of those times.
    private func recordCopy(
        _ file: String, _ stamp: Stamp, _ cloudPath: String, _ sha: String, start: Duration, resends: Int = 0
    ) throws {
        lastCopy = (start, stamp.size)
        let cloud = FileHash.stamp(Self.url(cloudPath, under: destination)) ?? stamp
        try save(Record(
            folder: folder, path: file, size: stamp.size, modified: stamp.modified, cloudPath: cloudPath,
            cloudSize: cloud.size, cloudModified: cloud.modified, isOurs: true, sha256: sha,
            downloadedAt: records[file]?.downloadedAt, resends: resends))
        givenUp.remove(file)
        gaveUp.remove(file)
        let name = (cloudPath as NSString).lastPathComponent, parent = (cloudPath as NSString).deletingLastPathComponent
        if names[parent]?[Self.key(name)]?.contains(name) != true {
            names[parent, default: [:]][Self.key(name), default: []].append(name)
        }
        if tracksUploads { waiting[file] = time.now() + limits.pollInterval }
        noteProgress()
        report.uploaded += 1
        activity.info(.upload, "Copied \(file == cloudPath ? file : "\(file) → \(cloudPath)") (\(CloudActivity.size(stamp.size)))")
    }

    /// The file was there already. It is Loupe's only if Loupe uploaded it for a photo that has since been moved here
    /// (renamed in case only).
    private func recordFound(_ file: String, _ stamp: Stamp, _ cloudPath: String, _ cloud: Stamp, _ sha: String?) throws {
        var record = Record(
            folder: folder, path: file, size: stamp.size, modified: stamp.modified, cloudPath: cloudPath,
            cloudSize: cloud.size, cloudModified: cloud.modified, isOurs: false, sha256: sha)
        waiting[file] = nil
        if let owner = owners[Self.key(cloudPath)], owner != file, let old = records[owner], old.isAsLeft(cloud) {
            record.isOurs = old.isOurs
            record.confirmedAt = old.confirmedAt
            record.isEvicted = old.isEvicted
            waiting[file] = waiting.removeValue(forKey: owner)
            try forget(old)
        } else if let old = try movedHere(file, stamp, cloud) {
            // Loupe moved it here, and was cut off before it wrote that down. Confirmed again, as after any move.
            record.isOurs = true
            record.sha256 = old.sha256
            record.uploadedAt = old.uploadedAt
            if tracksUploads { waiting[file] = time.now() + limits.pollInterval }
            moved[old.size]?.removeAll { $0 == old.path }
            waiting[old.path] = nil
            try forget(old)
        }
        if tracksUploads, record.confirmedAt == nil, !record.isOurs,
            provider.isUploaded(Self.url(cloudPath, under: destination))
        {
            record.confirmedAt = Date().timeIntervalSince1970
        }
        try save(record)
        activity.info(.upload, "\(cloudPath) is in the upload folder already" + (file == cloudPath ? "" : " for \(file)"))
    }

    /// Loupe's record of a copy that isn't where it was, with what was found at another place (size and time) and the
    /// content of `file`: the copy was moved there.
    private func movedHere(_ file: String, _ stamp: Stamp, _ cloud: Stamp) throws -> Record? {
        let paths = (moved[stamp.size] ?? []).filter { path in
            guard let record = records[path], record.isOurs, record.isAsLeft(cloud), !current.contains(path) else { return false }
            return FileHash.stamp(Self.url(record.cloudPath, under: destination)) == nil
        }
        guard !paths.isEmpty else { return nil }
        let sha = try FileHash.sha256(of: Self.url(file, under: root), uncached: true)
        return paths.lazy.compactMap { self.records[$0] }.first { $0.sha256 == sha }
    }

    // These write synchronously: an asynchronous write fails once the task is cancelled, and a file that was just put
    // in place would not be known as Loupe's.

    private func save(_ record: Record) throws {
        try index.dbPool.write { try record.insert($0) }
        if let confirmed = record.confirmedAt { latestConfirmation = max(latestConfirmation, confirmed) }
        records[record.path] = record
        owners[Self.key(record.cloudPath)] = record.path
    }

    private func write(removing old: Record, adding new: Record) throws {
        try index.dbPool.write { db in
            _ = try old.delete(db)
            try new.insert(db)
        }
    }

    private func forget(_ record: Record) throws {
        _ = try index.dbPool.write { try record.delete($0) }
        records[record.path] = nil
        owners[Self.key(record.cloudPath)] = nil
    }

    private func recordFailure(_ file: String, photoID: Int64, message: String) {
        try? index.dbPool.write { db in
            try db.execute(
                sql: "INSERT OR REPLACE INTO upload_failure(path, photoId, message, failedAt) VALUES (?, ?, ?, ?)",
                arguments: [file, photoID, message, Date().timeIntervalSince1970])
        }
        failing.insert(file)
        report.failed += 1
        activity.error(.upload, "Couldn't upload \(file): \(message)")
        if report.firstFailure == nil { report.firstFailure = "\((file as NSString).lastPathComponent): \(message)" }
    }

    private func clearFailure(_ file: String) throws {
        guard failing.remove(file) != nil else { return }
        try index.dbPool.write { try $0.execute(sql: "DELETE FROM upload_failure WHERE path = ?", arguments: [file]) }
    }

    private static func endsPass(_ error: any Error) -> Bool {
        error is CancellationError || error is CloudUploadPause || (error as? CloudUploadError)?.isFolderUnavailable == true
    }

    // MARK: - Progress

    private func countDone() {
        shown.done += 1
        if shown.done % 25 == 0 || shown.done == shown.total { progress(shown) }
    }

    private func noteProgress() {
        lastProgress = time.now()
        shown.lastProgress = Date()
        progress(shown)
    }

    private func showWaiting(_ isWaiting: Bool) {
        guard shown.isWaiting != isWaiting else { return }
        shown.isWaiting = isWaiting
        if isWaiting {
            activity.info(.confirm, "Waiting for the cloud to confirm \(CloudActivity.count(waiting.count, "file")) "
                + "(\(CloudActivity.size(waitingBytes)))")
        }
        progress(shown)
    }

    // MARK: - Starting a pass

    private func loadRecords() throws {
        // Records from before v12 don't name their folder. They are this one's if the copy is here as it was left;
        // otherwise the file is looked at like a new one.
        let older = try index.dbPool.read { try Record.filter(sql: "folder = ''").fetchAll($0) }
        if !older.isEmpty {
            let ours = older.compactMap { record -> Record? in
                guard let cloud = FileHash.stamp(Self.url(record.cloudPath, under: destination)), record.isAsLeft(cloud)
                else { return nil }
                var record = record
                record.folder = folder
                record.cloudModified = cloud.modified
                return record
            }
            try index.dbPool.write { db in
                for record in ours { try record.insert(db) }
                try db.execute(sql: "DELETE FROM upload_state WHERE folder = ''")
            }
        }
        let loaded = try index.dbPool.read { db in
            (try Record.filter(sql: "folder = ?", arguments: [folder]).fetchAll(db),
             try String.fetchSet(db, sql: "SELECT path FROM upload_failure"))
        }
        failing = loaded.1
        for record in loaded.0 {
            records[record.path] = record
            owners[Self.key(record.cloudPath)] = record.path
            if let confirmed = record.confirmedAt { latestConfirmation = max(latestConfirmation, confirmed) }
            guard tracksUploads, record.isOurs, record.confirmedAt == nil else { continue }
            // Given up on in an earlier pass, and still listed under Unable to Upload.
            if record.resends >= limits.maxResends, failing.contains(record.path) {
                givenUp.insert(record.path)
            } else {
                waiting[record.path] = time.now()
            }
        }
    }

    /// Whether this pass is a full check: the folder never had one, or the last is `fullCheckInterval` ago (or in the
    /// future, as after the Mac's clock was changed).
    private func isFullCheckDue() throws -> Bool {
        guard let last = try index.lastFullCheck(ofFolder: folder) else { return true }
        return !(0..<limits.fullCheckInterval).contains(Date().timeIntervalSince(last))
    }

    /// What only a full check does, as it looks at every folder and copy: removes the temp files that an interrupted
    /// pass left, and compares each copy the pass doesn't wait for with Loupe's record of it (no listing, nothing
    /// read). Other passes trust the record. The folders listed here aren't listed again in this pass.
    private func checkEverything() throws {
        let paths = current.union(records.values.map(\.cloudPath))
        let folders = Set(paths.map { ($0 as NSString).deletingLastPathComponent })
        activity.info(.upload, "Full check started (\(CloudActivity.count(folders.count, "folder")))")
        try removeStaleTempFiles(in: folders)
        let (checked, found) = try checkCopies()
        let now = Date()
        try index.setLastFullCheck(now, ofFolder: folder)
        let next = now.addingTimeInterval(limits.fullCheckInterval).formatted(date: .abbreviated, time: .shortened)
        activity.success(.upload, "Full check finished (\(CloudActivity.count(folders.count, "folder")), "
            + (checked == 1 ? "1 copy" : "\(checked.formatted()) copies") + " checked, "
            + (found == 0 ? "none" : found.formatted()) + " missing or changed); next one \(next)")
    }

    /// Loupe's record of each copy against what is in the upload folder now. A copy that is gone is forgotten, so the
    /// photo is uploaded again in this pass; one whose size changed too, so the photo goes next to it as `IMG_1 (2).jpg`;
    /// one changed otherwise is no longer Loupe's, and stays. Not for an original that is only in the cloud: Loupe
    /// can't upload it again, so it only says so. How many were compared, and found missing or changed.
    private func checkCopies() throws -> (checked: Int, found: Int) {
        var checked = 0, found = 0
        for (path, record) in records.sorted(by: { $0.key < $1.key })
        where current.contains(path) && waiting[path] == nil && !givenUp.contains(path) {
            try Task.checkCancellation()
            checked += 1
            let cloud = FileHash.stamp(Self.url(record.cloudPath, under: destination))
            if let cloud, record.isAsLeft(cloud) { continue }
            found += 1
            if try isOnlyCopy(record.cloudPath) {
                activity.error(.upload, "\(record.cloudPath) is " + (cloud == nil ? "missing from" : "changed in")
                    + " the upload folder, and its original isn't on this Mac")
            } else if let cloud, cloud.size == record.cloudSize {
                var changed = record
                changed.isOurs = false
                try save(changed)
                activity.warning(.upload, "\(record.cloudPath) was changed in the upload folder; it is no longer Loupe's copy")
            } else {
                try forget(record)
                activity.warning(.upload, "\(record.cloudPath) is " + (cloud == nil ? "missing from" : "changed in")
                    + " the upload folder; the photo is uploaded again")
            }
        }
        return (checked, found)
    }

    /// Only in the folders Loupe uploads to. A temp file keeps its original's dates, so its age is the time its
    /// attributes were last changed.
    private func removeStaleTempFiles(in folders: Set<String>) throws {
        let fm = FileManager.default
        for folder in folders.sorted() {
            try Task.checkCancellation()
            let url = Self.url(folder, under: destination)
            for name in ((try? names(in: folder)) ?? [:]).values.joined()
            where name.hasPrefix(Self.tempPrefix) && UUID(uuidString: String(name.dropFirst(Self.tempPrefix.count))) != nil {
                let temp = url.appendingPathComponent(name)
                var st = stat()
                guard lstat(temp.path, &st) == 0,
                    Date().timeIntervalSince1970 - Double(st.st_ctimespec.tv_sec) > limits.staleTempAge
                else { continue }
                try? fm.setAttributes([.immutable: false], ofItemAtPath: temp.path)
                try? fm.removeItem(at: temp)
            }
        }
    }

    /// The versions in Recently Deleted, by size.
    private func deletedFiles() throws -> [Int64: [String]] {
        let name = LibrarySettings.recentlyDeletedFolderName
        let rows = try index.dbPool.read { db in
            try Row.fetchAll(
                db, sql: """
                    SELECT v.path, v.size FROM version v JOIN photo p ON p.id = v.photoId \
                    WHERE p.folderPath = ? OR p.folderPath LIKE ? ESCAPE '\\'
                    """, arguments: [name, LibraryIndex.escapeLike(name) + "/%"])
        }
        return Dictionary(grouping: rows, by: { $0["size"] as Int64 }).mapValues { $0.map { $0["path"] as String } }
    }

    /// Every version and each photo's sidecar, outside Recently Deleted and connected folders. Not a version whose content
    /// is in a connected cloud folder (`covering`).
    private func listPhotos() throws -> [Photo] {
        let deleted = LibrarySettings.recentlyDeletedFolderName
        let rows = try index.dbPool.read { db in
            try Row.fetchAll(
                db,
                sql: """
                    SELECT p.id, p.stem, v.path, v.size FROM version v JOIN photo p ON p.id = v.photoId \
                    WHERE p.connectedFolder IS NULL AND NOT (p.folderPath = ? OR p.folderPath LIKE ? ESCAPE '\\') \
                    ORDER BY p.id, v.id
                    """,
                arguments: [deleted, LibraryIndex.escapeLike(deleted) + "/%"])
        }
        let covered = try index.coveredByConnected(rows.map { ($0["path"], $0["size"]) }, root: root, folders: covering)
        var photos: [Photo] = []
        for row in rows {
            let id: Int64 = row["id"], path: String = row["path"], stem: String = row["stem"]
            if photos.last?.id != id {
                let folder = (path as NSString).deletingLastPathComponent
                let sidecar = folder.isEmpty ? stem + ".xmp" : folder + "/" + stem + ".xmp"
                let exists = FileManager.default.fileExists(atPath: Self.url(sidecar, under: root).path)
                photos.append(Photo(id: id, sidecar: exists ? sidecar : nil))
            }
            if !covered.contains(path) { photos[photos.count - 1].versions.append(path) }
        }
        return photos
    }
}
