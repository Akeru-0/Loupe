import Foundation
import ImageIO
import Testing
import LoupeCore
import LoupeTestSupport
@testable import LoupeFeatures

@Suite struct CloudFolderSenderTests {
    typealias File = (url: URL, kind: VersionKind, rotation: Int?)
    let dir: URL, library: URL, cloud: URL, out: URL
    let fm = FileManager.default

    init() throws {
        dir = fm.temporaryDirectory.appendingPathComponent("loupe-cloudsend-\(UUID().uuidString)")
        library = dir.appendingPathComponent("library")
        cloud = dir.appendingPathComponent("cloud")
        out = dir.appendingPathComponent("out")
        for url in [library, cloud] { try fm.createDirectory(at: url, withIntermediateDirectories: true) }
    }

    private func folder(_ size: CloudFolder.Size = .original, removeLocation: Bool = true, at url: URL? = nil) -> CloudFolder {
        CloudFolder(path: (url ?? cloud).path, name: "Test Cloud", size: size, removeLocation: removeLocation)
    }
    @discardableResult
    private func send(_ files: [File], to folder: CloudFolder) async throws -> CloudSendReport {
        var report = try await CloudFolderSender(exporters: [OriginalExporter(), JPEGExporter.highQuality, JPEGExporter.small], outputDirectory: out)
            .send(files, to: folder, libraryRoot: library)
        #expect(report.files.count == report.copied + report.skipped)
        report.files = []  // `theReportSaysWhereTheFilesAre`
        return report
    }
    private func file(_ path: String, _ text: String, kind: VersionKind = .raw) throws -> File {
        let url = library.appendingPathComponent(path)
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
        return (url, kind, nil)
    }
    private func jpeg(_ path: String, width: Int = 400) throws -> File {
        let url = library.appendingPathComponent(path)
        try TestImages.makeJPEG(at: url, width: width, height: 300, gps: true)
        return (url, .jpeg, nil)
    }
    /// What is in the cloud folder, hidden files too.
    private func sent() throws -> [String] { try fm.contentsOfDirectory(atPath: cloud.path).sorted() }
    private func text(_ name: String) throws -> String { try String(contentsOf: cloud.appendingPathComponent(name), encoding: .utf8) }
    private func hasGPS(_ name: String) throws -> Bool {
        let source = try #require(CGImageSourceCreateWithURL(cloud.appendingPathComponent(name) as CFURL, nil))
        let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        return props?[kCGImagePropertyGPSDictionary] != nil
    }

    @Test func copiesTheFileAndLeavesNothingElseBehind() async throws {
        let raw = try file("IMG_1.cr2", "raw bytes")
        let report = try await send([raw], to: folder())
        #expect(report == CloudSendReport(copied: 1))
        #expect(try sent() == ["IMG_1.cr2"])
        #expect(try text("IMG_1.cr2") == "raw bytes")
        #expect(try String(contentsOf: raw.url, encoding: .utf8) == "raw bytes")
        #expect(try fm.contentsOfDirectory(atPath: out.path).isEmpty)
    }

    @Test func sameNameFromTwoAlbumsBothArrive() async throws {
        let files = [try file("A/IMG_1.cr2", "one"), try file("B/IMG_1.cr2", "two"), try file("C/IMG_1.cr2", "three")]
        #expect(try await send(files, to: folder()) == CloudSendReport(copied: 3))
        #expect(try text("IMG_1.cr2") == "one")
        #expect(try text("IMG_1 (2).cr2") == "two")
        #expect(try text("IMG_1 (3).cr2") == "three")
        // Again: each is found under the name it got.
        #expect(try await send(files, to: folder()) == CloudSendReport(skipped: 3))
        #expect(try sent().count == 3)
    }

    @Test(arguments: CloudFolder.Size.allCases, [true, false])
    func sendingAgainMakesNoSecondCopies(size: CloudFolder.Size, removeLocation: Bool) async throws {
        var turned = try jpeg("b.jpg", width: 500)
        turned.rotation = 6
        let files = [try jpeg("a.jpg"), turned]
        let folder = folder(size, removeLocation: removeLocation)
        #expect(try await send(files, to: folder) == CloudSendReport(copied: 2))
        #expect(try await send(files, to: folder) == CloudSendReport(skipped: 2))
        #expect(try sent() == ["a.jpg", "b.jpg"])
    }

    @Test(arguments: [CloudFolder.Size.hq, .small])
    func aVideoGoesAsItsOriginal(size: CloudFolder.Size) async throws {
        let files = [try file("clip.mov", "movie", kind: .video), try jpeg("a.jpg")]
        #expect(try await send(files, to: folder(size)) == CloudSendReport(copied: 2))
        #expect(try text("clip.mov") == "movie")
    }

