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

/// Why Keep Only in Cloud can't do what was asked, as a dialog. `opensSettings`: it offers Open Settings.
struct CloudAlert: Equatable {
    var title: String
    var message: String
    var opensSettings: Bool
    /// The other button.
    var dismiss: String
}

/// Removing originals the cloud has (`Library.removeOriginals`): off until the user turns it on for a library. A run
/// follows each finished backup pass, in the same task, so a backup and a removal never overlap.
extension AppModel {
    private static let removalKey = "cloud.removeOriginals"
    private static let keepingKey = "cloud.keep"
    private static let removesOldKey = "cloud.removeOld"
    /// Keep Only in Cloud's photos that haven't left yet, per library root, by key (`PhotoRecord.key`).
    private static let chosenKey = "cloud.keepOnlyInCloud"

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
        keepingByRoot = preferences.string(forKey: Self.keepingKey)
            .flatMap { try? JSONDecoder().decode([String: KeepRule.Choices].self, from: Data($0.utf8)) } ?? [:]
        removesOldByRoot = preferences.string(forKey: Self.removesOldKey)
            .flatMap { try? JSONDecoder().decode([String: Bool].self, from: Data($0.utf8)) } ?? [:]
    }

    /// Remove older photos automatically: the keep rule's photos go too, not only those chosen with Keep Only in Cloud.
    /// Off until the user turns it on, for each library.
    var removesOld: Bool { removesOldByRoot[effectiveSettings.rootPath] ?? false }

    func setRemovesOld(_ on: Bool) {
        guard on != removesOld else { return }
        removesOldByRoot[effectiveSettings.rootPath] = on
        if let data = try? JSONEncoder().encode(removesOldByRoot) {
            preferences.set(String(decoding: data, as: UTF8.self), forKey: Self.removesOldKey)
        }
        log("Remove older photos automatically was turned \(on ? "on" : "off").")
        if on, removesOriginals { scheduleUpload() } else if !on { restartRemoval() }
    }

    /// Keep favorites / edited photos on this Mac, for this library. Both are on until the user turns one off.
    var keeping: KeepRule.Choices { keepingByRoot[effectiveSettings.rootPath] ?? KeepRule.Choices() }

    /// Turned on again, the originals it keeps that are only in the cloud are downloaded.
    func setKeeping(_ keeping: KeepRule.Choices) {
        let before = self.keeping
        guard keeping != before else { return }
        keepingByRoot[effectiveSettings.rootPath] = keeping
        if let data = try? JSONEncoder().encode(keepingByRoot) {
            preferences.set(String(decoding: data, as: UTF8.self), forKey: Self.keepingKey)
        }
        refreshSidebar()  // Kept on This Mac
        if keeping.favorites && !before.favorites || keeping.edited && !before.edited {
            restartRemoval()  // what runs now must not go on by the old settings
            downloadWantedOriginals(retrying: true)
        }
    }

    /// Stricter settings while originals are being removed: stops that run after the photos it is moving right now, and
    /// starts again with the settings as they are. Those in the holding folder go back if they must stay now.
    private func restartRemoval() {
        guard isFreeingSpace else { return }
        cancelUpload()
        scheduleUpload()
    }

    // MARK: - Keep Only in Cloud's photos, kept until they have left

    /// The chosen photos of this library, by key, so that they are found again after a relaunch, also in a new index.
    private func saveChosen() {
        guard let library else { return }
        var all = savedChosen
        let keys = (try? library.index.keys(of: Array(keepOnlyInCloud))) ?? []
        all[effectiveSettings.rootPath] = keys.isEmpty ? nil : keys
        if let data = try? JSONEncoder().encode(all) {
            preferences.set(String(decoding: data, as: UTF8.self), forKey: Self.chosenKey)
        }
    }

    private var savedChosen: [String: [String]] {
        preferences.string(forKey: Self.chosenKey)
            .flatMap { try? JSONDecoder().decode([String: [String]].self, from: Data($0.utf8)) } ?? [:]
    }

    /// Once the library is open. Photos that can't be found any more are dropped.
    func restoreChosen() {
        guard let library, removesOriginals else { return }
        let keys = savedChosen[effectiveSettings.rootPath] ?? []
        keepOnlyInCloud = Set(keys.compactMap { try? library.index.photo(key: $0)?.id })
        if keepOnlyInCloud.count != keys.count { saveChosen() }
        if !keepOnlyInCloud.isEmpty { scheduleUpload() }
    }

    /// Keep on This Mac for an album: its photos aren't chosen to leave any more.
    func unchoose(_ ids: [Int64]) {
        guard !keepOnlyInCloud.isDisjoint(with: ids) else { return }
        keepOnlyInCloud.subtract(ids)
        saveChosen()
    }

    /// Of the chosen photos, those still to remove: there, not only in the cloud yet, and not kept for a reason waiting
    /// doesn't change (a favorite while favorites stay, marked Keep on This Mac, in Recently Deleted…).
    func stillChosen(_ ids: [Int64]) -> Set<Int64> {
        guard let index = library?.index else { return [] }
        let missing = (try? index.missing(among: ids)) ?? []
        let done = Set((try? index.cloudOnly(among: ids)) ?? [])
        let staying = (try? index.staysAnyway(among: ids, keeping)) ?? [:]
        return Set(ids.filter { !missing.contains($0) && !done.contains($0) && staying[$0] == nil })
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
        refreshSidebar()  // Kept on This Mac
        log("Free up space on this Mac was turned on.")
        scheduleUpload()
    }

    /// What is in the holding folder stays there, and isn't deleted, until it is put back or this is turned on again.
    func turnOffRemoval(problem: RemovalProblem? = nil) {
        guard let setting = removalSetting else { return }
        let wasOn = removesOriginals
        saveRemovalSetting(RemovalSetting(isOn: false, folder: setting.folder, problem: problem))
        refreshSidebar()  // Kept on This Mac
        keepOnlyInCloud = []
        saveChosen()
        downloadWantedOriginals(retrying: false)  // the hidden settings no longer count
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
                inCloudFolder: uploadFolder, days: keepDays, keeping: keeping, only: ids, removingOld: removesOld,
                backupFinished: true, provider: uploadProvider, inUse: { [weak self] in await self?.photosInUse() })
            if let problem = report.problem, self.library === library {
                turnOffRemoval(problem: problem)
                alertMessage = "Loupe stopped removing originals from this Mac. \(problem.text)"
            }
            return report
        }
        // Chosen photos stay chosen until they have left, or must stay for good; each run tries again.
        let wanted = Array(keepOnlyInCloud)
        if !wanted.isEmpty {
            let report = await run(wanted)
            guard self.library === library, report.problem == nil else { return }
            let left = stillChosen(wanted)
            keepOnlyInCloud = keepOnlyInCloud.subtracting(wanted).union(left)
            saveChosen()
            if announcesChoice, !Task.isCancelled {
                announcesChoice = false
                notifyBriefly(Self.text(report, of: wanted.count, cloud: cloudName)
                    + (left.isEmpty ? "" : " Loupe tries again after the next backup."))
            }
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
                if removesOriginals, hasMoreToRemove || !keepOnlyInCloud.isEmpty || Date().timeIntervalSince(lastRemoval) > 86400 {
                    scheduleUpload()
                }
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

    /// Keep Only in Cloud: after the next backup pass, or after the one running now; they stay chosen until they have left.
    /// Photos that would stay anyway aren't chosen, and the notice says so; if none can go, a dialog says why.
    func keepOnlyInCloud(_ ids: [Int64]) {
        keepOnlyInCloud(ids, staying: stayingAnyway(ids))
    }

    private func keepOnlyInCloud(_ ids: [Int64], staying: [Int64: StayReason]) {
        guard removesOriginals, !ids.isEmpty else { return }
        let leaving = ids.filter { staying[$0] == nil }
        let stays = staying.isEmpty ? "" : Self.stayText(Array(staying.values))
        guard !leaving.isEmpty else {
            let bySettings = staying.values.contains { $0 == .favorite && keeping.favorites || $0 == .edited && keeping.edited }
            return cloudAlert = CloudAlert(
                title: ids.count == 1 ? "This photo stays on this Mac" : "These photos stay on this Mac",
                message: stays + (bySettings ? " Favorites and edited photos stay as set in Settings ▸ Cloud." : ""),
                opensSettings: bySettings, dismiss: "OK")
        }
        let what = staying.isEmpty ? (ids.count == 1 ? "The original leaves" : "The originals leave")
            : "\(Self.count(leaving.count, "original")) \(leaving.count == 1 ? "leaves" : "leave")"
        let when = uploadTask != nil ? "after the backup that's running now has finished"
            : "once the backup has finished and \(cloudName) has confirmed \(leaving.count == 1 ? "it" : "them")"
        // As the removal does: they are skipped while open, and tried again after the next backup.
        let open = photosInUse().map { Set(leaving).intersection($0).count } ?? 0
        let later = open == 0 ? "" : open == 1 ? " 1 open photo leaves once it's closed."
            : " \(open.formatted()) open photos leave once they're closed."
        notifyBriefly("\(what) this Mac \(when)." + (stays.isEmpty ? "" : " " + stays) + later)
        keepOnlyInCloud.formUnion(leaving)
        announcesChoice = true
        saveChosen()
        scheduleUpload()
    }

    /// Keep Only in Cloud from the menu: takes back Keep on This Mac only for the photos that are chosen.
    func keepOnlyInCloud(choosing ids: [Int64]) async {
        let staying = stayingAnyway(ids)
        let marked = (try? library?.index.staysAnyway(among: ids, KeepRule.Choices(favorites: false, edited: false))) ?? [:]
        let unmark = ids.filter { staying[$0] == nil && marked[$0] == .markedKeep }
        if let library, let error = await library.apply([.setKeepLocal(false)], to: unmark).values.first { return present(error) }
        keepOnlyInCloud(ids, staying: staying)
    }

    /// The dialog's buttons.
    func answerCloudAlert(openingSettings: Bool) {
        cloudAlert = nil
        if openingSettings { showCloudSettings() }
    }

    /// Of `ids`, the photos Keep Only in Cloud leaves here for good, and why: favorites and edited photos (as the settings
    /// say), ones with another app's sidecar, ones in Recently Deleted. One query. Keep on This Mac doesn't count: Keep
    /// Only in Cloud takes it back. Open photos don't either: they leave once closed.
    func stayingAnyway(_ ids: [Int64]) -> [Int64: StayReason] {
        guard let library else { return [:] }
        return ((try? library.index.staysAnyway(among: ids, keeping)) ?? [:]).compactMapValues {
            switch $0 {
            case .favorite: .favorite
            case .edited: .edited
            case .otherApp: .otherApp
            case .recentlyDeleted: .deleted
            default: nil
            }
        }
    }

    enum StayReason: CaseIterable { case favorite, edited, otherApp, deleted }

    /// Why Keep Only in Cloud is greyed out, and what in Settings would change it: "Favorites stay on this Mac. Turn off
    /// “Keep favorites on this Mac” in Settings ▸ Cloud."
    static func stayTip(_ reasons: [StayReason], _ keeping: KeepRule.Choices) -> String {
        let kinds = Set(reasons)
        var settings: [String] = []
        if kinds.contains(.favorite), keeping.favorites { settings.append("“Keep favorites on this Mac”") }
        if kinds.contains(.edited), keeping.edited { settings.append("“Keep edited photos on this Mac”") }
        let what = !kinds.isSubset(of: [.favorite, .edited]) ? stayText(reasons)
            : (kinds.count > 1 ? "Favorites and edited photos" : kinds.first == .favorite ? "Favorites" : "Edited photos")
                + " stay on this Mac."
        return what + (settings.isEmpty ? "" : " Turn off \(settings.joined(separator: " and ")) in Settings ▸ Cloud.")
    }

    /// "2 favorites and 1 edited photo stay on this Mac."
    static func stayText(_ reasons: [StayReason]) -> String {
        let parts = StayReason.allCases.compactMap { reason -> String? in
            let n = reasons.filter { $0 == reason }.count
            guard n > 0 else { return nil }
            return switch reason {
            case .favorite: count(n, "favorite")
            case .edited: n == 1 ? "1 edited photo" : "\(n.formatted()) edited photos"
            case .otherApp: count(n, "photo") + " with another app's sidecar"
            case .deleted: count(n, "photo") + " in Recently Deleted"
            }
        }
        let list = parts.count > 1 ? parts.dropLast().joined(separator: ", ") + " and " + parts.last! : parts.joined()
        return list + (reasons.count == 1 ? " stays" : " stay") + " on this Mac."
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

    /// For Leaving Soon's subtitle: when the originals that wait leave this Mac. Empty while none are deleted.
    func leavingText(now: Date = Date()) -> String {
        guard holdingStatus.files > 0, removesOriginals else { return "" }
        func day(_ seconds: Double) -> String { now.addingTimeInterval(seconds).formatted(.dateTime.day().month(.wide)) }
        let (first, last) = (day(holdingStatus.first), day(holdingStatus.last))
        return first == last ? "Leaving around \(first)" : "Leaving between \(first) and \(last)"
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
        case .otherApp: "another app's sidecar"
        }
    }

    private static func count(_ n: Int, _ word: String) -> String { n == 1 ? "1 \(word)" : "\(n.formatted()) \(word)s" }
}
