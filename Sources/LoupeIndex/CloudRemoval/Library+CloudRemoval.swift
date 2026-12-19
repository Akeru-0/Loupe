import Foundation
import GRDB
import LoupeCore
import LoupeMedia
import LoupeXMP

/// Free up space on this Mac: originals the cloud safely has are moved to the holding folder (`HoldingFolder`), and deleted
/// from there after seven days. What touches the files is `OriginalRemoval`.
extension Library {
    /// One run. First, originals that have waited seven days are checked once more and deleted. Then photos the keep rule
    /// lets go are removed, up to the limits.
    ///
    /// `ids`: Keep Only in Cloud. Only these, however new they are; everything else is checked all the same.
    /// `removingOld`: without `ids`, also photos the keep rule lets go. Off, such a run only empties the holding folder.
    /// `backupFinished`: the last backup pass ended by itself, without a pause.
    /// `keeping`: whether favorites and edited photos always stay.
    /// `inUse`: photos that are open; nil: any may be.
    ///
    /// The caller must not run a backup at the same time, and must stop calling after a `problem`.
    public func removeOriginals(
        inCloudFolder cloudFolder: URL, days: Int, keeping: KeepRule.Choices = KeepRule.Choices(), only ids: [Int64]? = nil,
        removingOld: Bool = true, backupFinished: Bool, provider: any CloudProvider = SystemCloudProvider(),
        limits: RemovalLimits = RemovalLimits(), inUse: @escaping @Sendable () async -> Set<Int64>? = { [] }
    ) async -> RemovalReport {
        await removeOriginals(
            inCloudFolder: cloudFolder, days: days, keeping: keeping, only: ids, removingOld: removingOld,
            backupFinished: backupFinished, provider: provider, limits: limits, now: Date(), inUse: inUse)
    }

    func removeOriginals(
        inCloudFolder cloudFolder: URL, days: Int, keeping: KeepRule.Choices = KeepRule.Choices(), only ids: [Int64]? = nil,
        removingOld: Bool = true, backupFinished: Bool, provider: any CloudProvider, limits: RemovalLimits = RemovalLimits(),
        now: Date, inUse: @escaping @Sendable () async -> Set<Int64>? = { [] }
    ) async -> RemovalReport {
        guard !isRemovingOriginals else {
            var report = RemovalReport()
            report.block = .notReady
            return report
        }
        isRemovingOriginals = true
        defer { isRemovingOriginals = false }
        var run = RemovalRun(
            folder: CloudUploader.recordedPath(of: cloudFolder), days: days, keeping: keeping, ids: ids, provider: provider,
            limits: limits, now: now, inUse: inUse)
        cloudActivity.info(.remove, ids.map { "Run started for \(CloudActivity.count($0.count, "chosen photo"))" } ?? "Run started")
        await carryOut(&run, backupFinished: backupFinished, removingOld: removingOld)
        logRemoval(run.report)
        noteRemovalActivity(run.report)
        return run.report
    }

    private func carryOut(_ run: inout RemovalRun, backupFinished: Bool, removingOld: Bool) async {
        if let block = removalBlock(run, backupFinished: backupFinished) { return run.report.block = block }
        _ = await serializedReporting { ((), await settleHolding()) }
        if let problem = foundRemovalProblem {
            foundRemovalProblem = nil
            return run.report.problem = problem
        }
        // Automatic runs are an hour apart. A selection may use what is left of the hour's limits.
        let isAutomatic = run.ids == nil, interval = run.limits.interval
        var isTooSoon = false
        guard let clock = try? holding.tick({ clock in
            if clock.runFrom.map({ clock.total - $0 >= interval }) ?? true { clock.beginHour() }
            isTooSoon = isAutomatic && clock.hasRun
            if isAutomatic { clock.hasRun = true }
        }) else { return run.report.block = .holdingUnusable }
        if isTooSoon {
            run.report.hasMore = true
            return run.report.block = .tooSoon
        }
        if isAutomatic { await emptyHolding(&run, clock: clock) }
        if run.report.problem == nil, !isAutomatic || removingOld { await fillHolding(&run, clock: clock) }
    }

    private func removalBlock(_ run: RemovalRun, backupFinished: Bool) -> RemovalBlock? {
        let folder = URL(fileURLWithPath: run.folder, isDirectory: true)
        var isFolder: ObjCBool = false
        guard hasScanned, !isClosing else { return .notReady }
        guard FileManager.default.fileExists(atPath: run.folder, isDirectory: &isFolder), isFolder.boolValue else { return .folderUnavailable }
        guard run.provider.tracksUploads(folder) else { return .cannotConfirm }
        guard backupFinished else { return .backupUnfinished }
        guard cloud.isSound else { return .listUnusable }
        guard cloud.all().allSatisfy({ $0.cloudFolder == run.folder }) else { return .otherFolder }
        return nil
    }

    // MARK: - Into the holding folder

    /// A photo whose files were read through and compared with what the cloud has.
    private struct Prepared {
        var id: Int64
        var entry: CloudOriginal
        /// In the order of the entry's.
        var files: [HashedFile]
        var bytes: Int64 { entry.files.reduce(0) { $0 + $1.size } }
    }