    @Test func theReportSaysWhereTheFilesAre() async throws {
        let sender = CloudFolderSender(exporters: [OriginalExporter()], outputDirectory: out)
        let files = [try file("A/IMG_1.cr2", "one"), try file("B/IMG_1.cr2", "two")]
        for _ in 0..<2 {  // copied, then already there
            let report = try await sender.send(files, to: folder(), libraryRoot: library)
            #expect(report.files.map(\.path) == ["IMG_1.cr2", "IMG_1 (2).cr2"].map { cloud.appendingPathComponent($0).path })
        }
    }

    @Test func aMissingFolderIsNamedAndNotCreated() async throws {
        let missing = dir.appendingPathComponent("gone/Photos")
        let error = await #expect(throws: CloudFolderError.self) {
            try await send([try file("IMG_1.cr2", "raw")], to: folder(at: missing))
        }
        #expect(error?.localizedDescription.contains("Test Cloud") == true)
        #expect(!fm.fileExists(atPath: missing.deletingLastPathComponent().path))
    }

    @Test func aClashKeepsWhatIsThere() async throws {
        let there = cloud.appendingPathComponent("IMG_1.jpg")
        try Data("someone else's".utf8).write(to: there)
        #expect(try await send([try jpeg("IMG_1.jpg")], to: folder()) == CloudSendReport(copied: 1))
        #expect(try sent() == ["IMG_1 (2).jpg", "IMG_1.jpg"])
        #expect(try text("IMG_1.jpg") == "someone else's")
    }

    /// A name that looks free but isn't (a dangling link here; a file synced in meanwhile): the move refuses it.
    @Test func aNameTakenAtTheLastMomentIsNotReplaced() async throws {
        let link = cloud.appendingPathComponent("IMG_1.cr2")
        try fm.createSymbolicLink(atPath: link.path, withDestinationPath: "/nonexistent/x")
        #expect(try await send([try file("IMG_1.cr2", "raw")], to: folder()) == CloudSendReport(copied: 1))
        #expect(try sent() == ["IMG_1 (2).cr2", "IMG_1.cr2"])
        #expect(try fm.destinationOfSymbolicLink(atPath: link.path) == "/nonexistent/x")
    }

    /// A file locked in Finder: its copies are locked too, so they could be neither renamed nor removed.
    @Test func aLockedPhotoIsCopiedAndLeavesNoTempFile() async throws {
        let raw = try file("IMG_1.cr2", "raw")
        try fm.setAttributes([.immutable: true], ofItemAtPath: raw.url.path)
        defer { try? fm.setAttributes([.immutable: false], ofItemAtPath: raw.url.path) }
        #expect(try await send([raw], to: folder()) == CloudSendReport(copied: 1))
        #expect(try sent() == ["IMG_1.cr2"])
        #expect(try fm.contentsOfDirectory(atPath: out.path).isEmpty)
        #expect(try fm.attributesOfItem(atPath: raw.url.path)[.immutable] as? Bool == true)
    }

    @Test func oneUnreadableFileDoesNotStopTheRest() async throws {
        let junk = try file("junk.jpg", "not an image", kind: .jpeg)
        let report = try await send([try jpeg("a.jpg"), junk, try jpeg("b.jpg")], to: folder())
        #expect(report.copied == 2 && report.skipped == 0 && report.failed == 1)
        #expect(report.firstFailure?.contains("junk.jpg") == true)
        #expect(try sent() == ["a.jpg", "b.jpg"])
    }

    @Test func foldersOverlappingTheLibraryAreRefused() async throws {
        let inside = library.appendingPathComponent("Cloud")
        try fm.createDirectory(at: inside, withIntermediateDirectories: true)
        let link = dir.appendingPathComponent("link")
        try fm.createSymbolicLink(at: link, withDestinationURL: inside)
        let raw = try file("IMG_1.cr2", "raw")
        for url in [inside, library, dir, link] {
            let error = await #expect(throws: CloudFolderError.self) { try await send([raw], to: folder(at: url)) }
            guard case .overlapsLibrary = error else { Issue.record("\(url.path): \(String(describing: error))"); continue }
        }
        #expect(try fm.contentsOfDirectory(atPath: inside.path).isEmpty)
        // A neighbour whose name only starts like the library's is fine.
        let neighbour = dir.appendingPathComponent("library 2")
        try fm.createDirectory(at: neighbour, withIntermediateDirectories: true)
        try CloudFolderSender.checkOverlap(neighbour, libraryRoot: library)
    }

    @Test func theLocationSettingIsTheFolders() async throws {
        try await send([try jpeg("a.jpg")], to: folder(removeLocation: true))
        #expect(try !hasGPS("a.jpg"))
        try await send([try jpeg("b.jpg")], to: folder(removeLocation: false))
        #expect(try hasGPS("b.jpg"))
    }
}
