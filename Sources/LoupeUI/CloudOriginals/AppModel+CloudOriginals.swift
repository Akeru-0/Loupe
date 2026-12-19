import AppKit
import LoupeCore
import LoupeFeatures
import LoupeIndex
import LoupeMedia

/// Originals that are only in the cloud: downloading them when they are needed, and what the settings say about them.
/// Nothing here removes an original; see CloudRemoval.swift.
extension AppModel {
    private static let keepDaysKey = "cloud.keepDays"
    static let keepDaysChoices = [7, 14, 30, 60, 90, 180, 365]

    /// "Nextcloud": the upload folder's cloud.
    var cloudName: String {
        uploadFolder.map { CloudFolders.defaultName(for: $0).components(separatedBy: " ▸ ")[0] } ?? "the cloud"
    }

    func makeCloudDownloads() -> CloudDownloads {
        let downloads = CloudDownloads { [weak self] id, progress in
            guard let self, let library else { throw CancellationError() }
            try await library.downloadOriginals(of: id, provider: uploadProvider, progress: progress)
        }
        downloads.onFinish = { [weak self] in
            guard let self, let library else { return }
            trimConnectedCopies()
            Task { await library.finishDownloads() }
        }
        return downloads
    }

    // MARK: - Getting originals

    /// Download Original.
    func downloadOriginals(_ ids: [Int64]) {
        guard let library else { return }
        Task {
            do {
                let missing = try await Self.cloudOnly(among: ids, in: library)
                guard !missing.isEmpty else { return }
                try await cloudDownloads.fetch(missing)
            } catch { presentDownloadError(error, ids) }
        }
    }

    /// Settings ▸ Cloud ▸ Download All Originals. The photos that fail are still only in the cloud afterwards.
    func downloadAllOriginals() {
        guard let library, let ids = try? library.index.cloudOnlyPhotos() else { return }
        cloudDownloads.download(ids)
    }

    /// The photos that must be here but aren't: those marked Keep on This Mac, and favorites and edited photos while the
    /// settings keep them. `retrying`: also the ones that failed before.
    func downloadWantedOriginals(retrying: Bool) {
        // While Free up space is off, its settings are hidden, so they don't count.
        let wanted = removesOriginals ? keeping : KeepRule.Choices()
        guard let ids = try? library?.index.cloudOnlyPhotos(wanted: wanted), !ids.isEmpty else { return }
        cloudDownloads.download(ids.filter { retrying || cloudDownloads.errors[$0] == nil })
    }

    /// Runs `work` once the originals of `ids` are on this Mac. Throws if one can't be downloaded.
    func withOriginals(of ids: [Int64], _ work: () async throws -> Void) async throws {
        if let library {
            useConnected(ids)
            originalsInUse.formUnion(ids)
            let missing = try await Self.cloudOnly(among: ids, in: library)
            if !missing.isEmpty {
                notifyBriefly(missing.count == 1 ? "Downloading the original…" : "Downloading \(missing.count.formatted()) originals…")
                do { try await cloudDownloads.fetch(missing) } catch { throw explained(error, missing) }
            }
        }
        try await work()
    }

    @concurrent nonisolated static func cloudOnly(among ids: [Int64], in library: Library) async throws -> [Int64] {
        try library.index.cloudOnly(among: ids)
    }

    struct DownloadError: LocalizedError { var errorDescription: String? }

    func explained(_ error: any Error, _ ids: [Int64]) -> any Error {
        if error is CancellationError { return DownloadError(errorDescription: "The download was stopped.") }
        guard error as? CloudOriginalError == .unavailable else { return error }
        let connected = ids.lazy.compactMap { try? self.library?.index.photo(id: $0) }.compactMap(self.connectedName).first
        return DownloadError(errorDescription: "\(connected ?? cloudName) isn't available right now, so the original can't be downloaded.")
    }