    private func fillHolding(_ run: inout RemovalRun, clock: HoldingClock) async {
        let index = index, root = location.rootURL
        let (folder, days, keeping, ids, now) = (run.folder, run.days, run.keeping, run.ids, run.now)
        guard let candidates = try? await Self.offActor({
            try index.removable(
                folder: folder, days: days, keeping: keeping, root: root, now: now, among: ids, ignoringAge: ids != nil)
        }) else { return run.report.block = .notReady }
        if ids != nil { run.report.kept = candidates.kept }
        var photos = clock.runPhotos, bytes = clock.runBytes
        var batch: [Prepared] = []
        var unconfirmedInARow = 0
        for (id, size) in candidates.free {
            if Task.isCancelled || isClosing { break }
            guard photos < run.limits.photos, bytes + size <= run.limits.bytes else {
                // One larger than the limit never fits. It stays.
                if photos < run.limits.photos, size > run.limits.bytes {
                    run.report.skipped += 1
                    continue
                }
                run.report.hasMore = true
                break
            }
            switch await prepare(id, &run) {
            case .success(let one):
                unconfirmedInARow = 0
                await onRemovalStep(.previewMade)
                batch.append(one)
                photos += 1
                bytes += size
            case .failure(.unconfirmed):
                run.report.unconfirmed += 1
                unconfirmedInARow += 1
            case .failure(.unproven):
                run.report.unproven += 1
                run.report.hasMore = true
            case .failure(.skipped): run.report.skipped += 1
            case .failure(.problem(let problem)): run.report.problem = problem
            }
            if run.report.problem != nil || unconfirmedInARow >= run.limits.mostUnconfirmedInARow { break }
            if batch.count >= run.limits.batch {
                await remove(batch, &run)
                batch = []
                if run.report.problem != nil || run.report.block != nil { return }
            }
        }
        // A problem with one photo ends everything; those already prepared stay too.
        guard run.report.problem == nil, !Task.isCancelled, !isClosing else { return batch.forEach { removePreview($0.entry) } }
        if !batch.isEmpty { await remove(batch, &run) }
    }

    private enum NotPrepared: Error {
        case unconfirmed, unproven, skipped
        case problem(RemovalProblem)
    }

    /// Everything that takes long, outside the serial section: reads the files, compares them with what the cloud has, and
    /// makes the preview. `remove` then only has to see that nothing was touched since.
    private func prepare(_ id: Int64, _ run: inout RemovalRun) async -> Result<Prepared, NotPrepared> {
        let root = location.rootURL
        do {
            let versions = try index.versions(ofPhoto: id)
            var shas: [String?] = []
            var before: [HashedFile.Identity] = []
            for version in versions {
                guard let row = try uploadRecord(of: version.path, inFolder: run.folder), row["confirmedAt"] != nil as Double?,
                    run.provider.isUploaded(Self.url(row["cloudPath"], in: URL(fileURLWithPath: run.folder, isDirectory: true)))
                else { return .failure(.unconfirmed) }
                guard let identity = HashedFile.Identity(of: version.url(in: root)) else { return .failure(.skipped) }
                shas.append(row["sha256"])
                before.append(identity)
            }
            let (entry, files) = try await makeEntry(of: id, inFolder: run.folder)
            let result: Result<Prepared, NotPrepared>
            do { result = try await compare(id, entry, files, shas, &run) } catch { result = .failure(.skipped) }
            guard case .success = result, files.map(\.identity) == before,
                CloudPreview.isReadable(CloudRecords.previewURL(entry.preview, root: root))
            else {
                removePreview(entry)
                if case .failure = result { return result }
                return .failure(.skipped)
            }
            return result
        } catch { return .failure(.skipped) }
    }

    /// `known`: the SHA-256 both sides had when the copy was made or compared.
    private func compare(
        _ id: Int64, _ entry: CloudOriginal, _ files: [HashedFile], _ known: [String?], _ run: inout RemovalRun
    ) async throws -> Result<Prepared, NotPrepared> {
        guard entry.isValid, known.count == entry.files.count else { return .failure(.skipped) }
        for (file, sha) in zip(entry.files, known) {
            let copy = MissingOriginal(cloudFolder: entry.cloudFolder, file: file)
            guard copy.isAsRecorded, file.cloudSize == file.size else { return .failure(.unconfirmed) }
            if let sha {
                // Size and time are as they were when it was copied, but not what is in it.
                guard sha == file.sha256 else {
                    try await noteComparison(copy, isSame: false)
                    return .failure(.problem(.contentDiffers))
                }
            } else if let failure = try await prove(copy, &run) {
                return .failure(failure)
            }
        }
        return .success(Prepared(id: id, entry: entry, files: files))
    }

