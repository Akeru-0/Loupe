import AppKit
import LoupeFeatures
import LoupeIndex

/// What the cloud upload is doing, for the settings.
enum CloudUploadStatus: Equatable {
    /// No upload folder chosen.
    case off
    case running(CloudUploadProgress)
    /// The last pass finished, or paused.
    case finished(CloudUploadReport, at: Date)
    /// The folder couldn't be used (not mounted, inside the library…); nothing was recorded per photo.
    case unavailable(String)

    /// `cloud` is the upload folder's cloud ("Nextcloud"), `speed` the limit in MB/s (0: none).
    func text(cloud: String, speed: Int = 0) -> String {
        switch self {
        case .off: return ""
        case .running(let progress):
            guard progress.total > 0 else { return "Checking what to upload…" }
            let text = "Backing up… \(progress.done.formatted()) of \(progress.total.formatted()) files"
            if progress.stuck > 0 {
                return text + " · \(cloud) can't upload \(CloudActivity.count(progress.stuck, "file")); "
                    + "Loupe is sending \(progress.stuck == 1 ? "it" : "them") again"
            }
            if progress.isWaiting { return text + " · waiting for \(cloud) to confirm" }
            return speed > 0 ? text + " · limited to \(speed) MB/s" : text
        case .finished(let report, let at):
            var text: String
            switch report.paused {
            case .lowDiskSpace:
                text = "Paused: low disk space. Loupe keeps 10 GB free. Free up some space; Loupe "
                    + "tries again in 15 minutes, or choose Try Now."
            case .noConfirmation:
                text = "Paused: \(cloud) isn't confirming uploads. Check that its app is running and online, and that "
                    + "the cloud isn't full. Loupe tries again in 15 minutes, or choose Try Now."
            case nil: text = report.failed == 0 ? "Up to date" : ""
            }
            if report.failed > 0 {
                text += (text.isEmpty ? "" : "\n") + "\(report.failed.formatted()) files couldn't be uploaded (see Unable to Upload)"
            }
            if report.uploaded > 0 { text += " · \(report.uploaded.formatted()) uploaded" }
            text += " · \(at.formatted(date: .omitted, time: .shortened))"
            if let first = report.firstFailure { text += "\n" + first }
            return text
        case .unavailable(let message): return message
        }
    }
}

extension CloudUploadReport {
    /// For the Activity Log, to learn why a cloud refuses.
    var evictionNote: String? {
        evictionRefusal.map {
            "Cloud Upload: a copy couldn't be made online-only at first: \($0). Still on this Mac: \(notEvicted.formatted())"
        }
    }
}

/// Uploading the library to the cloud through a synced folder (`CloudUploader`): the folder is chosen per library;
/// a pass runs after the library has started, after changes (coalesced), on demand, and a while after one that paused.
/// Files that fail are listed under Unable to Upload.
extension AppModel {
    private static let uploadFoldersKey = "upload.folders"
    private static let uploadSpeedKey = "upload.speed"
    private static let fullCheckDaysKey = "upload.fullCheckDays"
    /// Daily, every 3 days, weekly.
    static let fullCheckChoices = [1, 3, 7]
    /// MB/s; 0 is no limit.
    static let uploadSpeeds = [0, 10, 5, 2, 1]

    var uploadFolder: URL? {
        uploadFoldersByRoot[effectiveSettings.rootPath].map { URL(fileURLWithPath: $0, isDirectory: true) }
    }

    var uploadStatusText: String { uploadStatus.text(cloud: cloudName, speed: uploadSpeed) }

    /// `nil` turns the upload off (what was uploaded stays in the folder). Refused while originals are only in the folder.
    func setUploadFolder(_ url: URL?) {
        if uploadFolder != nil, url?.path != uploadFolder?.path, uploadFolderIsNeeded { return presentUploadFolderIsNeeded() }
        if let url {
            do { try checkNotConnected(url) } catch { return present(error) }
        }
        if url?.path != uploadFolder?.path {
            turnOffRemoval()
            // The first pass to a newly chosen folder is a full check.
            if let url { try? library?.index.setLastFullCheck(nil, ofFolder: CloudUploader.recordedPath(of: url)) }
        }
        uploadFoldersByRoot[effectiveSettings.rootPath] = url?.path
        if let data = try? JSONEncoder().encode(uploadFoldersByRoot) {
            preferences.set(String(decoding: data, as: UTF8.self), forKey: Self.uploadFoldersKey)
        }
        cancelUpload()
        uploadStatus = .off
        refreshCloudBadges()
        scheduleUpload()
    }