    private func presentDownloadError(_ error: any Error, _ ids: [Int64]) {
        if !(error is CancellationError) { present(explained(error, ids)) }
    }

    /// What the viewer says when a photo's download failed.
    func downloadProblem(of photo: PhotoRecord) -> String? {
        photo.id.flatMap { cloudDownloads.errors[$0] }.map {
            $0 as? CloudOriginalError == .unavailable
                ? "\(connectedName(of: photo) ?? cloudName) isn't available right now — showing the preview." : $0.localizedDescription
        }
    }

    // MARK: - Actions

    /// Entries that don't touch the photos' files. Nextcloud links download what they need themselves.
    private static let entriesWithoutOriginals: Set<String> = [
        "edit-in.choose", "share.removeLocation", "share.cloud.add", "scripts.open-folder", "share.nextcloud",
    ]

    /// The features' entries for a selection. Those that work on files download missing originals first.
    func actionEntries(for selection: ActionSelection) -> [[ActionMenuEntry]] {
        let entries = registry.actions.map { $0.entries(for: selection) }
        // Also a copy of a connected folder's photo that is here: it must stay while it is worked on.
        // And an original that could be removed meanwhile.
        let photos = selection.photos.filter { $0.cloudID != nil || $0.connectedFolder != nil || removesOriginals }
        guard !photos.isEmpty else { return entries }
        let isCopy = photos.contains { $0.connectedFolder != nil }
        return entries.map { $0.map { downloadingFirst($0, photos.compactMap(\.id), isCopy: isCopy) } }
    }

    private func downloadingFirst(_ entry: ActionMenuEntry, _ ids: [Int64], isCopy: Bool) -> ActionMenuEntry {
        // Edit ▸ an app only makes it the default editor.
        guard !Self.entriesWithoutOriginals.contains(entry.id), !entry.id.hasPrefix("edit-in.app.") else { return entry }
        var entry = entry
        entry.children = entry.children.map { downloadingFirst($0, ids, isCopy: isCopy) }
        if let perform = entry.perform {
            entry.perform = { [weak self] context in
                guard let self else { return }
                try await withOriginals(of: ids) { try await perform(context) }
                if isCopy, entry.id == "edit-in" {
                    notifyBriefly("You're editing a copy. Use Copy to Library to keep it in the library.")
                }
            }
        }
        return entry
    }

