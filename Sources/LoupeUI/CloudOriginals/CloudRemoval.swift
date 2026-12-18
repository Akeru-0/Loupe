import Foundation
import LoupeCore
import LoupeIndex

/// Free up space on this Mac, as chosen for one library.
struct RemovalSetting: Codable, Equatable {
    var isOn: Bool
    /// The upload folder it was turned on for. With another one it is off.
    var folder: String
    /// Why Loupe turned it off itself.
    var problem: RemovalProblem?
}

/// Removing originals the cloud has (`Library.removeOriginals`): off until the user turns it on for a library. A run
/// follows each finished backup pass, in the same task, so a backup and a removal never overlap.
extension AppModel {
    private static let removalKey = "cloud.removeOriginals"

    private var removalSetting: RemovalSetting? { removalByRoot[effectiveSettings.rootPath] }

    var removesOriginals: Bool {
        guard let setting = removalSetting, let uploadFolder else { return false }
        return setting.isOn && setting.folder == uploadFolder.path
    }

    /// Why it is off, if Loupe turned it off.
    var removalProblem: RemovalProblem? { removesOriginals ? nil : removalSetting?.problem }

    func loadRemovalSettings() {
        removalByRoot = preferences.string(forKey: Self.removalKey)
            .flatMap { try? JSONDecoder().decode([String: RemovalSetting].self, from: Data($0.utf8)) } ?? [:]
    }

    private func saveRemovalSetting(_ setting: RemovalSetting?) {
        removalByRoot[effectiveSettings.rootPath] = setting
        if let data = try? JSONEncoder().encode(removalByRoot) {
            preferences.set(String(decoding: data, as: UTF8.self), forKey: Self.removalKey)
        }
    }

    /// Only with the checkbox ticked, and only for a folder whose app says what is uploaded.
    func turnOnRemoval(cloudIsBackedUp: Bool) {
        guard cloudIsBackedUp, let uploadFolder, removalUnavailable == nil, !removesOriginals else { return }
        saveRemovalSetting(RemovalSetting(isOn: true, folder: uploadFolder.path))
        log("Free up space on this Mac was turned on.")
        scheduleUpload()
    }

    /// What is in the holding folder stays there, and isn't deleted, until it is put back or this is turned on again.
    func turnOffRemoval(problem: RemovalProblem? = nil) {
        guard let setting = removalSetting else { return }
        let wasOn = removesOriginals
        saveRemovalSetting(RemovalSetting(isOn: false, folder: setting.folder, problem: problem))
        keepOnlyInCloud = []
        guard wasOn, problem == nil else { return }
        log("Free up space on this Mac was turned off.")
        if isFreeingSpace {  // stops it after the photos it is moving right now
            cancelUpload()
            scheduleUpload()
        }
    }

    // MARK: - Runs

    /// After a backup pass that finished.
    func freeSpace(in library: Library, uploadFolder: URL) async {
        guard removesOriginals else { return }
        isFreeingSpace = true
        defer { isFreeingSpace = false }
        func run(_ ids: [Int64]?) async -> RemovalReport {
            let report = await library.removeOriginals(
                inCloudFolder: uploadFolder, days: keepDays, only: ids, backupFinished: true, provider: uploadProvider,
                inUse: { [weak self] in await self?.photosInUse() })
            if let problem = report.problem, self.library === library {
                turnOffRemoval(problem: problem)
                alertMessage = "Loupe stopped removing originals from this Mac. \(problem.text)"
            }
            return report
        }
        let wanted = Array(keepOnlyInCloud)
        keepOnlyInCloud = []
        if !wanted.isEmpty {
            let report = await run(wanted)
            if report.problem == nil, !Task.isCancelled { notifyBriefly(Self.text(report, of: wanted.count, cloud: cloudName)) }
        }
        guard removesOriginals, !Task.isCancelled else { return }
        let report = await run(nil)
        hasMoreToRemove = report.hasMore
        lastRemoval = Date()
        holdingStatus = await library.holdingStatus()
    }

    /// Photos that are shown, or that went to another app since Loupe was opened. Nil: any may be.
    func photosInUse() -> Set<Int64>? {
        guard slideshow == nil else { return nil }
        return originalsInUse.union(cloudDownloads.states.keys).union([viewerPhotoID].compactMap(\.self))
    }

    /// Every hour: the holding folder's clock goes on, and what the last hour's limit left over is removed. Once a day
    /// without that.
    func followHolding() {
        holdingTimer?.cancel()
        holdingTimer = Task { [weak self] in
            while !Task.isCancelled {
                guard let self, let library else { return }
                let status = await library.holdingStatus()
                guard !Task.isCancelled, self.library === library else { return }
                holdingStatus = status
                if removesOriginals, hasMoreToRemove || Date().timeIntervalSince(lastRemoval) > 86400 { scheduleUpload() }
                let pause = holdingInterval
                try? await Task.sleep(for: pause)
            }
        }
    }

