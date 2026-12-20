import CryptoKit
import Foundation
import GRDB
import Testing
import LoupeCore
import LoupeTestSupport
@testable import LoupeIndex

/// Anything in any order: edits, moves, clouds that fail or lie, crashes, wrong clocks, relaunches. After each, every
/// original must be in the library, in the holding folder, or in the cloud with an entry that leads to it.
///
/// `LOUPE_RANDOM_RUNS` sets how many runs, `LOUPE_RANDOM_SEED` repeats one.
@Suite(.serialized) struct RandomRemovalTests {
    @Test func noOriginalIsEverLost() async throws {
        let environment = ProcessInfo.processInfo.environment
        if let seed = environment["LOUPE_RANDOM_SEED"].flatMap(UInt64.init) { return await RandomRun(seed: seed).run(steps: 60) }
        let runs = environment["LOUPE_RANDOM_RUNS"].flatMap(Int.init) ?? 12
        let totals = RandomRun.Totals()
        await withTaskGroup(of: Void.self) { group in
            for n in 0..<runs {
                if n >= (environment["LOUPE_RANDOM_RUNS"] == nil ? 1 : 6) { await group.next() }
                group.addTask { await RandomRun(seed: .random(in: 0 ... .max), totals: totals).run(steps: 60) }
            }
        }
        print("Random removals: \(runs) runs, \(totals.text)")
        // The test must have tested something.
        #expect(totals.value("removed") > 0 && totals.value("crashed") > 0)
    }
}

private struct SplitMix: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9e37_79b9_7f4a_7c15
        var z = state
        z = (z ^ (z >> 30)) &* 0xbf58_476d_1ce4_e5b9
        z = (z ^ (z >> 27)) &* 0x94d0_49bb_1331_11eb
        return z ^ (z >> 31)
    }
}

private final class RandomRun: @unchecked Sendable {
    final class Totals: @unchecked Sendable {
        private let lock = NSLock()
        private var counts: [String: Int] = [:]
        func add(_ name: String, _ n: Int = 1) { lock.withLock { counts[name, default: 0] += n } }
        func value(_ name: String) -> Int { lock.withLock { counts[name] ?? 0 } }
        var text: String { lock.withLock { counts.sorted { $0.key < $1.key }.map { "\($0.value) \($0.key)" }.joined(separator: ", ") } }
    }

    private let seed: UInt64
    private let totals: Totals
    private var random: SplitMix
    private var e: RemovalEnv!
    /// What may never be lost: the content of every original the user has.
    private var originals: Set<Data> = []
    private var names = 0
    private var history: [String] = []
    /// Keep favorites / edited photos on this Mac: on or off, and turned over now and then.
    private var keeping = KeepRule.Choices()

    init(seed: UInt64, totals: Totals = Totals()) {
        (self.seed, self.totals) = (seed, totals)
        random = SplitMix(state: seed)
    }

    private func chance(_ percent: Int) -> Bool { Int.random(in: 0..<100, using: &random) < percent }
    private func pick<T>(_ list: [T]) -> T? { list.randomElement(using: &random) }

    private func check(_ what: String) -> Bool {
        history.append(what)
        let lost = e.lost(originals)
        #expect(lost == 0, "LOUPE_RANDOM_SEED=\(seed): \(lost) lost after \(history.suffix(12).joined(separator: " > "))")
        return lost == 0
    }

    func run(steps: Int) async {
        do { try await go(steps: steps) } catch {
            Issue.record("LOUPE_RANDOM_SEED=\(seed): \(error) after \(history.suffix(12).joined(separator: " > "))")
        }
    }

