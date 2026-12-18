import Foundation

/// A photo whose originals were moved to the holding folder: enough to bring each back to its photo.
struct HeldPhoto: Codable, Equatable, Sendable {
    struct File: Codable, Equatable, Sendable {
        /// Where it was in the library, root-relative. It has the same path in its day's folder.
        var path: String
        var size: Int64
        var sha256: String
        var cloudPath: String
    }

    /// A UUID; the record is named after it.
    var id: String
    /// The photo in the cloud manifest, which knows where it is now.
    var entryID: String
    /// The upload folder's real path.
    var cloudFolder: String
    var files: [File]
    /// For people, as the Mac's clock said.
    var removedAt: Double
    /// The holding clock's time when the last of the files had been moved. Nil: the move was never finished, so the files
    /// go back.
    var countedFrom: Double?
    /// One of the files isn't the original any more. They stay here until the user decides.
    var isDamaged: Bool?

    var isValid: Bool {
        func isSafe(_ path: String) -> Bool {
            path.split(separator: "/", omittingEmptySubsequences: false)
                .allSatisfy { !$0.isEmpty && !$0.hasPrefix(".") && !$0.contains("\0") }
        }
        return UUID(uuidString: id) != nil && !files.isEmpty && cloudFolder.hasPrefix("/")
            && files.allSatisfy { isSafe($0.path) && isSafe($0.cloudPath) && $0.sha256.count == 64 && $0.size >= 0 }
            && countedFrom.map { $0.isFinite && $0 >= 0 } ?? true
    }
}

/// A record and the day's folder it is in.
struct Held: Equatable, Sendable {
    var photo: HeldPhoto
    var day: URL

    func url(of file: HeldPhoto.File) -> URL { Library.url(file.path, in: day) }
    var recordURL: URL { day.appendingPathComponent(HoldingFolder.recordsName).appendingPathComponent(photo.id + ".json") }
    /// The files that are still here, readable or not.
    var present: [HeldPhoto.File] { photo.files.filter { HoldingFolder.isFile(url(of: $0)) } }
}

extension CloudManifestOnDisk {
    /// What the manifest says about a held file.
    func file(_ file: HeldPhoto.File, of photo: HeldPhoto) -> CloudOriginal.File? {
        guard let entry = entries[photo.entryID], entry.cloudFolder == photo.cloudFolder else { return nil }
        return entry.files.first { $0.cloudPath == file.cloudPath && $0.sha256 == file.sha256 && $0.size == file.size }
    }
}

/// How long originals have waited. The Mac's own clock isn't asked, as it can be wrong or changed: this one adds up the time
/// the Mac has really been running, asleep or not. While the Mac is off, or between the last look and a restart, it stands
/// still, so a wait can only get longer.
struct HoldingClock: Codable, Equatable, Sendable {
    /// Seconds.
    var total: Double = 0
    /// The boot and its uptime when `total` was last added to.
    var boot: String?
    var uptime: Double = 0
    /// The hour that is running: when it began, and what was removed and read in it.
    var runFrom: Double?
    var runPhotos = 0
    var runBytes: Int64 = 0
    var runRead: Int64 = 0
    /// The automatic run of this hour has been.
    var hasRun = false

    mutating func beginHour() { (runFrom, runPhotos, runBytes, runRead, hasRun) = (total, 0, 0, 0, false) }

    mutating func advance(to now: HoldingTime.Reading) {
        if let boot, boot == now.boot, now.uptime > uptime { total += now.uptime - uptime }
        (boot, uptime) = (now.boot, now.uptime)
    }

    /// Nil: its move was never finished.
    func waited(_ photo: HeldPhoto) -> Double? { photo.countedFrom.map { max(total - $0, 0) } }
}

/// The Mac's uptime, which nobody can set. Tests use a fake one.
struct HoldingTime: Sendable {
    struct Reading: Sendable {
        var boot: String?
        var uptime: Double
    }
    var read: @Sendable () -> Reading