    func stopFollowingHolding() {
        holdingTimer?.cancel()
        holdingTimer = nil
        (holdingStatus, removalUnavailable, originalsInUse, keepOnlyInCloud) = (HoldingStatus(), nil, [], [])
        (hasMoreToRemove, lastRemoval) = (false, .distantPast)
    }

    // MARK: - Actions

    /// Keep Only in Cloud: with the next backup pass, which starts now.
    func keepOnlyInCloud(_ ids: [Int64]) {
        guard removesOriginals, !ids.isEmpty else { return }
        keepOnlyInCloud.formUnion(ids)
        notifyBriefly("\(ids.count == 1 ? "The original leaves" : "The originals leave") this Mac once the backup has finished.")
        scheduleUpload()
    }

    func putAllBack() async {
        guard let library else { return }
        let result = await library.putAllBack()
        guard self.library === library else { return }
        holdingStatus = await library.holdingStatus()
        if result.failed > 0 {
            alertMessage = "\(Self.count(result.failed, "original")) couldn't be put back. The files are still in "
                + ".loupe/cloud/removed in your library."
        } else if result.files > 0 {
            notifyBriefly("\(Self.count(result.files, "original")) put back.")
        }
    }

    // MARK: - Texts

    /// Asks the folder off the main thread.
    func refreshRemoval() async {
        guard let library, let folder = uploadFolder else { return }
        let provider = uploadProvider
        let tracks = await Task.detached(priority: .userInitiated) { provider.tracksUploads(folder) }.value
        let status = await library.holdingStatus()
        guard !Task.isCancelled, self.library === library, uploadFolder == folder else { return }
        removalUnavailable = tracks ? nil
            : "Not available with this folder: it can't confirm that a photo was really uploaded, as iCloud Drive or a sync "
                + "app's folder can. A NAS or plain folder can't."
        holdingStatus = status
    }

    /// What waits in the holding folder, and when that frees space. Empty if nothing does.
    func holdingText(now: Date = Date()) -> String {
        guard holdingStatus.files > 0 else { return "" }
        let size = ByteCountFormatter.string(fromByteCount: holdingStatus.bytes, countStyle: .file)
        let text = "\(Self.count(holdingStatus.files, "removed original")) (\(size)) \(holdingStatus.files == 1 ? "is" : "are") "
            + "still on this Mac, in a holding folder."
        guard removesOriginals else { return text + " Nothing is deleted from it while this is off." }
        func day(_ seconds: Double) -> String {
            now.addingTimeInterval(seconds).formatted(.dateTime.day().month(.wide))
        }
        let (first, last) = (day(holdingStatus.first), day(holdingStatus.last))
        return text + (first == last ? " This space is freed around \(first)." : " This space is freed between \(first) and \(last).")
            + " The 7 days only go by while this Mac is on."
    }

    static func text(_ report: RemovalReport, of wanted: Int, cloud: String) -> String {
        var parts: [String] = []
        if report.photos > 0 {
            parts.append("\(count(report.photos, "photo")) \(report.photos == 1 ? "is" : "are") now only in \(cloud). "
                + "The originals wait 7 days on this Mac.")
        }
        if wanted > report.photos {
            var reasons = report.kept.sorted { $0.value > $1.value }.map { reason($0.key, cloud: cloud) }
            if report.unconfirmed > 0 { reasons.append("not confirmed by \(cloud)") }
            if report.skipped > 0 { reasons.append("open, locked or just changed") }
            if report.hasMore { reasons.append("over this hour's limit") }
            if let block = report.block { reasons = [block.text] }
            var seen: Set<String> = []
            reasons = reasons.filter { seen.insert($0).inserted }
            parts.append("\(count(wanted - report.photos, "photo")) \(wanted - report.photos == 1 ? "stays" : "stay") on this Mac"
                + (reasons.isEmpty ? "." : ": " + reasons.joined(separator: ", ") + (report.block == nil ? "." : "")))
        }
        return parts.joined(separator: " ")
    }

    private static func reason(_ reason: KeepReason, cloud: String) -> String {
        switch reason {
        case .favorite: "favorite"
        case .edited: "edited"
        case .recent: "recent"
        case .downloaded: "downloaded recently"
        case .markedKeep: "marked Keep on This Mac"
        case .recentlyDeleted: "in Recently Deleted"
        case .notInCloud: "not confirmed by \(cloud)"
        case .unknown: "not everything about it is known"
        }
    }

    private static func count(_ n: Int, _ word: String) -> String { n == 1 ? "1 \(word)" : "\(n.formatted()) \(word)s" }
}
