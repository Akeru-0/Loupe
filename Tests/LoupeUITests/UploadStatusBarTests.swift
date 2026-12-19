import Foundation
import LoupeCore
import LoupeFeatures
import LoupeIndex
import Observation
import SwiftUI
import Synchronization
import Testing
@testable import LoupeUI

private struct NoPreferences: PreferenceStore {
    func string(forKey key: String) -> String? { nil }
    func bool(forKey key: String) -> Bool? { nil }
    func set(_ value: String?, forKey key: String) {}
    func set(_ value: Bool, forKey key: String) {}
}

/// The cloud upload's line at the bottom of the sidebar.
@MainActor @Suite struct UploadStatusBarTests {
    private func summary(_ status: CloudUploadStatus) -> CloudUploadSummary? { status.summary(cloud: "Nextcloud") }
    private func finished(_ change: (inout CloudUploadReport) -> Void) -> CloudUploadSummary? {
        var report = CloudUploadReport()
        change(&report)
        return summary(.finished(report, at: Date()))
    }
    private func makeModel(uploadsTo folder: String? = "/upload") -> AppModel {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("loupe-statusbar-\(UUID().uuidString)")
        let model = AppModel(preferences: NoPreferences(), rootOverride: "/lib", supportDirectory: dir, cacheDirectory: dir)
        model.uploadFoldersByRoot = folder.map { ["/lib": $0] } ?? ["/another": "/upload"]
        return model
    }

    @Test func running() {
        #expect(summary(.off) == nil)
        #expect(summary(.running(CloudUploadProgress(done: 0, total: 0)))
            == CloudUploadSummary(text: "Checking what to upload…", bar: .indeterminate))
        #expect(summary(.running(CloudUploadProgress(done: 1204, total: 4816)))
            == CloudUploadSummary(text: "Backing up \(1204.formatted()) of \(4816.formatted())", bar: .fraction(0.25)))
        #expect(summary(.running(CloudUploadProgress(done: 1204, total: 4816, isWaiting: true)))
            == CloudUploadSummary(text: "Waiting for Nextcloud…", bar: .fraction(0.25)))
        #expect(summary(.running(CloudUploadProgress(done: 5, total: 4)))?.bar == .fraction(1))
    }

    @Test func finished() {
        #expect(finished { $0.uploaded = 3 } == CloudUploadSummary(text: "Backed up", symbol: "checkmark.circle"))
        #expect(finished { $0.failed = 1 }
            == CloudUploadSummary(text: "1 file not uploaded", symbol: CloudUploadSummary.warning, hasFailures: true))
        #expect(finished { $0.failed = 1200 }?.text == "\(1200.formatted()) files not uploaded")
    }

    @Test func pausedAndUnavailable() {
        #expect(finished { $0.paused = .lowDiskSpace }
            == CloudUploadSummary(text: "Paused: low disk space", symbol: CloudUploadSummary.warning))
        #expect(finished { $0.paused = .noConfirmation }
            == CloudUploadSummary(text: "Nextcloud isn't confirming", symbol: CloudUploadSummary.warning))
        // The pause is what to act on; the click still goes to the failed files.
        #expect(finished { ($0.paused, $0.failed) = (.lowDiskSpace, 2) }
            == CloudUploadSummary(text: "Paused: low disk space", symbol: CloudUploadSummary.warning, hasFailures: true))
        #expect(summary(.unavailable("The folder isn't there. Loupe tries again in 15 minutes."))
            == CloudUploadSummary(text: "Can't use upload folder", symbol: CloudUploadSummary.warning))
    }

    /// While a retry waits, the line says when it comes, and "Offline" when the Mac has no connection.
    @Test func waitingForTheNextTry() {
        let wait = DateInterval(start: Date(), duration: 15 * 60)
        let at = wait.end.formatted(date: .omitted, time: .shortened)
        var report = CloudUploadReport()
        report.paused = .noConfirmation
        let paused = CloudUploadStatus.finished(report, at: Date())
        #expect(paused.summary(cloud: "Nextcloud", retry: wait)
            == CloudUploadSummary(text: "Nextcloud isn't confirming · trying again at \(at)", retry: wait))
        #expect(paused.summary(cloud: "Nextcloud", retry: wait, isOffline: true)
            == CloudUploadSummary(text: "Offline · trying again at \(at)", retry: wait))
        let missing = CloudUploadStatus.unavailable("The folder isn't there.")
        #expect(missing.summary(cloud: "Nextcloud", retry: wait)
            == CloudUploadSummary(text: "Can't use upload folder · trying again at \(at)", retry: wait))
        #expect(missing.summary(cloud: "Nextcloud", retry: wait, isOffline: true)?.text == "Offline · trying again at \(at)")
        // Low disk space isn't the connection's fault; a folder that won't do isn't tried again.
        report.paused = .lowDiskSpace
        report.failed = 2
        #expect(CloudUploadStatus.finished(report, at: Date()).summary(cloud: "Nextcloud", retry: wait, isOffline: true)
            == CloudUploadSummary(text: "Paused: low disk space · trying again at \(at)", hasFailures: true, retry: wait))
        #expect(missing.summary(cloud: "Nextcloud", isOffline: true)
            == CloudUploadSummary(text: "Can't use upload folder", symbol: CloudUploadSummary.warning))
    }

    @Test func theModelsLineFollowsTheRetryAndTheConnection() {
        let model = makeModel()
        model.uploadStatus = .unavailable("The folder isn't there.")
        let wait = DateInterval(start: Date(), duration: 60)
        model.uploadRetryWait = wait
        model.isOffline = true
        #expect(model.uploadSummary?.retry == wait && model.uploadSummary?.text.hasPrefix("Offline · ") == true)
    }

    @Test func onlyWithAnUploadFolderForThisLibrary() {
        let running = CloudUploadStatus.running(CloudUploadProgress(done: 1, total: 2))
        let model = makeModel()
        #expect(model.uploadSummary == nil)  // nothing to say before the first pass
        model.uploadStatus = running
        #expect(model.uploadSummary?.bar == .fraction(0.5))
        let other = makeModel(uploadsTo: nil)
        other.uploadStatus = running
        #expect(other.uploadSummary == nil)
    }

    @Test func aClickOpensSettingsAtCloud() {
        let model = makeModel()
        let requests = model.settingsRequests
        model.uploadStatus = .running(CloudUploadProgress(done: 1, total: 2))
        model.showUploadDetails()
        #expect(model.settingsTab == .cloud && model.settingsRequests == requests + 1 && model.selectedItemID == "library")
        // Failed files, but Unable to Upload isn't in the sidebar (yet).
        var report = CloudUploadReport()
        report.failed = 1
        model.uploadStatus = .finished(report, at: Date())
        model.showUploadDetails()
        #expect(model.settingsRequests == requests + 2 && model.selectedItemID == "library")
    }

    /// Progress comes with every file: only the status line may follow it, not the list.
    @Test func progressDoesntRedrawTheSidebar() {
        let model = makeModel()
        model.uploadStatus = .running(CloudUploadProgress(done: 1, total: 9))
        var done = 1
        func redraws(_ body: () -> Void) -> Bool {
            let changed = Mutex(false)
            withObservationTracking(body) { changed.withLock { $0 = true } }
            done += 1
            model.uploadStatus = .running(CloudUploadProgress(done: done, total: 9))
            return changed.withLock { $0 }
        }
        #expect(!redraws { _ = SidebarView(model: model).body })
        #expect(redraws { _ = UploadStatusBar(model: model).body })
    }
}