    static let system = HoldingTime(read: {
        var size = 0
        var boot: String?
        if sysctlbyname("kern.bootsessionuuid", nil, &size, nil, 0) == 0, size > 1 {
            var bytes = [UInt8](repeating: 0, count: size)
            if sysctlbyname("kern.bootsessionuuid", &bytes, &size, nil, 0) == 0 {
                boot = String(decoding: bytes.prefix { $0 != 0 }, as: UTF8.self)
            }
        }
        // Goes on while the Mac sleeps.
        return Reading(boot: boot, uptime: Double(clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)) / 1e9)
    })
}

/// `.loupe/cloud/removed`: originals taken out of the library, kept for seven days in a folder per day, under the names they
/// had. A hidden `.records` in each day's folder says what they are. Only `OriginalRemoval` deletes originals here.
final class HoldingFolder: @unchecked Sendable {
    static let waitingTime: Double = 7 * 86400
    static let recordsName = ".records"

    let root: URL
    let directory: URL
    /// Set before the library is used (tests).
    var time = HoldingTime.system
    private let lock = NSLock()

    init(root: URL) {
        self.root = root
        directory = CloudRecords.directory(in: root).appendingPathComponent("removed", isDirectory: true)
    }

    func contains(_ url: URL) -> Bool { url.path.hasPrefix(directory.path + "/") }

    // MARK: - Records