    /// Download Original(s), Keep on This Mac and Keep Only in Cloud, for the context menu. They are there for every photo a
    /// cloud has to do with, greyed out when there is nothing to do.
    func cloudMenuItems(for photos: [PhotoRecord]) -> [NSMenuItem] {
        let connected = photos.filter { $0.connectedFolder != nil }
        let own = photos.filter { $0.connectedFolder == nil }
        let concerned = connected + (uploadFolder != nil || own.contains { $0.cloudID != nil } ? own : [])
        guard !concerned.isEmpty else { return [] }
        let missing = concerned.filter { $0.cloudID != nil }.compactMap(\.id), inLibrary = (try? library?.index.connectedInLibrary(among: connected.compactMap(\.id))) ?? [:]
        // The library's own copy of a connected photo is dealt with there.
        let here = concerned.filter { $0.cloudID == nil && inLibrary[$0.id!] == nil }
        var items: [NSMenuItem] = []

        let download = ClosureMenuItem(missing.count > 1 ? "Download \(missing.count.formatted()) Originals" : "Download Original") {
            [weak self] in self?.downloadOriginals(missing)
        }
        if missing.isEmpty { (download.isEnabled, download.toolTip) = (false, "The original is on this Mac already.") }
        items.append(download)

        // From a connected folder, keeping means a file of one's own in the library.
        func isKept(_ photo: PhotoRecord) -> Bool { photo.connectedFolder == nil ? photo.keepLocal : inLibrary[photo.id!] == true }
        let areKept = concerned.allSatisfy(isKept), ownIDs = concerned.filter { $0.connectedFolder == nil }.compactMap(\.id)
        let toCopy = connected.compactMap(\.id).filter { inLibrary[$0] == nil }
        let keep = ClosureMenuItem("Keep on This Mac") { [weak self] in
            self?.setKeepLocal(ownIDs, !areKept)
            if !toCopy.isEmpty { self?.copyToLibrary(toCopy, keeping: true) }
        }
        keep.state = areKept ? .on : concerned.contains(where: isKept) ? .mixed : .off
        if ownIDs.isEmpty, toCopy.isEmpty {
            (keep.isEnabled, keep.toolTip) = (false, "Your library has \(connected.count == 1 ? "this photo" : "these photos") already.")
        }
        items.append(keep)

        let cloudOnly = ClosureMenuItem("Keep Only in Cloud") { [weak self] in
            guard let self else { return }
            Task { await self.switchToCloudOnly(here) }
        }
        // Only own photos, and none can go: Free up space is off, or they stay anyway, such as favorites. A connected
        // folder's copy can always go.
        let ownHere = here.filter { $0.connectedFolder == nil }.compactMap(\.id)
        let staying = removesOriginals ? stayingAnyway(ownHere) : [:]
        if !ownHere.isEmpty, ownHere.count == here.count, !removesOriginals || staying.count == ownHere.count {
            cloudOnly.isEnabled = false
            cloudOnly.toolTip = removesOriginals ? Self.stayTip(Array(staying.values), keeping)
                : "Turn on “Free up space on this Mac” in Settings ▸ Cloud."
        } else if here.isEmpty {
            cloudOnly.isEnabled = false
            if inLibrary.values.contains(true) {
                cloudOnly.toolTip = "Your library has its own copy. Choose this for the photo in the library, or delete it there."
            } else { cloudOnly.state = .on }
        }
        items.append(cloudOnly)

        if !connected.isEmpty {
            items.append(ClosureMenuItem(connected.count == 1 ? "Copy to Library" : "Copy \(connected.count.formatted()) Photos to Library") {
                [weak self] in self?.copyToLibrary(connected.compactMap(\.id))
            })
        }
        return items
    }

    /// Keep Only in Cloud; takes back Keep on This Mac. From connected folders the Mac only has copies, which go at once. The
    /// library's own originals go only if the user has turned on Free up space on this Mac.
    func switchToCloudOnly(_ photos: [PhotoRecord]) async {
        guard let library else { return }
        let connected = photos.filter { $0.connectedFolder != nil }.compactMap(\.id)
        let own = photos.filter { $0.connectedFolder == nil }.compactMap(\.id)
        let canRemove = removesOriginals
        // Own photos are unmarked only if they are chosen (`keepOnlyInCloud(choosing:)`).
        let marked = photos.filter(\.keepLocal).compactMap(\.id).filter(Set(connected).contains)
        if let error = await library.apply([.setKeepLocal(false)], to: marked).values.first { return present(error) }
        if !connected.isEmpty {
            let removed = await library.removeConnectedCopies(of: connected, inUse: connectedCopiesInUse)
            let left = connected.count - removed
            notifyBriefly(left == 0
                ? (removed == 1 ? "The copy was removed from this Mac." : "\(removed.formatted()) copies were removed from this Mac.")
                : "\(left == 1 ? "1 copy stays" : "\(left.formatted()) copies stay") on this Mac for now: open, used by another app, or changed.")
        }
        guard !own.isEmpty else { return }
        if canRemove { return await keepOnlyInCloud(choosing: own) }
        cloudAlert = CloudAlert(
            title: "Free up space on this Mac is off",
            message: "Your own photos leave this Mac only when it is on. Turn it on in Settings ▸ Cloud once the cloud's disk is "
                + "backed up.",
            opensSettings: true, dismiss: "Cancel")
    }

