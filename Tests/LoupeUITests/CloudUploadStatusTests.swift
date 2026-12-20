import Foundation
import LoupeIndex
import Testing
@testable import LoupeUI

/// What Settings ▸ Cloud says about the upload.
@Suite struct CloudUploadStatusTests {
    @Test func runningSaysWhatItWaitsFor() {
        func text(_ waiting: Bool) -> String {
            CloudUploadStatus.running(CloudUploadProgress(done: 12, total: 300, isWaiting: waiting)).text(cloud: "Nextcloud")
        }
        #expect(text(false) == "Backing up… 12 of 300 files")
        #expect(text(true) == "Backing up… 12 of 300 files · waiting for Nextcloud to confirm")
    }

    @Test func stuckFilesAreSaid() {
        var progress = CloudUploadProgress(done: 300, total: 300, isWaiting: true)
        progress.stuck = 3
        let status = CloudUploadStatus.running(progress)
        #expect(status.text(cloud: "Nextcloud") == "Backing up… 300 of 300 files · Nextcloud can't upload 3 files; Loupe is sending them again")
        #expect(status.summary(cloud: "Nextcloud")?.text == "Nextcloud can't upload 3 files · sending again")
        #expect(status.summary(cloud: "Nextcloud")?.symbol == CloudUploadSummary.warning)
        progress.stuck = 0
        #expect(CloudUploadStatus.running(progress).summary(cloud: "Nextcloud")?.text == "Waiting for Nextcloud…")
    }

    @Test func runningSaysTheSpeedLimit() {
        func text(_ waiting: Bool, _ speed: Int) -> String {
            CloudUploadStatus.running(CloudUploadProgress(done: 12, total: 300, isWaiting: waiting))
                .text(cloud: "Nextcloud", speed: speed)
        }
        #expect(text(false, 5) == "Backing up… 12 of 300 files · limited to 5 MB/s")
        #expect(text(false, 0) == "Backing up… 12 of 300 files")
        #expect(text(true, 5).hasSuffix("· waiting for Nextcloud to confirm"))
    }

    @Test func aRefusedEvictionIsOnlyLogged() {
        var report = CloudUploadReport()
        #expect(report.evictionNote == nil)
        report.evictionRefusal = "NSCocoaErrorDomain 512"
        report.notEvicted = 5
        #expect(report.evictionNote?.contains("NSCocoaErrorDomain 512") == true && report.evictionNote?.hasSuffix(": 5") == true)
        #expect(CloudUploadStatus.finished(report, at: Date()).text(cloud: "Nextcloud").hasPrefix("Up to date"))
    }

    @Test func aPauseGivesItsReason() {
        var report = CloudUploadReport()
        func text() -> String { CloudUploadStatus.finished(report, at: Date()).text(cloud: "Nextcloud") }
        #expect(text().hasPrefix("Up to date"))
        report.paused = .lowDiskSpace
        #expect(text().hasPrefix("Paused: low disk space"))
        #expect(text().contains("Loupe tries again in 15 minutes, or choose Try Now"))
        report.paused = .noConfirmation
        #expect(text().hasPrefix("Paused: Nextcloud isn't confirming uploads"))
        #expect(text().contains("Loupe tries again in 15 minutes, or choose Try Now"))
        report.failed = 2
        #expect(text().contains("2 files couldn't be uploaded"))
    }
}