    /// The day folders, by name. Links aren't followed.
    private func days() -> [URL] {
        ((try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []).sorted()
            .filter { !$0.hasPrefix(".") }.map { directory.appendingPathComponent($0, isDirectory: true) }.filter(Self.isFolder)
    }

    private static func isFolder(_ url: URL) -> Bool {
        var st = stat()
        return lstat(url.path, &st) == 0 && st.st_mode & S_IFMT == S_IFDIR
    }

    static func isFile(_ url: URL) -> Bool {
        var st = stat()
        return lstat(url.path, &st) == 0 && st.st_mode & S_IFMT == S_IFREG
    }

    /// Everything recorded, the oldest day first. A record that can't be read is left out: `strays()` has its files.
    func all() -> [Held] {
        days().flatMap { day in
            ((try? FileManager.default.contentsOfDirectory(atPath: day.appendingPathComponent(Self.recordsName).path)) ?? []).sorted()
                .filter { $0.hasSuffix(".json") }.compactMap { Self.read(day, String($0.dropLast(5))) }
        }
    }

    private static func read(_ day: URL, _ id: String) -> Held? {
        let url = day.appendingPathComponent(recordsName).appendingPathComponent(id + ".json")
        guard let data = try? Data(contentsOf: url), let photo = try? JSONDecoder().decode(HeldPhoto.self, from: data),
            photo.isValid, photo.id == id
        else { return nil }
        return Held(photo: photo, day: day)
    }

    func isOnDisk(_ held: Held) -> Bool { Self.read(held.day, held.photo.id) == held }

    /// Files in the days' folders that no readable record names, with the path they had in the library.
    func strays() -> [(url: URL, path: String)] {
        let known = Set(all().flatMap { held in held.photo.files.map { PhotoPath.key(held.url(of: $0).path) } })
        return days().flatMap { day -> [(url: URL, path: String)] in
            guard let paths = FileManager.default.enumerator(atPath: day.path) else { return [] }
            return paths.compactMap { $0 as? String }
                .filter { path in !path.split(separator: "/").contains { $0.hasPrefix(".") } }
                .map { (Library.url($0, in: day), $0) }
                .filter { !known.contains(PhotoPath.key($0.0.path)) && Self.isFile($0.0) }
        }
    }

    private enum PhotoPath {
        static func key(_ path: String) -> String { path.precomposedStringWithCanonicalMapping.lowercased() }
    }

    // MARK: - Writing

    /// Writes down that a photo's originals are about to be moved here, and makes the folders for them.
    func begin(_ entry: CloudOriginal, at date: Date) throws -> Held {
        let fm = FileManager.default
        let files = entry.files.map { HeldPhoto.File(path: $0.path, size: $0.size, sha256: $0.sha256, cloudPath: $0.cloudPath) }
        let photo = HeldPhoto(
            id: UUID().uuidString, entryID: entry.id, cloudFolder: entry.cloudFolder, files: files,
            removedAt: date.timeIntervalSince1970, countedFrom: nil)
        guard photo.isValid else { throw CocoaError(.fileWriteInvalidFileName) }
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        let readMe = directory.appendingPathComponent("README.txt")
        if !fm.fileExists(atPath: readMe.path) { try Data(Self.readMe.utf8).write(to: readMe, options: .withoutOverwriting) }

        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        let parts = calendar.dateComponents([.year, .month, .day], from: date)
        let name = String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
        for n in 1...1000 {
            let held = Held(
                photo: photo, day: directory.appendingPathComponent(n == 1 ? name : "\(name) (\(n))", isDirectory: true))
            let urls = files.map(held.url)
            // Removed and brought back earlier that day, perhaps as another file.
            guard !urls.contains(where: { (try? $0.checkResourceIsReachable()) == true }),
                (try? fm.createDirectory(at: urls[0].deletingLastPathComponent(), withIntermediateDirectories: true)) != nil
            else { continue }
            try fm.createDirectory(at: held.recordURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try write(held)
            return held
        }
        throw CocoaError(.fileWriteFileExists)
    }

    /// All its files are here: the seven days begin.
    func finish(_ held: Held) throws -> Held {
        var held = held
        held.photo.countedFrom = try tick().total
        try write(held)
        return held
    }

    func noteDamage(_ held: Held) {
        var held = held
        held.photo.isDamaged = true
        try? write(held)
    }

    private func write(_ held: Held) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        try CloudRecords.writeDurably(try encoder.encode(held.photo), to: held.recordURL)
        guard isOnDisk(held) else { throw CocoaError(.fileWriteUnknown) }
    }

    /// Forgets a photo none of whose files are here any more, and removes the folders that are empty now.
    func forget(_ held: Held) {
        guard held.present.isEmpty else { return }
        try? FileManager.default.removeItem(at: held.recordURL)
        prune(held.day)
    }

    /// Damaged records of days that have no files left go with their folder.
    func pruneAll() { days().forEach(prune) }

    private func prune(_ day: URL) {
        let fm = FileManager.default
        guard let paths = fm.enumerator(atPath: day.path)?.compactMap({ $0 as? String }) else { return }
        var left = false
        // The deepest first. `rmdir` removes empty folders only.
        for path in paths.sorted(by: { $0.utf8.count > $1.utf8.count }) where !path.hasPrefix(Self.recordsName) {
            let url = day.appendingPathComponent(path)
            if Self.isFolder(url) {
                if rmdir(url.path) != 0 { left = true }
            } else if url.lastPathComponent == ".DS_Store" {
                try? fm.removeItem(at: url)
            } else {
                left = true
            }
        }
        guard !left else { return }
        let records = day.appendingPathComponent(Self.recordsName)
        if all().contains(where: { $0.day == day }) { return }  // a move that is just beginning
        try? fm.removeItem(at: records)
        rmdir(day.path)
    }

    static let readMe = """
        Loupe moved these original photos and videos out of your library, because your cloud has them.
        They stay here for at least 7 days. Then Loupe checks the cloud again and deletes them from this Mac.

        To get them back, choose Settings > Cloud > Put All Back in Loupe.

        Without Loupe: each folder here is the day its files were removed. Inside it, every file is in the same folder
        and has the same name as in your library. Quit Loupe, then move the files to the same folders in your library.
        Loupe recognizes them the next time it opens.

        """

    // MARK: - The clock

    private var clockURL: URL { directory.appendingPathComponent(".clock.json") }

    /// Adds the time since the last look, and `change`, and saves it.
    @discardableResult
    func tick(_ change: (inout HoldingClock) -> Void = { _ in }) throws -> HoldingClock {
        try lock.withLock {
            var clock = (try? JSONDecoder().decode(HoldingClock.self, from: Data(contentsOf: clockURL))) ?? HoldingClock()
            if !clock.total.isFinite || clock.total < 0 { clock = HoldingClock() }
            // Lost or damaged: it was at least here. What waits then waits longer, never shorter.
            if clock.boot == nil { clock.total = max(clock.total, all().compactMap(\.photo.countedFrom).max() ?? 0) }
            clock.advance(to: time.read())
            change(&clock)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try CloudRecords.writeDurably(try JSONEncoder().encode(clock), to: clockURL)
            return clock
        }
    }
}