    /// For all libraries; a running pass follows it too.
    func setUploadSpeed(_ speed: Int) {
        uploadSpeed = speed
        preferences.set(String(speed), forKey: Self.uploadSpeedKey)
    }

    func loadUploadSpeed() {
        if let saved = preferences.string(forKey: Self.uploadSpeedKey).flatMap(Int.init), Self.uploadSpeeds.contains(saved) {
            uploadSpeed = saved
        }
    }

    /// For all libraries; the next pass follows it.
    func setFullCheckDays(_ days: Int) {
        fullCheckDays = days
        preferences.set(String(days), forKey: Self.fullCheckDaysKey)
    }

    func loadFullCheckDays() {
        if let saved = preferences.string(forKey: Self.fullCheckDaysKey).flatMap(Int.init), Self.fullCheckChoices.contains(saved) {
            fullCheckDays = saved
        }
    }

    /// Check Now: the next pass, which starts now or after the running one, is a full check.
    func checkWholeBackupNow() {
        guard let folder = uploadFolder, let library else { return }
        try? library.index.setLastFullCheck(nil, ofFolder: CloudUploader.recordedPath(of: folder))
        cloudActivity.info(.retry, "Check Now")
        scheduleUpload()
    }

    func loadUploadFolders() {
        uploadFoldersByRoot = preferences.string(forKey: Self.uploadFoldersKey)
            .flatMap { try? JSONDecoder().decode([String: String].self, from: Data($0.utf8)) } ?? [:]
    }

    /// Starts a pass, or queues one more after the running pass. Not during the library's initial scan: a pass
    /// follows it.
    func scheduleUpload() {
        guard let folder = uploadFolder, let library, !isScanning else { return }
        if uploadTask != nil {
            uploadPending = true
            return
        }
        var limits = uploadLimits
        limits.fullCheckInterval = Double(fullCheckDays) * 86_400
        let uploader = CloudUploader(
            index: library.index, root: library.location.rootURL, destination: folder, provider: uploadProvider,
            limits: limits, speed: uploadSpeedLimit, covering: Set(coveringFolders), activity: cloudActivity)
        uploadNoticesPosted = []
        uploadRetry?.cancel()
        uploadRetry = nil
        uploadRetryWait = nil
        uploadStatus = .running(CloudUploadProgress(done: 0, total: 0))
        uploadAwake.isWanted = true
        if uploadLastProgress == nil { uploadLastProgress = Date() }
        let previous = cancelledUpload
        uploadTask = Task { [weak self] in
            await previous?.value  // it may still be finishing a file
            try? await Task.sleep(for: .seconds(2))  // a burst of changes makes one pass
            guard !Task.isCancelled else { return }
            // Not detached: cancelling this task (upload turned off, library replaced) stops the pass.
            let report: Result<CloudUploadReport, any Error>
            do {
                report = .success(try await uploader.run { progress in
                    Task { @MainActor in
                        guard let self, self.library === library, case .running = self.uploadStatus else { return }
                        self.uploadStatus = .running(progress)
                        if let date = progress.lastProgress { self.uploadLastProgress = date }
                        if progress.stuck > 0, !self.appIsActive() {
                            self.postUploadNotice(
                                .stuck, "\(self.cloudName) can't upload \(CloudActivity.count(progress.stuck, "file")). "
                                    + "Loupe is sending \(progress.stuck == 1 ? "it" : "them") again.", opens: .cloudActivity)
                        }
                        if Date().timeIntervalSince(self.lastBadgeRefresh) > 30 { self.refreshCloudBadges() }
                    }
                })
            } catch { report = .failure(error) }
            guard let self, self.library === library, !Task.isCancelled else { return }
            if case .success(let report) = report, report.paused == nil, removesOriginals {
                uploadStatus = .finished(report, at: Date())
                await freeSpace(in: library, uploadFolder: folder)
                guard self.library === library, !Task.isCancelled else { return }
            }
            uploadTask = nil
            var retries = false, staysAwake = false
            switch report {
            case .success(let report):
                uploadStatus = .finished(report, at: Date())
                if let note = report.evictionNote { log(note) }
                if report.givenUp > 0 {
                    postUploadNotice(
                        .givenUp, "\(cloudName) couldn't upload \(CloudActivity.count(report.givenUp, "file")), even sent "
                            + "again. See Unable to Upload.", opens: .unableToUpload)
                }
                retries = report.paused != nil
                staysAwake = report.paused == .noConfirmation  // low disk space doesn't fix itself
            case .failure(let error) where error is CancellationError: uploadStatus = .off
            case .failure(let error as CloudUploadError) where error.isFolderUnavailable:
                uploadStatus = .unavailable(
                    error.localizedDescription + " Loupe tries again in 15 minutes, or choose Try Now.")
                retries = true
                staysAwake = true
            case .failure(let error): uploadStatus = .unavailable(error.localizedDescription)
            }
            if retries {
                retryUpload(stayingAwake: staysAwake)
            } else {
                uploadAwake.isWanted = false
                uploadLastProgress = nil
            }
            refreshSidebar()  // Unable to Upload comes and goes with failures
            refreshCloudBadges()
            if !retries { downloadWantedOriginals(retrying: true) }  // the cloud is there
            if uploadPending {
                uploadPending = false
                scheduleUpload()
            }
        }
    }

