import Foundation
import Testing
import LoupeCore
import LoupeTestSupport
@testable import LoupeIndex

/// Cloud Activity: one line per thing the cloud work does, with paths relative to the library or the upload folder.
@Suite struct CloudActivityTests {
    private func expectNoFullPaths(_ e: RemovalEnv, sourceLocation: SourceLocation = #_sourceLocation) {
        let lines = e.activity.lines
        #expect(lines.allSatisfy { !$0.contains(e.lib.root.path) && !$0.contains(e.cloud.root.path) }, sourceLocation: sourceLocation)
    }

    @Test func aPassSaysWhatItCopiedAndWhatTheCloudConfirmed() async throws {
        let e = try await RemovalEnv()
        try e.lib.addJPEG("Trip/IMG_1.jpg")
        try await e.backUp()
        let a = e.activity
        #expect(a.contains(.upload, .info, "Pass started: 1 file in the library, 0 uploaded before"))
        #expect(a.contains(.upload, .info, "Copied Trip/IMG_1.jpg ("))
        #expect(a.contains(.confirm, .info, "Waiting for the cloud to confirm 1 file"))
        #expect(a.contains(.confirm, .success, "Confirmed Trip/IMG_1.jpg, now online-only"))
        #expect(a.contains(.upload, .success, "Pass finished: 1 copied, 1 confirmed, 0 moved, 0 failed"))
        // The start comes first, the end last.
        #expect(a.events.first?.message.hasPrefix("Pass started") == true && a.events.last?.message.hasPrefix("Pass finished") == true)
        expectNoFullPaths(e)

        a.clear()
        try await e.backUp()  // nothing new
        #expect(a.lines == ["UPLOAD Pass started: 1 file in the library, 1 uploaded before",
                            "UPLOAD Pass finished: 0 copied, 0 confirmed, 0 moved, 0 failed"])
    }

    @Test func aPauseAndAFailureAreWarningsAndErrors() async throws {
        let e = try await RemovalEnv()
        try e.lib.addJPEG("Trip/IMG_1.jpg")
        try e.lib.addJPEG("Trip/IMG_2.jpg")
        _ = await e.library.initialSync()
        let unreadable = e.lib.url("Trip/IMG_2.jpg").path
        chmod(unreadable, 0)
        defer { chmod(unreadable, 0o644) }
        e.provider.notUploaded = ["*"]
        try await e.backUp()
        let a = e.activity
        #expect(a.contains(.upload, .error, "Couldn't upload Trip/IMG_2.jpg: "))
        #expect(a.contains(.upload, .warning, "Paused: the cloud hasn't confirmed anything"))
        #expect(a.contains(.upload, .warning, "Pass paused: 1 copied, 0 confirmed, 0 moved, 1 failed"))
        expectNoFullPaths(e)
    }

    @Test func anUnusableFolderEndsThePassWithAnError() async throws {
        let e = try await RemovalEnv()
        try e.lib.addJPEG("IMG_1.jpg")
        _ = await e.library.initialSync()
        let missing = e.cloud.root.appendingPathComponent("gone")
        await #expect(throws: CloudUploadError.self) {
            try await CloudUploader(
                index: e.index, root: e.lib.root, destination: missing, provider: e.provider, activity: e.activity.activity
            ).run()
        }
        #expect(e.activity.lines == ["UPLOAD Pass ended: the upload folder isn't available"])
        #expect(e.activity.events.first?.level == .error)
    }

    @Test func removingDeletingPuttingBackAndDownloading() async throws {
        let e = try await RemovalEnv()
        try e.lib.addJPEG("Trip/IMG_1.jpg")
        try await e.backUp()
        let a = e.activity
        a.clear()
        #expect(await e.remove().photos == 1)
        #expect(a.contains(.remove, .info, "Run started"))
        #expect(a.contains(.remove, .info, "Moved Trip/IMG_1.jpg to the holding folder ("))
        #expect(a.contains(.remove, .success, "Run finished: moved 1 photo ("))

        // Opening it puts it back from the holding folder.
        a.clear()
        try await e.library.downloadOriginals(of: e.id("Trip/IMG_1"), provider: e.provider)
        #expect(a.lines == ["PUT BACK Put back Trip/IMG_1.jpg"])
        #expect(a.events.first?.level == .success)

        // Removed again, and deleted after seven days.
        e.nextHour()
        e.day = 120
        #expect(await e.remove().photos == 1)
        e.uptime.pass(days: 8)
        a.clear()
        #expect(await e.remove().deletedFiles == 1)
        #expect(a.contains(.remove, .success, "Deleted Trip/IMG_1.jpg after 7 days ("))
        #expect(a.contains(.remove, .success, "Run finished: deleted 1 file ("))

        // Then it comes from the cloud; while that can't be reached, it says so.
        a.clear()
        e.provider.isOffline = true
        await #expect(throws: CloudOriginalError.unavailable) {
            try await e.library.downloadOriginals(of: e.id("Trip/IMG_1"), provider: e.provider)
        }
        #expect(a.contains(.download, .error, "Couldn't download Trip/IMG_1.jpg: "))
        e.provider.isOffline = false
        try await e.library.downloadOriginals(of: e.id("Trip/IMG_1"), provider: e.provider)
        #expect(a.contains(.download, .success, "Downloaded Trip/IMG_1.jpg ("))
        expectNoFullPaths(e)
    }

    @Test func whyNothingWasRemovedAndWhatStayed() async throws {
        let e = try await RemovalEnv()
        try e.lib.addJPEG("Trip/IMG_1.jpg")
        try e.lib.addJPEG("Trip/IMG_2.jpg")
        try await e.backUp()
        let a = e.activity
        a.clear()
        await e.remove(finished: false)
        #expect(a.lines == ["REMOVE Run started", "REMOVE Nothing removed: The last backup didn't finish."])

        a.clear()
        #expect(await e.library.apply([.setFavorite(true)], to: [try e.id("Trip/IMG_2")]).isEmpty)
        await e.remove(only: [try e.id("Trip/IMG_1"), try e.id("Trip/IMG_2")])
        #expect(a.lines.first == "REMOVE Run started for 2 chosen photos")
        #expect(a.lines.last?.hasPrefix("REMOVE Run finished: moved 1 photo") == true)
        #expect(a.lines.last?.hasSuffix("Stayed: 1 favorites") == true)
    }

    @Test func putAllBackSaysEachFile() async throws {
        let e = try await RemovalEnv()
        try e.lib.addJPEG("Trip/IMG_1.jpg")
        try e.lib.addFakeRaw("Trip/IMG_1.CR2")
        try await e.backUp()
        #expect(await e.remove().files == 2)
        e.activity.clear()
        await e.library.putAllBack()
        #expect(Set(e.activity.lines) == ["PUT BACK Put back Trip/IMG_1.jpg", "PUT BACK Put back Trip/IMG_1.CR2"])
    }

    @Test func copiesInTheCloudFollowTheLibrary() async throws {
        let e = try await RemovalEnv()
        try e.lib.addJPEG("Trip/IMG_1.jpg")
        try FileManager.default.createDirectory(at: e.lib.url("Sea"), withIntermediateDirectories: true)
        try await e.backUp()
        // A photo that is here: the backup takes its copy along.
        #expect(await e.library.move([try e.id("Trip/IMG_1")], toFolder: "Sea").isEmpty)
        e.activity.clear()
        try await e.backUp()
        #expect(e.activity.contains(.move, .info, "Moved Trip/IMG_1.jpg → Sea/IMG_1.jpg to follow the library"))
        #expect(e.activity.contains(.upload, .success, "Pass finished: 0 copied, 1 confirmed, 1 moved, 0 failed"))

        // A photo only in the cloud: the library moves its original there.
        #expect(await e.remove().photos == 1)
        e.uptime.pass(days: 8)
        #expect(await e.remove().deletedFiles == 1)
        e.activity.clear()
        #expect(await e.library.move([try e.id("Sea/IMG_1")], toFolder: "").isEmpty)
        #expect(e.activity.lines == ["MOVE Moved Sea/IMG_1.jpg → IMG_1.jpg to follow the library"])
        expectNoFullPaths(e)
    }

    @Test func theNoOpLoggerDoesntEvenMakeTheMessage() {
        var made = false
        func message() -> String {
            made = true
            return "x"
        }
        CloudActivity.none.info(.upload, message())
        #expect(!made)
    }
}