    /// Reads a copy that was only found in the cloud, or made before SHA-256s were kept, and compares it. Nil: it is the same,
    /// which is remembered.
    private func prove(_ copy: MissingOriginal, _ run: inout RemovalRun) async throws -> NotPrepared? {
        let size = copy.file.size, limit = run.limits.readBytes
        guard size <= limit else { return .skipped }  // never fits, so it stays
        guard let clock = try? holding.tick(), clock.runRead + size <= limit else { return .unproven }
        if let free = run.provider.freeSpace(at: location.rootURL), free - 2 * size < Self.downloadReserve { return .unproven }
        guard (try? holding.tick { $0.runRead += size }) != nil else { return .unproven }
        let downloads = CloudRecords.directory(in: location.rootURL).appendingPathComponent("downloads", isDirectory: true)
        try FileManager.default.createDirectory(at: downloads, withIntermediateDirectories: true)
        let temp = downloads.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: temp) }
        let wasOnlineOnly = run.provider.isOnlineOnly(copy.cloudURL)
        cloudActivity.info(.remove, "Reading \(copy.file.cloudPath) from the cloud to compare it (\(CloudActivity.size(size)))")
        do {
            try await run.provider.download(
                copy.cloudURL, to: temp, timeout: .seconds(30 + Double(size) / CloudUploadLimits().slowestUpload), progress: { _ in })
        } catch { return .unconfirmed }
        let read = await HashedFile.read(temp)
        try await makeOnlineOnlyAgain(copy, wasOnlineOnly: wasOnlineOnly, provider: run.provider)
        guard let read else { return .unconfirmed }
        let isSame = read.sha256 == copy.file.sha256
        try await noteComparison(copy, isSame: isSame)
        return isSame ? nil : .problem(.contentDiffers)
    }

    /// A copy that isn't the same isn't a backup of the photo, which therefore stays from now on.
    private func noteComparison(_ copy: MissingOriginal, isSame: Bool) async throws {
        try await index.dbPool.write {
            try $0.execute(
                sql: "UPDATE upload_state SET sha256 = ?, confirmedAt = CASE WHEN ? THEN confirmedAt END "
                    + "WHERE folder = ? AND cloudPath = ?",
                arguments: [isSame ? copy.file.sha256 : nil, isSame, copy.cloudFolder, copy.file.cloudPath])
        }
    }

    /// Records a few photos in the manifest with one write, then moves their files. In the serial section, so no scan, edit
    /// or move comes between.
    private func remove(_ batch: [Prepared], _ run: inout RemovalRun) async {
        run = await serializedReporting { [run] in
            var run = run
            await removeLocked(batch, &run)
            return (run, run.report.photos > 0 || run.report.problem != nil)
        }
    }

    private func removeLocked(_ batch: [Prepared], _ run: inout RemovalRun) async {
        let wanted = await stillRemovable(batch, &run)
        for one in batch where !wanted.contains(where: { $0.id == one.id }) { removePreview(one.entry) }
        guard !wanted.isEmpty else { return }
        await onRemovalStep(.checked)
        let manifest: CloudManifestOnDisk
        do {
            // The hour's share is taken before anything is moved.
            try holding.tick {
                $0.runPhotos += wanted.count
                $0.runBytes += wanted.reduce(0) { $0 + $1.bytes }
            }
            try cloud.save(wanted.map(\.entry))
            manifest = try cloud.readBack()
        } catch {
            unlist(wanted)
            log("Could not list originals before removing them: \(error.localizedDescription)")
            return run.report.block = .listUnusable
        }
        await onRemovalStep(.listed)
        guard wanted.allSatisfy({ manifest.entries[$0.entry.id] == $0.entry }) else {
            unlist(wanted)
            return run.report.block = .listUnusable
        }
        var folders: Set<String> = []
        for (i, one) in wanted.enumerated() {
            if let problem = await move(one, manifest, run.provider, now: run.now) {
                run.report.problem = problem
                unlist(Array(wanted[i...]))
                folders.insert(one.entry.folder)
                break
            }
            folders.insert(one.entry.folder)
            run.report.photos += 1
            run.report.files += one.files.count
            run.report.bytes += one.bytes
        }
        await rescanFolders(folders)
        await onRemovalStep(.scanned)
    }

    /// Drops the entries of photos that are all here after all, also if one was edited just now. If a file is still in the
    /// holding folder or gone, or this fails, the next scan sorts it out.
    private func unlist(_ photos: [Prepared]) {
        let held = Set(holding.all().map(\.photo.entryID))
        let here = photos.filter { !held.contains($0.entry.id) && $0.files.allSatisfy { HashedFile.Identity(of: $0.url) != nil } }
        guard (try? cloud.remove(here.map(\.entry.id))) != nil else { return }
        _ = try? cloud.flush()
        here.forEach { removePreview($0.entry) }
    }

    /// The photos of a batch for which everything is still as it was: asked again from the disk, the index and the cloud.
    private func stillRemovable(_ batch: [Prepared], _ run: inout RemovalRun) async -> [Prepared] {
        let root = location.rootURL
        guard !isClosing, let inUse = await run.inUse(),
            let free = try? index.removable(
                folder: run.folder, days: run.days, keeping: run.keeping, root: root, now: run.now, among: batch.map(\.id), ignoringAge: run.ids != nil).free
        else {
            run.report.skipped += batch.count
            return []
        }
        let ids = Set(free.map(\.id)).subtracting(inUse)
        var groups: [String: [PhotoGroup]] = [:]
        var result: [Prepared] = []
        for one in batch {
            let folder = one.entry.folder
            if groups[folder] == nil { groups[folder] = groupsOnDisk(in: folder) }
            let isSame = ids.contains(one.id) && isAsIndexed(one, groups[folder] ?? [], run.keeping) && one.files.allSatisfy {
                $0.isUnchanged && Self.canBeMoved($0.url)
            }
            let isInCloud = one.entry.files.allSatisfy {
                let copy = MissingOriginal(cloudFolder: one.entry.cloudFolder, file: $0)
                return copy.isAsRecorded && run.provider.isUploaded(copy.cloudURL)
            }
            if !isSame { run.report.skipped += 1 } else if !isInCloud { run.report.unconfirmed += 1 } else { result.append(one) }
        }
        return result
    }

    private func groupsOnDisk(in folder: String) -> [PhotoGroup] {
        let url = Self.url(folder, in: location.rootURL)
        let names = ((try? FileManager.default.contentsOfDirectory(atPath: url.path)) ?? []).filter { !$0.hasPrefix(".") }
        let files = Set(names + cloud.names(inFolder: folder)).map { url.appendingPathComponent($0) }
        return PhotoGrouper(editMarkers: settings.editMarkers).group(
            files.map { MediaFile(url: $0, size: 0, modified: .distantPast, created: .distantPast) },
            sidecars: files.filter { $0.pathExtension.lowercased() == "xmp" }, in: url)
    }

    /// The photo has the files the index says, so no edit was just saved next to it, and a sidecar that says what the index
    /// says about favorites, edits and Keep on This Mac, and doesn't make it stay (`keeping`).
    private func isAsIndexed(_ one: Prepared, _ onDisk: [PhotoGroup], _ keeping: KeepRule.Choices) -> Bool {
        func names(_ urls: [URL]) -> Set<String> { Set(urls.map { PhotoGrouper.stemKey($0.lastPathComponent) }) }
        guard let row = try? index.photo(id: one.id), row.connectedFolder == nil, row.cloudID == nil, row.folderPath == one.entry.folder,
            let group = try? index.groupFiles(ofPhoto: one.id, root: location.rootURL),
            let now = onDisk.first(where: { $0.stemKey == row.stemKey }),
            names(now.versions.map(\.file.url)) == names(one.files.map(\.url)), now.legacySidecars.isEmpty,
            (now.sidecar == nil) == (group.sidecar == nil), let metadata = try? SidecarIO.read(group)
        else { return false }
        let changed = group.sidecar.flatMap { (try? FileManager.default.attributesOfItem(atPath: $0.path))?[.modificationDate] as? Date }
        return LoupeIndex.Scanner.sameStamp(row.sidecarModified, changed) && !(keeping.favorites && metadata.isFavorite)
            && !metadata.keepsLocal && !(keeping.edited && metadata.hasLightCraftEdits)
    }

    /// Not locked in Finder, and in a folder that can be changed.
    private static func canBeMoved(_ url: URL) -> Bool {
        var st = stat()
        return lstat(url.path, &st) == 0 && st.st_flags & UInt32(UF_IMMUTABLE | SF_IMMUTABLE | UF_APPEND | SF_APPEND) == 0
            && FileManager.default.isWritableFile(atPath: url.deletingLastPathComponent().path)
    }

    /// All of a photo's files, the RAW last, or none. Nil: done.
    private func move(
        _ one: Prepared, _ manifest: CloudManifestOnDisk, _ provider: any CloudProvider, now: Date
    ) async -> RemovalProblem? {
        guard let held = try? holding.begin(one.entry, at: now) else { return .moveFailed }
        await onRemovalStep(.recorded)
        var moved: [(file: HeldPhoto.File, from: URL)] = []
        var problem: RemovalProblem?
        let order = one.files.indices.sorted { one.entry.files[$0].kind != .raw && one.entry.files[$1].kind == .raw }
        for i in order {
            do throws(OriginalRemoval.Refusal) {
                try OriginalRemoval.moveToHolding(
                    one.files[i], held.photo.files[i], of: held, in: holding, manifest: manifest, provider: provider)
                moved.append((held.photo.files[i], one.files[i].url))
            } catch {
                log("Could not remove an original: \(error)")
                cloudActivity.error(.remove, "Couldn't move \(held.photo.files[i].path) to the holding folder: \(error)")
                problem = error == .notInCloud ? .notInCloud : error == .notRecorded ? .notListed : .moveFailed
                break
            }
            await onRemovalStep(.moved)
        }
        if problem == nil {
            do {
                _ = try holding.finish(held)
                await onRemovalStep(.finished)
                cloudActivity.info(
                    .remove, "Moved \(moved.map { $0.file.path }.joined(separator: ", ")) to the holding folder "
                        + "(\(CloudActivity.size(one.bytes)))")
                return nil
            } catch { problem = .moveFailed }
        }
        // What can't go back now does when the library is opened next: the record says it was never finished.
        for (file, url) in moved { try? Self.moveWithoutReplacing(held.url(of: file), to: url) }
        holding.forget(held)
        return problem
    }

    // MARK: - Out of it, for good

    /// Deletes originals that have waited seven days and that the cloud still has; the others go back.
    private func emptyHolding(_ run: inout RemovalRun, clock: HoldingClock) async {
        var photos = 0, bytes: Int64 = 0
        var manifest: CloudManifestOnDisk?
        for held in holding.all() {
            guard let waited = clock.waited(held.photo), waited >= HoldingFolder.waitingTime, held.photo.isDamaged != true else { continue }
            if Task.isCancelled || isClosing { return }
            let size = held.present.reduce(0) { $0 + $1.size }
            guard photos < run.limits.photos, bytes == 0 || bytes + size <= run.limits.bytes else {
                run.report.hasMore = true
                return
            }
            photos += 1
            bytes += size
            var files: [(HeldPhoto.File, HashedFile)] = []
            for file in held.present {
                guard let hashed = await HashedFile.read(held.url(of: file)), hashed.sha256 == file.sha256 else {
                    holding.noteDamage(held)
                    return run.report.problem = .holdingDamaged
                }
                files.append((file, hashed))
            }
            let finding: NotPrepared?
            do { finding = try await proveHeld(held, files, &run) } catch { continue }
            switch finding {
            case .unproven, .unconfirmed:  // it waits until the copy can be read
                run.report.hasMore = true
                continue
            default: break
            }
            run = await serializedReporting { [run] in
                var run = run
                await delete(held, files, clock, finding, &manifest, &run)
                return (run, run.report.returnedFiles > 0)
            }
            if run.report.problem != nil { return }
        }
    }

    /// The index knows which copies were compared with their original. After it was lost, size and time alone would decide
    /// about the last original, so those copies are read first. Nil: all were compared, or `delete` finds what is wrong.
    private func proveHeld(
        _ held: Held, _ files: [(HeldPhoto.File, HashedFile)], _ run: inout RemovalRun
    ) async throws -> NotPrepared? {
        for (file, hashed) in files {
            guard let recorded = cloud.entry(held.photo.entryID)?.files.first(where: {
                $0.sha256 == file.sha256 && $0.cloudPath == file.cloudPath
            }) else { continue }
            let copy = MissingOriginal(cloudFolder: held.photo.cloudFolder, file: recorded)
            guard try comparedSHA(of: copy) != file.sha256, copy.isAsRecorded, run.provider.isUploaded(copy.cloudURL) else { continue }
            let failure = try await prove(copy, &run)
            switch failure {
            case nil: try recordDownload(of: recorded, at: hashed.url, cloudFolder: copy.cloudFolder, comparedSHA: file.sha256)
            case .problem:
                try recordDownload(of: recorded, at: hashed.url, cloudFolder: copy.cloudFolder, comparedSHA: nil)
                try await noteComparison(copy, isSame: false)
                return failure
            default: return failure
            }
        }
        return nil
    }

    /// The SHA-256 the cloud's copy had when it was made or read, as far as the index knows.
    private func comparedSHA(of copy: MissingOriginal) throws -> String? {
        try index.dbPool.read {
            try String.fetchOne(
                $0, sql: "SELECT sha256 FROM upload_state WHERE folder = ? AND cloudPath = ?",
                arguments: [copy.cloudFolder, copy.file.cloudPath])
        }
    }

    /// `finding`: what reading the cloud's copies found (`proveHeld`).
    private func delete(
        _ held: Held, _ files: [(HeldPhoto.File, HashedFile)], _ clock: HoldingClock, _ finding: NotPrepared?,
        _ read: inout CloudManifestOnDisk?, _ run: inout RemovalRun
    ) async {
        if read?.isCurrent != true { read = try? cloud.readBack() }
        guard holding.isOnDisk(held), cloud.isWritable, let manifest = read else { return }
        var proofs: [OriginalRemoval.Proof] = []
        var problem: RemovalProblem?
        if case .problem(let found) = finding { problem = found }
        for (file, _) in files where problem == nil {
            if manifest.file(file, of: held.photo) == nil {
                if let copy = await copyInLibrary(of: file) { proofs.append(.library(copy)) } else { problem = .notListed }
            } else {
                proofs.append(.cloud(manifest, run.provider))
            }
        }
        var mustStay = finding != nil  // too large to be read
        if problem == nil, !mustStay, files.contains(where: { manifest.file($0.0, of: held.photo) != nil }) {
            // It may have become a favorite, for example, while it couldn't be brought back.
            guard let stays = staysNow(held, run.keeping) else { return }
            mustStay = stays
        }
        if problem == nil, !mustStay {
            for ((file, hashed), proof) in zip(files, proofs) {
                await onRemovalStep(.deleting)
                do throws(OriginalRemoval.Refusal) {
                    try OriginalRemoval.deleteFromHolding(hashed, file, of: held, in: holding, clock: clock, proof: proof)
                } catch {
                    log("Kept a removed original: \(error)")
                    cloudActivity.error(.remove, "Didn't delete \(file.path) from the holding folder: \(error)")
                    problem = error == .notInCloud ? .notInCloud : error == .notRecorded ? .notListed : .holdingDamaged
                    break
                }
                run.report.deletedFiles += 1
                run.report.deletedBytes += file.size
                cloudActivity.success(.remove, "Deleted \(file.path) after 7 days (\(CloudActivity.size(file.size)))")
                await onRemovalStep(.deleted)
            }
        }
        if problem == nil, mustStay {
            cloudActivity.info(.remove, "\(held.photo.files.first?.path ?? "A photo") stays on this Mac after all; putting it back")
        }
        if problem != nil || mustStay {
            run.report.returnedFiles += await putBackLocked([held]).files
            run.report.problem = problem
        } else {
            holding.forget(held)
            await onRemovalStep(.forgotten)
        }
    }

    /// Whether the photo must be on this Mac now, however old it is. Nil: not known, so nothing is done with it.
    private func staysNow(_ held: Held, _ keeping: KeepRule.Choices) -> Bool? {
        guard let id = photoID(ofEntry: held.photo.entryID), let photo = try? index.photo(id: id), !photo.metadataUnknown,
            let group = try? index.groupFiles(ofPhoto: id, root: location.rootURL), let metadata = try? SidecarIO.read(group)
        else { return nil }
        let isFavorite = photo.isFavorite || metadata.isFavorite
        let isEdited = photo.hasLightCraftEdits || metadata.hasLightCraftEdits || group.versions.contains { $0.kind == .edit }
        return keeping.favorites && isFavorite || keeping.edited && isEdited || photo.keepLocal || metadata.keepsLocal
            || photo.legacySidecarFingerprint != nil
    }

    private func photoID(ofEntry entryID: String) -> Int64? {
        try? index.dbPool.read {
            try Int64.fetchOne($0, sql: "SELECT id FROM photo WHERE cloudID = ? AND connectedFolder IS NULL", arguments: [entryID])
        }
    }

    /// A file of the library with the same content, read now. One in Recently Deleted is about to go.
    private func copyInLibrary(of file: HeldPhoto.File) async -> HashedFile? {
        let paths = (try? await index.dbPool.read {
            try String.fetchAll(
                $0, sql: """
                    SELECT v.path FROM version v JOIN photo p ON p.id = v.photoId
                    WHERE v.size = ? AND v.isCloudOnly = 0 AND p.connectedFolder IS NULL AND \(Self.isKept)
                    """, arguments: [file.size])
        }) ?? []
        for path in paths {
            if let hashed = await HashedFile.read(Self.url(path, in: location.rootURL)), hashed.sha256 == file.sha256 { return hashed }
        }
        return nil
    }

    // MARK: - Back into the library

    struct PutBack: Equatable, Sendable {
        var files = 0
        /// Files that stay in the holding folder: changed, or without a place to go.
        var failed = 0
    }

    /// Puts files back where their photo is now, each only if it is still the original. Never over another file.
    @discardableResult
    private func putBackLocked(_ photos: [Held], rescanning: Bool = true) async -> PutBack {
        var result = PutBack()
        var paths: [String] = []
        for held in photos { await putBackLocked(held, &result, &paths, rescanning: rescanning) }
        guard rescanning, !paths.isEmpty else { return result }
        await rescanFolders(Set(paths.map { Self.folder(of: $0) }))
        // Finder tags changed in Loupe while the files weren't there.
        let list = String(decoding: (try? JSONEncoder().encode(paths)) ?? Data("[]".utf8), as: UTF8.self)
        let ids = (try? await index.dbPool.read {
            try Int64.fetchAll($0, sql: "SELECT DISTINCT photoId FROM version WHERE path IN (SELECT value FROM json_each(?))", arguments: [list])
        }) ?? []
        for id in ids { await syncStores(photoID: id, pushIfUnchanged: true) }
        return result
    }

    private func putBackLocked(_ held: Held, _ result: inout PutBack, _ paths: inout [String], rescanning: Bool) async {
        var suffix: Int?
        for file in held.present {
            let url = held.url(of: file)
            guard let hashed = await HashedFile.read(url), hashed.sha256 == file.sha256 else {
                result.failed += 1
                cloudActivity.warning(.putBack, "\(file.path) in the holding folder was changed or can't be read; it stays there")
                continue
            }
            await onRemovalStep(.returning)
            var place = self.place(of: file, in: held)
            if place.entry != nil, rescanning, FileManager.default.fileExists(atPath: Self.url(place.path, in: location.rootURL).path) {
                // Another file took its name: the scan gives the photo a free one.
                await rescanFolders([Self.folder(of: place.path)])
                place = self.place(of: file, in: held)
            }
            if place.entry == nil {  // not listed any more: nothing else keeps a name for it
                if suffix == nil { suffix = freeSuffix(for: held) }
                guard let suffix, let path = Self.suffixed(file.path, in: held, suffix, settings.editMarkers) else {
                    result.failed += 1
                    cloudActivity.warning(.putBack, "No free name to put back \(file.path); it stays in the holding folder")
                    continue
                }
                place.path = path
            }
            let target = Self.url(place.path, in: location.rootURL)
            do {
                try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
                guard hashed.isUnchanged else { throw OriginalRemoval.Refusal.fileChanged }
                try Self.moveWithoutReplacing(url, to: target)
            } catch {
                log("Could not put an original back: \((error as? OriginalRemoval.Refusal).map { "\($0)" } ?? error.localizedDescription)")
                cloudActivity.warning(
                    .putBack, "Couldn't put back \(file.path): "
                        + ((error as? OriginalRemoval.Refusal).map { "\($0)" } ?? error.localizedDescription))
                result.failed += 1
                continue
            }
            result.files += 1
            cloudActivity.success(.putBack, "Put back \(place.path)" + (place.path == file.path ? "" : " (was \(file.path))"))
            paths.append(place.path)
            await onRemovalStep(.returned)
            noteReturn(of: file, at: place.path, place.entry)
            await onRemovalStep(.unlisted)
        }
        holding.forget(held)
    }

    /// Where the manifest says a held file belongs now; without an entry, where it was.
    private func place(of file: HeldPhoto.File, in held: Held) -> (path: String, entry: CloudOriginal?, index: Int) {
        // By content, so a record of which only the files are left finds its photo too.
        for entry in cloud.all() where entry.id == held.photo.entryID || held.photo.entryID.isEmpty {
            if let i = entry.files.firstIndex(where: {
                $0.sha256 == file.sha256 && $0.size == file.size && (file.cloudPath.isEmpty || $0.cloudPath == file.cloudPath)
            }) { return (entry.files[i].path, entry, i) }
        }
        return (file.path, nil, 0)
    }

    private static func folder(of path: String) -> String {
        (path as NSString).deletingLastPathComponent.precomposedStringWithCanonicalMapping
    }

    private func freeSuffix(for held: Held) -> Int? {
        let names = held.present.map { ($0.path as NSString).lastPathComponent }
        let folder = (held.photo.files[0].path as NSString).deletingLastPathComponent
        let url = Self.url(folder, in: location.rootURL)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        guard let stem = Self.stem(of: held, settings.editMarkers) else { return nil }
        return try? FileOperations.freeStemSuffix(
            for: names, stem: stem, in: url, editMarkers: settings.editMarkers,
            reserved: cloud.names(inFolder: folder.precomposedStringWithCanonicalMapping))
    }

    private static func stem(of held: Held, _ editMarkers: [String]) -> String? {
        let files = held.photo.files.map { MediaFile(url: held.url(of: $0), size: 0, modified: .distantPast, created: .distantPast) }
        return PhotoGrouper(editMarkers: editMarkers).group(files, sidecars: [], in: held.day).first?.stem
    }

    private static func suffixed(_ path: String, in held: Held, _ n: Int, _ editMarkers: [String]) -> String? {
        let folder = (path as NSString).deletingLastPathComponent, name = (path as NSString).lastPathComponent
        guard let stem = stem(of: held, editMarkers), let new = try? FileOperations.suffixedName(name, stem: stem, suffix: n)
        else { return nil }
        return folder.isEmpty ? new : folder + "/" + new
    }

    /// The file is in the library again. If this isn't written down, the next scan finds out by itself.
    private func noteReturn(of file: HeldPhoto.File, at path: String, _ entry: CloudOriginal?) {
        do {
            // Never gone, as far as the index knows: its Finder tags are still those Loupe wrote.
            try index.dbPool.write { try $0.execute(sql: "UPDATE version SET isCloudOnly = 0 WHERE path = ?", arguments: [path]) }
            guard let entry, let i = entry.files.firstIndex(where: { $0.path == path }) else { return }
            // It didn't come from the cloud, so it proves nothing about the copy there.
            let copy = MissingOriginal(cloudFolder: entry.cloudFolder, file: entry.files[i])
            try recordDownload(
                of: copy.file, at: Self.url(path, in: location.rootURL), cloudFolder: entry.cloudFolder, comparedSHA: comparedSHA(of: copy))
            var left = entry
            left.files.remove(at: i)
            if left.files.isEmpty {
                try cloud.remove([entry.id])  // the scan that follows writes the manifest
                removePreview(entry)
            } else {
                try cloud.save([left])
            }
        } catch { log("Could not note that an original is back: \(error.localizedDescription)") }
    }

    /// Opening a photo, Download Original and the like: what still waits in the holding folder needs no download.
    func putBackHeld(ofPhoto id: Int64) async {
        guard let entryID = (try? index.photo(id: id))?.flatMap(\.cloudID), holding.all().contains(where: { $0.photo.entryID == entryID })
        else { return }
        let files = await serialized { await putBackCounting(ofPhoto: id) }
        if files > 0 { log("Put back \(Self.count(files, "original")) from the holding folder.") }
    }

    /// Whether anything was put back.
    func putBackHeldLocked(ofPhoto id: Int64) async -> Bool { await putBackCounting(ofPhoto: id) > 0 }

    private func putBackCounting(ofPhoto id: Int64) async -> Int {
        guard let entryID = (try? index.photo(id: id))?.flatMap(\.cloudID) else { return 0 }
        return await putBackLocked(holding.all().filter { $0.photo.entryID == entryID }).files
    }

    /// Put All Back.
    @discardableResult
    public func putAllBack() async -> (files: Int, failed: Int) {
        var files = 0, failed = 0
        let all = holding.all()
        for i in stride(from: 0, to: all.count, by: 20) where !isClosing {
            let result = await serialized { await putBackLocked(Array(all[i..<min(i + 20, all.count)])) }
            files += result.files
            failed += result.failed
        }
        if files + failed > 0 {
            log("Put back \(Self.count(files, "original")) from the holding folder."
                + (failed > 0 ? " \(Self.count(failed, "file")) couldn't be put back." : ""))
        }
        return (files, failed)
    }

    // MARK: - After a crash, or work by others

    /// Before the first scan: originals whose removal was cut off go back, so the photo is whole again.
    func undoUnfinishedRemovals() async {
        let files = await putBackLocked(holding.all().filter { $0.photo.countedFrom == nil }, rescanning: false).files
        if files > 0 { log("Put back \(Self.count(files, "original")): Loupe was closed while removing them.") }
    }

    /// After a scan: forgets what was taken out by hand, and puts back what isn't listed or recorded any more.
    /// Returns whether anything was put back.
    @discardableResult
    func settleHolding() async -> Bool {
        let all = holding.all()
        if !all.isEmpty { _ = try? holding.tick() }
        guard cloud.isWritable, let listed = try? cloud.all().isEmpty ? [:] : cloud.readBack().entries else { return false }
        var files = 0
        for held in all {
            let present = held.present
            if present.isEmpty {
                holding.forget(held)
            } else if held.photo.countedFrom == nil {
                files += await putBackLocked([held]).files
            } else if listed[held.photo.entryID] == nil {
                var isInLibrary = true
                for file in present where isInLibrary { isInLibrary = await copyInLibrary(of: file) != nil }
                guard !isInLibrary else { continue }  // put there by hand
                files += await putBackLocked([held]).files
                foundRemovalProblem = .notListed
            }
        }
        for stray in holding.strays() {
            guard let hashed = await HashedFile.read(stray.url) else { continue }
            let file = HeldPhoto.File(path: stray.path, size: hashed.identity.size, sha256: hashed.sha256, cloudPath: "")
            let day = stray.path.split(separator: "/").reduce(stray.url) { url, _ in url.deletingLastPathComponent() }
            let held = Held(photo: HeldPhoto(id: "", entryID: "", cloudFolder: "", files: [file], removedAt: 0), day: day)
            if place(of: file, in: held).entry == nil, await copyInLibrary(of: file) != nil { continue }
            files += await putBackLocked([held]).files
        }
        holding.pruneAll()
        if files > 0 { log("Put back \(Self.count(files, "original")) from the holding folder, as their record was missing.") }
        cleanPreviews()
        return files > 0
    }

    /// Previews of photos that were never recorded, left by a run that was cut off.
    private func cleanPreviews() {
        guard !isRemovingOriginals else { return }
        let folder = CloudRecords.directory(in: location.rootURL).appendingPathComponent("previews", isDirectory: true)
        let used = Set(cloud.all().map(\.preview))
        for name in (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        where !used.contains(name) && name.hasSuffix(".heic") && UUID(uuidString: String(name.dropLast(5))) != nil {
            try? FileManager.default.removeItem(at: folder.appendingPathComponent(name))
        }
    }

    // MARK: - For the settings

    /// What waits, and for how long. Also keeps the holding clock going: call it now and then while anything waits.
    public func holdingStatus() async -> HoldingStatus {
        let holding = holding
        return await (try? Self.offActor {
            var status = HoldingStatus()
            let all = holding.all()
            guard !all.isEmpty else { return status }
            let clock = try holding.tick()
            var left: [Double] = []
            for held in all {
                let present = held.present
                guard !present.isEmpty else { continue }
                status.photos += 1
                status.files += present.count
                status.bytes += present.reduce(0) { $0 + $1.size }
                left.append(max(HoldingFolder.waitingTime - (clock.waited(held.photo) ?? 0), 0))
            }
            (status.first, status.last) = (left.min() ?? 0, left.max() ?? 0)
            return status
        }) ?? HoldingStatus()
    }

    /// The cloud entries of the photos whose originals wait in the holding folder (Leaving Soon). Reads the disk.
    public nonisolated func heldEntryIDs() -> [String] {
        Set(holding.all().filter { !$0.present.isEmpty }.map(\.photo.entryID)).sorted()
    }

    @concurrent private static func offActor<T: Sendable>(_ work: @Sendable () throws -> T) async throws -> T { try work() }

    private nonisolated func logRemoval(_ report: RemovalReport) {
        func size(_ bytes: Int64) -> String { ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file) }
        if report.deletedFiles > 0 {
            log("Deleted \(Self.count(report.deletedFiles, "original")) (\(size(report.deletedBytes))) from the holding folder, after "
                + "7 days and another check of the cloud.")
        }
        if report.returnedFiles > 0 { log("Put back \(Self.count(report.returnedFiles, "original")) instead of deleting them.") }
        if report.files > 0 {
            log("Removed \(Self.count(report.files, "original")) of \(Self.count(report.photos, "photo")) (\(size(report.bytes))) from "
                + "the library. They wait 7 days in the holding folder.")
        }
        if let problem = report.problem { log("Free up space was stopped. \(problem.text)") }
    }

    /// The run's last line in Cloud Activity: what it did, and why photos stayed, counted.
    private nonisolated func noteRemovalActivity(_ report: RemovalReport) {
        if let problem = report.problem { return cloudActivity.error(.remove, "Stopped: \(problem.text)") }
        if let block = report.block, report.files + report.deletedFiles + report.returnedFiles == 0 {
            return cloudActivity.info(.remove, "Nothing removed: \(block.text)")
        }
        var did: [String] = []
        if report.photos > 0 {
            did.append("moved \(CloudActivity.count(report.photos, "photo")) (\(CloudActivity.size(report.bytes))) to the holding folder")
        }
        if report.deletedFiles > 0 {
            did.append("deleted \(CloudActivity.count(report.deletedFiles, "file")) (\(CloudActivity.size(report.deletedBytes)))")
        }
        if report.returnedFiles > 0 { did.append("put back \(CloudActivity.count(report.returnedFiles, "file"))") }
        var stayed: [String] = []
        if report.unconfirmed > 0 { stayed.append("\(report.unconfirmed.formatted()) not confirmed by the cloud") }
        if report.skipped > 0 { stayed.append("\(report.skipped.formatted()) open, just changed, locked or without a preview") }
        if report.unproven > 0 { stayed.append("\(report.unproven.formatted()) to be compared with the cloud later") }
        for (reason, n) in report.kept.sorted(by: { "\($0.key)" < "\($1.key)" }) where n > 0 {
            stayed.append("\(n.formatted()) \(Self.reasonText(reason))")
        }
        let text = "Run finished: " + (did.isEmpty ? "nothing moved" : did.joined(separator: ", ")) + (stayed.isEmpty ? "" : ". Stayed: " + stayed.joined(separator: ", "))
            + (report.hasMore ? ". More next hour" : "")
        if report.photos > 0 || report.deletedFiles > 0 { cloudActivity.success(.remove, text) } else { cloudActivity.info(.remove, text) }
    }

    private static func reasonText(_ reason: KeepReason) -> String {
        switch reason {
        case .favorite: "favorites"
        case .edited: "edited"
        case .recent: "recent"
        case .markedKeep: "marked Keep on This Mac"
        case .recentlyDeleted: "in Recently Deleted"
        case .notInCloud: "not in the cloud"
        case .downloaded: "downloaded recently"
        case .unknown: "not known well enough"
        case .otherApp: "with another app's sidecar"
        }
    }

    private static func count(_ n: Int, _ word: String) -> String { n == 1 ? "1 \(word)" : "\(n.formatted()) \(word)s" }
}

private struct RemovalRun: Sendable {
    var folder: String
    var days: Int
    var keeping: KeepRule.Choices
    var ids: [Int64]?
    var provider: any CloudProvider
    var limits: RemovalLimits
    var now: Date
    var inUse: @Sendable () async -> Set<Int64>?
    var report = RemovalReport()
}
