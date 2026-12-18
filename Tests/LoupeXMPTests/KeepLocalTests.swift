import Foundation
import Testing
import LoupeCore
import LoupeTestSupport
@testable import LoupeXMP

@Suite struct KeepLocalTests {
    private func reread(_ doc: XMPDocument) throws -> XMPDocument { try XMPDocument(data: doc.serialized()) }

    @Test func theMarkIsWrittenReadAndRemoved() throws {
        var doc = XMPDocument.empty()
        doc.apply([.setRating(3), .setKeepLocal(true)])
        let text = String(decoding: doc.serialized(), as: UTF8.self)
        #expect(text.contains("<loupe:keepLocal>True</loupe:keepLocal>"))
        #expect(try reread(doc).metadata.keepsLocal)
        let once = doc.serialized()
        doc.apply([.setKeepLocal(true)])
        #expect(doc.serialized() == once)
        doc.apply([.setKeepLocal(false)])
        #expect(try !reread(doc).metadata.keepsLocal && reread(doc).metadata.rating == 3)
        #expect(!String(decoding: doc.serialized(), as: UTF8.self).contains("keepLocal"))
    }

    @Test func onlyAClearNoIsANo() throws {
        func keeps(_ value: String) throws -> Bool {
            try XMPDocument(data: Data("""
                <x:xmpmeta xmlns:x="adobe:ns:meta/"><rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">\
                <rdf:Description xmlns:l="loupe:ns/1.0/" l:keepLocal="\(value)"/></rdf:RDF></x:xmpmeta>
                """.utf8)).metadata.keepsLocal
        }
        #expect(try keeps("True") && keeps("1") && keeps("perhaps") && !keeps("False") && !keeps("0"))
    }

    @Test func aWriterThatDropsTheMarkIsCorrected() {
        let pending = StaleRevertGuard.pending(for: [.setKeepLocal(true)], before: PhotoMetadata())
        #expect(StaleRevertGuard.evaluate(pending, current: PhotoMetadata()).corrections == [.setKeepLocal(true)])
        #expect(StaleRevertGuard.evaluate(pending, current: PhotoMetadata(keepsLocal: true)).resolved == pending)
    }

    @Test func aFileOnlyInTheCloudIsDescribedByItsRecord() throws {
        let lib = try TestLibrary()
        let jpg = lib.url("IMG_1.jpg")  // never created
        let group = PhotoGroup(
            folder: lib.root, stem: "IMG_1", stemKey: "img_1",
            versions: [GroupedVersion(file: MediaFile(url: jpg, size: 1, modified: .now, created: .now), kind: .jpeg)],
            sidecar: nil, legacySidecars: [],
            absent: AbsentFiles(urls: [jpg], metadata: PhotoMetadata(rating: 4, tags: ["Sea"]), baseOrientation: 6))
        #expect(try SidecarIO.read(group).tags == ["Sea"])
        #expect(group.allFiles.isEmpty)
        // A first sidecar keeps what the file said, and turns from the file's own orientation (6, clockwise: 3).
        let written = try SidecarIO.write([.setFavorite(true), .rotate(clockwise: true)], to: group)
        #expect(written.rating == 4 && written.tags == ["Sea"] && written.isFavorite && written.orientation == 3)
        #expect(SidecarIO.rotation(of: group, override: 3)?.exif == 6)
    }
}