    private func go(steps: Int) async throws {
        keeping = KeepRule.Choices(favorites: chance(50), edited: chance(50))
        e = try await RemovalEnv()
        if chance(50) {  // a phone in the same cloud, and a cloud album its photos move into
            try await e.connectPhone()
            _ = try await e.library.createFolder(named: "Ice", inFolder: "", inCloud: true)
        }
        for _ in 0..<3 { try add() }
        try await e.backUp()
        for _ in 0..<steps {
            let what = try await act()
            guard check(what) else { break }
        }
        // At the end everything that is recorded can still be had.
        heal()
        _ = await e.library.initialSync()
        await e.library.putAllBack()
        // The cloud may have lost a copy while the same file was in the library too, so what counts is what is here.
        for id in try e.index.cloudOnlyPhotos() { try? await e.library.downloadOriginals(of: id, provider: e.provider) }
        let here = e.inLibrary().union(e.heldContents()).union(e.phoneContents())
        #expect(originals.isSubset(of: here), "LOUPE_RANDOM_SEED=\(seed): not all came back after \(history.suffix(12))")
        await e.close()
    }

    private func heal() {
        e.provider.notUploaded = []
        (e.provider.isOffline, e.provider.garbles, e.provider.tracks) = (false, false, true)
    }

    private static let jpeg: Data = {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("loupe-\(UUID().uuidString).jpg")
        defer { try? FileManager.default.removeItem(at: url) }
        try! TestImages.makeJPEG(at: url, width: 40, height: 30)
        return try! Data(contentsOf: url)
    }()

    /// Every content is different, most have the same size.
    private func content() -> Data { Self.jpeg + Data("\(UInt64.random(in: 1_000_000...9_999_999, using: &random))".utf8) }

    private func add() throws {
        names += 1
        let folder = pick(["", "A/", "B/"])!, name = folder + "IMG_\(chance(20) ? max(names - 1, 1) : names)"
        for ext in chance(40) ? ["jpg", "CR2"] : ["jpg"] where !e.exists("\(name).\(ext)") {
            let data = content()
            try e.lib.addFile("\(name).\(ext)", bytes: data)
            originals.insert(data)
        }
        if chance(30), !e.exists(name + ".xmp") { try e.lib.addSidecar(name + ".xmp", rating: 2, tags: ["Sea"]) }
    }

    private func photos() throws -> [PhotoRecord] { try e.index.allPhotos() }
    private func anyID() throws -> Int64? { pick(try photos())?.id }

    /// The originals that are files in the library now.
    private func files() throws -> [URL] {
        try photos().flatMap { try e.index.versions(ofPhoto: $0.id!) }.filter { !$0.isCloudOnly }.map { $0.url(in: e.lib.root) }
            .filter(HoldingFolder.isFile)
    }

    /// Somebody else changes a file of the library.
    private func editFile() throws {
        guard let url = pick(try files()), let old = try? Data(contentsOf: url) else { return }
        let new = content()
        try new.write(to: url)
        originals.insert(new)
        // Replaced by the user, unless it is the original of another photo too.
        if !e.inLibrary().contains(old), !isListed(old, besides: url) { originals.remove(old) }
    }

    private func isListed(_ data: Data, besides url: URL) -> Bool {
        let sha = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        let listed = (try? Data(contentsOf: e.manifest)).flatMap { try? CloudManifest(data: $0) }?.photos.flatMap(\.files) ?? []
        // The cloud's copy may be broken: then the file that was just changed was the last one.
        return listed.contains {
            $0.sha256 == sha && e.lib.url($0.path).path != url.path && (try? Data(contentsOf: cloudURL(of: $0))) == data
        }
    }

    /// Where the cloud's copy of a recorded file is, also while a move is unsettled.
    private func cloudURL(of file: CloudOriginal.File) -> URL {
        Library.MissingOriginal(cloudFolder: e.folder, file: file).cloudURL
    }