    /// So a long backup goes on overnight. Any pass that starts earlier takes its place. If the Mac sleeps, the retry
    /// runs when it wakes. `delay` is `uploadRetryDelay` unless the connection has just come back.
    private func retryUpload(stayingAwake: Bool, after delay: Duration? = nil) {
        let delay = delay ?? uploadRetryDelay
        uploadRetry?.cancel()
        uploadRetryWait = DateInterval(start: Date(), duration: delay / .seconds(1))
        if let wait = uploadRetryWait {
            let seconds = Int(wait.duration.rounded())
            cloudActivity.info(
                .retry, "Next try at \(wait.end.formatted(date: .omitted, time: .standard)) "
                    + "(in \(seconds < 60 ? "\(seconds) s" : "\(seconds / 60) min"))")
        }
        let stuck = Duration.seconds(Date().timeIntervalSince(uploadLastProgress ?? Date()))
        let awake = stayingAwake ? min(max(uploadAwakeLimit - stuck, .zero), delay) : .zero
        uploadAwake.isWanted = awake > .zero
        uploadRetry = Task { [weak self] in
            try? await Task.sleep(for: awake)
            guard !Task.isCancelled else { return }
            if awake < delay {
                self?.uploadAwake.isWanted = false
                try? await Task.sleep(for: delay - awake)
            }
            guard !Task.isCancelled else { return }
            self?.uploadRetryWait = nil  // even if the pass can't start yet
            self?.scheduleUpload()
        }
    }

    /// Starts following the connection. A retry that waits because the cloud isn't confirming or the folder isn't
    /// there runs a few seconds after the connection comes back; going offline starts nothing.
    func watchNetwork() {
        network.observe { [weak self] isOnline in
            guard let self else { return }
            let isBack = isOffline && isOnline
            if isBack { cloudActivity.success(.network, "Back online") }
            if !isOnline, !isOffline { cloudActivity.warning(.network, "Offline") }
            isOffline = !isOnline
            guard isBack, uploadRetry != nil, waitsForTheCloud else { return }
            retryUpload(stayingAwake: true, after: uploadReconnectDelay)
        }
    }

    /// Retry Upload: a pass, in which files given up on after being sent again get their tries again.
    func retryFailedUploads() {
        try? library?.index.retryGivenUpUploads()
        scheduleUpload()
    }

    /// Try Now and Upload Now: a pass at once, which Cloud Activity notes.
    func tryUploadNow() {
        cloudActivity.info(.retry, uploadRetryWait == nil ? "Upload Now" : "Try Now")
        scheduleUpload()
    }

    /// Paused for something the connection may fix; low disk space isn't.
    private var waitsForTheCloud: Bool {
        switch uploadStatus {
        case .finished(let report, _): report.paused == .noConfirmation
        case .unavailable: true
        default: false
        }
    }

    /// Not `Library.didChange`, which would start the next pass.
    private func refreshCloudBadges() {
        lastBadgeRefresh = Date()
        refreshSidebar()  // Backed Up and Not Backed Up
        NotificationCenter.default.post(name: Library.cloudStateDidChange, object: library)
    }

    func cancelUpload() {
        uploadAwake.isWanted = false
        uploadLastProgress = nil
        uploadRetry?.cancel()
        uploadRetry = nil
        uploadRetryWait = nil
        if let uploadTask {
            uploadTask.cancel()
            cancelledUpload = uploadTask
        }
        uploadTask = nil
        uploadPending = false
    }
}
