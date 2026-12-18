import Foundation
import LoupeCore
import LoupeTestSupport
import Testing
@testable import LoupeImport
@testable import LoupeIndex

/// Importing next to photos whose originals are only in the cloud.
@Suite struct CloudOnlyImportTests {
    private func record(_ path: String, _ data: Data) throws -> CloudOriginal {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try data.write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        return CloudOriginal(
            id: UUID().uuidString, cloudFolder: "/cloud", preview: "p.heic", metadata: .init(PhotoMetadata()),
            files: [.init(
                path: path, kind: .raw, size: Int64(data.count), modified: 1, created: 1, sha256: try FileHash.sha256(of: file),
                cloudPath: path, cloudSize: Int64(data.count), cloudModified: 1, isOurs: true)])
    }

    @Test func anOriginalInTheCloudIsOnTheMacAndItsNameIsTaken() async throws {
        let library = try IndexedLibrary()
        let old = Data("the same raw file".utf8)
        try library.index.setCloudEntries([try record("Trip/IMG_1.CR2", old)], replacing: nil)
        let volumes = try FakeVolumes()
        let card = try volumes.addCard()
        try volumes.addFile("EOS_DIGITAL/DCIM/100CANON/IMG_7.CR2", bytes: old)
        try volumes.addFile("EOS_DIGITAL/DCIM/100CANON/IMG_8.CR2", bytes: Data("another raw file!".utf8))  // the same size
        let groups = try CardListing.groups(on: card, editMarkers: markers)
        let report = try await DuplicateFinder(index: library.index, root: library.root, photosLibrary: nil).present(groups)
        #expect(report.presentFiles.map(\.lastPathComponent) == ["IMG_7.CR2"])

        try FileManager.default.createDirectory(at: library.lib.url("Trip"), withIntermediateDirectories: true)
        #expect(try library.index.cloudOnlyNames(inFolder: "Trip") == ["IMG_1.CR2"])
        #expect(try FileOperations.freeStemSuffix(
            for: ["IMG_1.JPG"], stem: "IMG_1", in: library.lib.url("Trip"), editMarkers: markers,
            reserved: ["IMG_1.CR2"]) == 1)
    }
}