    /// The cloud loses or changes a copy, but never one that is an original's last place: nobody could help that.
    private func breakCloud(sameStamp: Bool = false) {
        let copies = (FileManager.default.enumerator(atPath: e.cloud.root.path)?.compactMap { $0 as? String } ?? [])
            .filter { !$0.hasSuffix(".xmp") }.map { e.cloud.url($0) }.filter(HoldingFolder.isFile)
        guard let copy = pick(copies), let data = try? Data(contentsOf: copy),
            !originals.contains(data) || e.inLibrary().contains(data) || e.heldContents().contains(data)
        else { return }
        totals.add("cloud copies broken")
        if sameStamp { return try! RemovalEnv.corrupt(copy) }
        switch Int.random(in: 0..<3, using: &random) {
        case 0: try? FileManager.default.removeItem(at: copy)
        case 1: try? Data("short".utf8).write(to: copy)
        default: try? content().write(to: copy)
        }
    }

    private func changeProvider() {
        heal()
        switch Int.random(in: 0..<6, using: &random) {
        case 0: e.provider.notUploaded = ["*"]
        case 1: e.provider.notUploaded = Set((0..<3).map { _ in "IMG_\(Int.random(in: 1...max(names, 1), using: &random)).jpg" })
        case 2: e.provider.isOffline = true
        case 3: e.provider.garbles = true
        case 4: e.provider.tracks = false
        default: break
        }
    }

    private static let removing: [RemovalStep] = [.previewMade, .checked, .listed, .recorded, .moved, .finished, .scanned]
    private static let deleting: [RemovalStep] = [.deleting, .deleted, .forgotten]
    private static let returning: [RemovalStep] = [.returning, .returned, .unlisted]

    /// Lets something happen in the middle of `work`.
    private func disturbed(_ steps: [RemovalStep], _ work: () async -> Void) async throws -> String {
        guard chance(70) else {
            await work()
            return ""
        }
        let step = pick(steps)!, nth = chance(60) ? 0 : Int.random(in: 1...2, using: &random)
        let kind = Int.random(in: 0..<5, using: &random)
        let snapshot = RemovalEnv.Snapshot(), places = e.places, index = e.index
        let before = Box(NSMutableSet())
        _ = await AtStep(e.library, step, skipping: nth) { [self] in
            switch kind {
            case 0: try? editFile()
            case 1: breakCloud()
            case 2: changeProvider()
            default:
                try? snapshot.take(places, index)
                before.value.addObjects(from: Array(originals))
            }
        }
        await work()
        await e.library.setOnRemovalStep { _ in }
        guard snapshot.exists else { return " (\(step) \(kind))" }
        totals.add("crashed at \(step)")
        totals.add("crashed")
        originals = Set(before.value.compactMap { $0 as? Data })
        try await e.crash(to: snapshot, newIndex: chance(20)) { _ = check("crash at \(step)") }
        return " (crash at \(step))"
    }