    /// The missing originals of marked photos follow with `downloadWantedOriginals`.
    func setKeepLocal(_ ids: [Int64], _ keep: Bool) {
        guard let library, !ids.isEmpty else { return }
        Task {
            let errors = await library.apply([.setKeepLocal(keep)], to: ids)
            if let error = errors.values.first { present(error) }
        }
    }

    // MARK: - Previews

    /// A preview couldn't be shown: gets another from the cloud, once per photo and launch. `onlyQuick`: a tile, not the
    /// photo being looked at.
    @discardableResult
    func repairPreview(of id: Int64, onlyQuick: Bool) async -> Bool {
        if let connected = await connectedPreview(of: id) { return connected }
        guard let library, !onlyQuick || (!previewsCostDownloads && triedPreviews.insert(id).inserted) else { return false }
        let previous = previewRepair
        let task = Task { [previewSource, uploadProvider] in
            _ = await previous?.value  // one at a time
            return await library.repairPreview(of: id, source: previewSource, provider: uploadProvider, onlyQuick: onlyQuick)
        }
        previewRepair = task
        let result = await task.value
        if result == .repairedByDownloading { previewsCostDownloads = true }
        return result == .repaired || result == .repairedByDownloading
    }

    // MARK: - Settings

    func setKeepDays(_ days: Int) {
        keepDays = days
        preferences.set(String(days), forKey: Self.keepDaysKey)
    }

    func loadKeepDays() {
        if let saved = preferences.string(forKey: Self.keepDaysKey).flatMap(Int.init), KeepRule.daysRange.contains(saved) {
            keepDays = saved
        }
    }

    /// The dry run: counts again, off the main thread.
    func refreshCloudSavings() async {
        guard let library, let folder = uploadFolder else { return cloudSavings = nil }
        let (days, keeping) = (keepDays, keeping)
        let counted = await Task.detached(priority: .userInitiated) { () -> (CloudSavings, CloudOnlyCount)? in
            let index = library.index
            guard let savings = try? index.cloudSavings(
                folder: CloudUploader.recordedPath(of: folder), days: days, keeping: keeping, root: library.location.rootURL),
                let count = try? index.cloudOnlyCount()
            else { return nil }
            return (savings, count)
        }.value
        guard !Task.isCancelled, self.library === library else { return }
        (cloudSavings, cloudOnlyCount) = (counted?.0, counted?.1 ?? CloudOnlyCount())
    }

    var cloudSavingsText: String {
        guard removesOld else { return "Photos leave this Mac only when you choose Keep Only in Cloud." }
        guard let savings = cloudSavings else { return "Counting…" }
        guard savings.photos > 0 else { return "With these rules, no photos could be kept only in \(cloudName) yet." }
        let size = ByteCountFormatter.string(fromByteCount: savings.bytes, countStyle: .file)
        let photos = savings.photos == 1 ? "1 photo" : "\(savings.photos.formatted()) photos"
        return "With these rules, \(photos) (\(size)) could be kept only in \(cloudName)."
    }

    /// Settings ▸ Cloud: what stays, as the settings say.
    var stayCaption: String {
        let kept = (keeping.favorites ? "favorites, " : "") + (keeping.edited ? "edited, " : "")
        guard removesOld else {
            return "Chosen photos still stay if they are \(kept)open, in Recently Deleted, or not confirmed by \(cloudName)."
        }
        return "Photos stay on this Mac if they are \(kept)marked Keep on This Mac, taken or added in this time, in Recently "
            + "Deleted, or not confirmed by \(cloudName). Keep Only in Cloud ignores the time."
    }

    /// The upload folder holds originals that are nowhere else: it can't be changed or turned off before they are here.
    var uploadFolderIsNeeded: Bool {
        guard let library else { return false }
        return (try? library.index.cloudOnlyCount()).map { $0.photos > 0 } ?? true
    }

    func presentUploadFolderIsNeeded() {
        present(DownloadError(errorDescription:
            "Some originals are only in \(cloudName). Choose Download All Originals first, then change the folder."))
    }
}