    private func act() async throws -> String {
        let library = e.library
        switch Int.random(in: 0..<100, using: &random) {
        case 0..<8:
            try add()
            return "add"
        case 8..<13:
            try editFile()
            if chance(50) { _ = await library.initialSync() }
            return "edit"
        case 13..<16:  // an edited version
            guard let url = pick(try files().filter { $0.pathExtension == "jpg" && !$0.path.contains("-edited") }) else { return "-" }
            let data = content(), edit = url.deletingPathExtension().path + "-edited.jpg"
            guard !FileManager.default.fileExists(atPath: edit) else { return "-" }
            try data.write(to: URL(fileURLWithPath: edit))
            originals.insert(data)
            return "edited version"
        case 16..<22:
            guard let id = try anyID() else { return "-" }
            let folders = ["", "A", "B", "Ice"].filter { $0.isEmpty || e.exists($0) }
            if chance(30) { return try await moveInFinder(id, to: pick(folders)!) }
            if try e.index.photo(id: id)?.cloudID != nil { totals.add("moved only in the cloud") }
            let folder = pick(folders)!
            return try await "move" + cutOff { _ = await library.move([id], toFolder: folder) }
        case 22..<25:
            for (old, new) in [("A", "C"), ("C", "A")] where e.exists(old) && !e.exists(new) {
                return try await "rename folder" + cutOff { _ = try? await library.renameFolder(old, to: new) }
            }
            return "rename folder"
        case 25..<29:
            guard let id = try anyID() else { return "-" }
            if chance(25) {
                keeping = KeepRule.Choices(favorites: chance(50), edited: chance(50))
                totals.add("settings changed")
                return "\(keeping)"
            }
            let change: MetadataChange = pick([.setFavorite(true), .setFavorite(false), .setKeepLocal(true), .setKeepLocal(false), .setRating(3)])!
            _ = await library.apply([change], to: [id])
            return "\(change)"
        case 29..<32:
            guard let id = try anyID() else { return "-" }
            _ = chance(50) ? await library.delete([id]) : await library.recover([id])
            return "delete or recover"
        case 32..<34:  // the user wants it gone
            guard let photo = pick(try photos().filter(Library.isDeleted)), let id = photo.id else { return "-" }
            let paths = try e.index.versions(ofPhoto: id).map(\.path)
            let here = paths.compactMap { e.bytes($0) }
            let held = library.holding.all().filter { $0.photo.entryID == photo.cloudID }
                .flatMap { held in held.present.compactMap { try? Data(contentsOf: held.url(of: $0)) } }
            let listed = await library.cloud.entries(withFiles: paths).flatMap { entry in
                entry.files.map(cloudURL).compactMap { try? Data(contentsOf: $0) }
            }
            guard await library.deletePermanently([id]).isEmpty else { return "delete for good failed" }
            for data in here + held where originals.contains(data) && !e.inLibrary().contains(data) {
                #expect(isInTrash(data), "LOUPE_RANDOM_SEED=\(seed): deleted, but not in the Trash")
            }
            originals.subtract(here + held + listed)
            return "delete for good"
        case 34..<48:
            return try await "back up" + cutOff { try await self.e.backUp() }
        case 48..<52:
            breakCloud()
            return "break the cloud"
        case 52..<55:
            changeProvider()
            return "change the provider"
        case 55..<57, 81..<84:
            return try await phoneStep()
        case 57..<75:
            heal()
            if chance(80) { try await e.backUp() }
            if chance(20) { changeProvider() }
            if chance(80) { e.nextHour() }
            var limits = RemovalLimits()
            limits.batch = Int.random(in: 1...4, using: &random)
            let ids = chance(20) ? [try anyID()].compactMap { $0 } : nil
            let isLate = chance(35), removingOld = chance(70)  // Remove older photos automatically
            if isLate { e.uptime.pass(days: 8) }
            let text = try await disturbed(isLate ? Self.deleting : chance(85) ? Self.removing : Self.returning) {
                let report = await self.e.remove(only: ids, keeping: self.keeping, removingOld: removingOld, limits: limits)
                if !self.keeping.favorites || !self.keeping.edited { self.totals.add("removed with a setting off", report.files) }
                self.totals.add("removed", report.files)
                self.totals.add("deleted", report.deletedFiles)
                self.totals.add("returned", report.returnedFiles)
                if report.problem != nil { self.totals.add("stopped") }
            }
            return "remove" + text
        case 75..<81:  // time goes by, or jumps
            switch Int.random(in: 0..<4, using: &random) {
            case 0: e.uptime.pass(days: 8)
            case 1: e.uptime.pass(days: Double.random(in: 0...7, using: &random))
            case 2: e.uptime.reboot(upFor: Double.random(in: 0...30, using: &random))
            default: e.day = pick([60, 60, 60, 5000, -5000])!
            }
            return "time"
        case 84..<89:
            guard let id = pick(try e.index.cloudOnlyPhotos()) else { return "-" }
            let text = try await disturbed(Self.returning) { try? await self.e.library.downloadOriginals(of: id, provider: self.e.provider) }
            return "download" + text
        case 89..<92:
            let text = try await disturbed(Self.returning) { await self.e.library.putAllBack() }
            return "put all back" + text
        case 92..<94:  // by hand
            guard let held = pick(library.holding.all()), let file = pick(held.present), !e.exists(file.path) else { return "-" }
            let target = e.lib.url(file.path)
            try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            try FileManager.default.moveItem(at: held.url(of: file), to: target)
            return "put back by hand"
        case 94..<96:  // one of the three lists is damaged
            guard FileManager.default.fileExists(atPath: e.manifest.path) else { return "-" }
            if chance(50) { try Data("{".utf8).write(to: e.manifest) } else { try FileManager.default.removeItem(at: e.manifest) }
            try await e.relaunch()
            return "damage the list"
        case 96..<98:
            try await e.relaunch(newIndex: true)
            if chance(50) { breakCloud(sameStamp: true) }  // before anything is compared
            return "lose the index"
        default:
            try await e.relaunch()
            return "relaunch"
        }
    }

    /// Sometimes a crash right where a move of copies in the cloud stands: written down and not moved yet, or moved and
    /// not written down yet.
    private func cutOff(_ work: () async throws -> Void) async throws -> String {
        guard chance(40) else {
            try await work()
            return ""
        }
        let step = pick([CloudMoveStep.recorded, .moved])!
        let snapshot = RemovalEnv.Snapshot(), places = e.places, index = e.index
        let hook: @Sendable (CloudMoveStep) -> Void = { reached in
            if reached == step, !snapshot.exists { try? snapshot.take(places, index) }
        }
        await e.library.setOnCloudMoveStep(hook)
        e.onMove = hook
        try await work()
        await e.library.setOnCloudMoveStep { _ in }
        e.onMove = { _ in }
        guard snapshot.exists else { return "" }
        totals.add("crashed moving in the cloud")
        try await e.crash(to: snapshot, newIndex: chance(20)) { _ = check("crash moving in the cloud") }
        return " (crash at \(step))"
    }

    /// The phone uploads a photo, or one of its photos is moved into the cloud album, perhaps cut off by a crash.
    private func phoneStep() async throws -> String {
        guard let folder = e.phoneFolder else { return "-" }
        if chance(40) {
            names += 1
            let data = content()
            try await e.addToPhone("P\(names).jpg", bytes: data)
            originals.insert(data)
            return "phone uploads"
        }
        await e.library.scanConnectedFolder(folder.id, provider: e.provider)
        guard let id = pick(try photos().filter { $0.connectedFolder != nil })?.id else { return "-" }
        if chance(20) { e.provider.sameCloud = false }
        defer { e.provider.sameCloud = true }
        let text = try await "move a phone photo" + cutOff {
            _ = await self.e.library.moveConnected([id], toAlbum: "Ice", uploadFolder: self.e.cloud.root, provider: self.e.provider)
        }
        totals.add("phone photos moved")
        return text
    }

    /// The photo's files and its sidecar, as Finder moves them, then a scan. Only a photo that is all here.
    private func moveInFinder(_ id: Int64, to folder: String) async throws -> String {
        guard let photo = try e.index.photo(id: id), photo.cloudID == nil, !Library.isDeleted(photo) else { return "-" }
        let group = try e.index.groupFiles(ofPhoto: id, root: e.lib.root)
        let urls = group.versions.map(\.file.url) + (group.sidecar.map { [$0] } ?? [])
        let target = folder.isEmpty ? e.lib.root : e.lib.url(folder)
        guard group.absent == nil, urls.allSatisfy(HoldingFolder.isFile),
            urls.allSatisfy({ !FileManager.default.fileExists(atPath: target.appendingPathComponent($0.lastPathComponent).path) })
        else { return "-" }
        for url in urls { try FileManager.default.moveItem(at: url, to: target.appendingPathComponent(url.lastPathComponent)) }
        _ = await e.library.initialSync()
        totals.add("moved in Finder")
        return "move in Finder"
    }

    private func isInTrash(_ data: Data) -> Bool {
        let trash = e.support.appendingPathComponent("trash")
        return ((try? FileManager.default.contentsOfDirectory(at: trash, includingPropertiesForKeys: nil)) ?? [])
            .contains { (try? Data(contentsOf: $0)) == data }
    }
}
