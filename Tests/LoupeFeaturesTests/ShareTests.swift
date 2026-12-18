import CryptoKit
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers
import LoupeCore
import LoupeTestSupport
@testable import LoupeFeatures

private let devRaw = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    .appendingPathComponent("dev-library/IMG_2174.CR2").path

@Suite @MainActor struct ShareTests {
    let dir: URL
    let out: URL

    init() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("loupe-share-\(UUID().uuidString)")
        out = dir.appendingPathComponent("out")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    func props(_ url: URL) throws -> [CFString: Any] {
        let source = try #require(CGImageSourceCreateWithURL(url as CFURL, nil))
        return try #require(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])
    }
    func size(_ url: URL) throws -> (Int, Int) {
        let p = try props(url)
        return (p[kCGImagePropertyPixelWidth] as! Int, p[kCGImagePropertyPixelHeight] as! Int)
    }
    func sha(_ url: URL) throws -> String {
        SHA256.hash(data: try Data(contentsOf: url)).map { String(format: "%02x", $0) }.joined()
    }
    func jpeg(_ name: String, _ w: Int, _ h: Int, orientation: Int = 1, gps: Bool = false) throws -> URL {
        let url = dir.appendingPathComponent(name)
        try TestImages.makeJPEG(at: url, width: w, height: h, orientation: orientation,
                                exif: [kCGImagePropertyExifUserComment: "hello"], gps: gps)
        return url
    }

    @Test func smallResizesAndStripsGPS() throws {
        let src = try jpeg("a.jpg", 4000, 3000, gps: true)
        let result = try JPEGExporter.small.export(src, kind: .jpeg, rotation: nil, removeLocation: true, into: out)
        let (w, h) = try size(result)
        #expect(w == 2048 && h == 1536)
        #expect(result.lastPathComponent == "a.jpg")
        let source = try #require(CGImageSourceCreateWithURL(result as CFURL, nil))
        #expect(CGImageSourceGetType(source) as String? == UTType.jpeg.identifier)
        #expect(try props(result)[kCGImagePropertyGPSDictionary] == nil)
        let exif = try props(result)[kCGImagePropertyExifDictionary] as? [CFString: Any]
        #expect(exif?[kCGImagePropertyExifUserComment] as? String == "hello")
    }

    /// A JPEG with IPTC location text, as LightCraft writes it, and a keyword.
    func iptcLocationJPEG() throws -> URL {
        let url = dir.appendingPathComponent("iptc.jpg")
        try TestImages.makeJPEG(at: url, width: 400, height: 300, gps: true)
        let source = try #require(CGImageSourceCreateWithURL(url as CFURL, nil))
        let withIPTC = dir.appendingPathComponent("iptc-located.jpg")
        let dest = try #require(CGImageDestinationCreateWithURL(withIPTC as CFURL, UTType.jpeg.identifier as CFString, 1, nil))
        let iptc: [CFString: Any] = [
            kCGImagePropertyIPTCCity: "Reykjavikcity", kCGImagePropertyIPTCProvinceState: "Capitalregionstate",
            kCGImagePropertyIPTCCountryPrimaryLocationName: "Icelandcountry",
            kCGImagePropertyIPTCCountryPrimaryLocationCode: "XQZ", kCGImagePropertyIPTCSubLocation: "Harpasublocation",
            kCGImagePropertyIPTCKeywords: ["keptkeyword"],
        ]
        CGImageDestinationAddImageFromSource(dest, source, 0, [kCGImagePropertyIPTCDictionary: iptc] as CFDictionary)
        #expect(CGImageDestinationFinalize(dest))
        let text = String(decoding: try Data(contentsOf: withIPTC), as: UTF8.self)
        #expect(text.contains("Reykjavikcity") && text.contains("Harpasublocation"))
        return withIPTC
    }

    @Test func removeLocationDropsIPTCLocationText() throws {
        let src = try iptcLocationJPEG()
        let result = try JPEGExporter.highQuality.export(src, kind: .jpeg, rotation: nil, removeLocation: true, into: out)
        let text = String(decoding: try Data(contentsOf: result), as: UTF8.self)
        let leaked = ["Reykjavikcity", "Capitalregionstate", "Icelandcountry", "Harpasublocation"].filter(text.contains)
        #expect(leaked.isEmpty)
        let iptc = try props(result)[kCGImagePropertyIPTCDictionary] as? [CFString: Any]
        #expect(iptc?[kCGImagePropertyIPTCCountryPrimaryLocationCode] == nil)
        #expect(iptc?[kCGImagePropertyIPTCKeywords] as? [String] == ["keptkeyword"])
        #expect(try props(result)[kCGImagePropertyGPSDictionary] == nil)

        let kept = try JPEGExporter.highQuality.export(src, kind: .jpeg, rotation: nil, removeLocation: false, into: out)
        let keptIPTC = try props(kept)[kCGImagePropertyIPTCDictionary] as? [CFString: Any]
        #expect(keptIPTC?[kCGImagePropertyIPTCCity] as? String == "Reykjavikcity")
    }

    /// Already true for the lossless path (ImageIO's GPS exclusion takes the IPTC location along); kept as a guard.
    @Test func originalRemoveLocationDropsIPTCLocationText() throws {
        let src = try iptcLocationJPEG()
        let result = try OriginalExporter().export(src, kind: .jpeg, rotation: nil, removeLocation: true, into: out)
        let text = String(decoding: try Data(contentsOf: result), as: UTF8.self)
        let leaked = ["Reykjavikcity", "Capitalregionstate", "Icelandcountry", "Harpasublocation"].filter(text.contains)
        #expect(leaked.isEmpty)
        let iptc = try props(result)[kCGImagePropertyIPTCDictionary] as? [CFString: Any]
        #expect(iptc?[kCGImagePropertyIPTCCountryPrimaryLocationCode] == nil)
        #expect(try props(result)[kCGImagePropertyGPSDictionary] == nil)
    }

    @Test func keepsGPSWhenToggleOff() throws {
        let src = try jpeg("a.jpg", 400, 300, gps: true)
        let result = try JPEGExporter.highQuality.export(src, kind: .jpeg, rotation: nil, removeLocation: false, into: out)
        #expect(try props(result)[kCGImagePropertyGPSDictionary] != nil)
    }

    @Test func neverUpscales() throws {
        let src = try jpeg("a.jpg", 1000, 800)
        let result = try JPEGExporter.small.export(src, kind: .jpeg, rotation: nil, removeLocation: true, into: out)
        let (w, h) = try size(result)
        #expect(w == 1000 && h == 800)
    }

    @Test func bakesOrientation() throws {
        let src = try jpeg("a.jpg", 400, 300, orientation: 6)
        let result = try JPEGExporter.highQuality.export(src, kind: .jpeg, rotation: nil, removeLocation: true, into: out)
        let (w, h) = try size(result)
        #expect(w == 300 && h == 400)
        let o = try props(result)[kCGImagePropertyOrientation] as? Int
        #expect(o == nil || o == 1)
    }

    @Test func originalStripsGPSLosslessly() throws {
        let src = try jpeg("a.jpg", 400, 300, gps: true)
        let before = try sha(src)
        let result = try OriginalExporter().export(src, kind: .jpeg, rotation: nil, removeLocation: true, into: out)
        #expect(try props(result)[kCGImagePropertyGPSDictionary] == nil)
        let (w, h) = try size(result)
        #expect(w == 400 && h == 300)
        #expect(result.lastPathComponent == "a.jpg")
        #expect(try sha(src) == before)
        // Kept when the toggle is off.
        let kept = try OriginalExporter().export(src, kind: .jpeg, rotation: nil, removeLocation: false, into: out)
        #expect(try props(kept)[kCGImagePropertyGPSDictionary] != nil)
    }

    @Test func originalCopiesRawUnchanged() throws {
        let src = dir.appendingPathComponent("IMG_1.cr2")
        let bytes = Data((0..<1000).map { UInt8($0 % 251) })
        try bytes.write(to: src)
        let result = try OriginalExporter().export(src, kind: .raw, rotation: nil, removeLocation: true, into: out)
        #expect(try Data(contentsOf: result) == bytes)
        #expect(result.lastPathComponent == "IMG_1.cr2")
    }

    @Test func xmpGPSIsNotCarriedIntoJPEGPresets() throws {
        // A source whose GPS lives only in embedded XMP must not leak it through a preset.
        let src = dir.appendingPathComponent("x.jpg")
        try TestImages.makeJPEG(at: src, width: 100, height: 80, gps: true, embeddedXMP: (rating: 3, subjects: ["a"]))
        let result = try JPEGExporter.highQuality.export(src, kind: .jpeg, rotation: nil, removeLocation: true, into: out)
        let text = String(decoding: try Data(contentsOf: result), as: UTF8.self)
        #expect(!text.contains("GPSLatitude"))
        #expect(!text.contains("exif:GPS"))
    }

    /// JPEG whose only GPS is in an embedded XMP APP1 segment (`exif:GPSLatitude`), as other tools write it.
    func xmpGPSJPEG() throws -> URL {
        let plain = try jpeg("plain.jpg", 100, 80)
        let xmp = """
            <?xpacket begin="\u{FEFF}" id="W5M0MpCehiHzreSzNTczkc9d"?><x:xmpmeta xmlns:x="adobe:ns:meta/">\
            <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#"><rdf:Description \
            xmlns:exif="http://ns.adobe.com/exif/1.0/" exif:GPSLatitude="64,8.79N" exif:GPSLongitude="21,56.55W"/>\
            </rdf:RDF></x:xmpmeta><?xpacket end="w"?>
            """
        var segment = Data("http://ns.adobe.com/xap/1.0/\0".utf8)
        segment.append(Data(xmp.utf8))
        let length = segment.count + 2
        var data = Data(try Data(contentsOf: plain).prefix(2))  // SOI
        data.append(contentsOf: [0xFF, 0xE1, UInt8(length >> 8), UInt8(length & 0xFF)])
        data.append(segment)
        data.append(try Data(contentsOf: plain).dropFirst(2))
        let url = dir.appendingPathComponent("xmpgps.jpg")
        try data.write(to: url)
        #expect(String(decoding: data, as: UTF8.self).contains("GPSLatitude"))
        return url
    }

    @Test func xmpOnlyGPSIsStrippedEverywhere() throws {
        let src = try xmpGPSJPEG()
        for exporter in [JPEGExporter.highQuality, JPEGExporter.small] as [any ShareExporter] {
            let r = try exporter.export(src, kind: .jpeg, rotation: nil, removeLocation: true, into: out)
            #expect(!String(decoding: try Data(contentsOf: r), as: UTF8.self).contains("GPSLatitude"))
        }
        let r = try OriginalExporter().export(src, kind: .jpeg, rotation: nil, removeLocation: true, into: out)
        #expect(!String(decoding: try Data(contentsOf: r), as: UTF8.self).contains("GPSLatitude"))
    }

    @Test func menuFlagsKeptLocation() throws {
        let defaults = InMemoryPreferences()
        let action = ShareAction(exporters: [OriginalExporter(), JPEGExporter.highQuality, JPEGExporter.small],
                                 outputDirectory: out, defaults: defaults)
        func selection(_ kind: VersionKind, _ path: String) -> ActionSelection {
            let photo = PhotoRecord(id: 1, locationId: "l", folderPath: "", stem: "p", stemKey: "p", addedDate: Date())
            let v = VersionRecord(photoId: 1, path: path, kind: kind, size: 1, modified: Date(), isDisplay: true)
            return ActionSelection(photos: [photo], versions: [1: [v]], root: dir)
        }
        let raw = try #require(action.entries(for: selection(.raw, "p.cr2")).first)
        #expect(raw.children.first { $0.id == "share.original" }?.title == "Original (location kept)")
        let jpegSel = try #require(action.entries(for: selection(.jpeg, "p.jpg")).first)
        #expect(jpegSel.children.first { $0.id == "share.original" }?.title == "Original")
        let video = try #require(action.entries(for: selection(.video, "p.mov")).first)
        #expect(video.children.first { $0.id == "share.hq" }?.isEnabled == false)
        #expect(video.children.first { $0.id == "share.small" }?.isEnabled == false)
        #expect(video.children.first { $0.id == "share.original" }?.isEnabled == true)
    }

    // MARK: Rotation (Task 24)

    @Test func jpegShareBakesRotation() throws {
        let src = try jpeg("a.jpg", 4000, 3000)
        let before = try sha(src)
        let result = try JPEGExporter.small.export(src, kind: .jpeg, rotation: 6, removeLocation: true, into: out)
        let (w, h) = try size(result)
        #expect(w == 1536 && h == 2048)
        let o = try props(result)[kCGImagePropertyOrientation] as? Int
        #expect(o == nil || o == 1)
        // A file shown portrait by its own EXIF, turned a quarter back.
        let portrait = try jpeg("b.jpg", 400, 300, orientation: 6)
        let back = try JPEGExporter.highQuality.export(portrait, kind: .jpeg, rotation: 8, removeLocation: true, into: out)
        let (bw, bh) = try size(back)
        #expect(bw == 400 && bh == 300)
        #expect(try sha(src) == before)
    }

    @Test func originalShareSetsOrientationTag() throws {
        let src = try jpeg("a.jpg", 400, 300, gps: true)
        let before = try sha(src)
        for removeLocation in [true, false] {
            let result = try OriginalExporter().export(src, kind: .jpeg, rotation: 6, removeLocation: removeLocation, into: out)
            #expect(try props(result)[kCGImagePropertyOrientation] as? Int == 6)
            let (w, h) = try size(result)
            #expect(w == 400 && h == 300)  // stored pixels untouched; the tag turns them
            #expect((try props(result)[kCGImagePropertyGPSDictionary] == nil) == removeLocation)
            #expect(result.lastPathComponent == "a.jpg")
        }
        // The tag is the rotation on top of the file's own orientation.
        for (own, expected) in [(6, 3), (8, 1), (2, 7)] {
            let url = try jpeg("own\(own).jpg", 400, 300, orientation: own)
            let result = try OriginalExporter().export(url, kind: .jpeg, rotation: 6, removeLocation: false, into: out)
            #expect(try props(result)[kCGImagePropertyOrientation] as? Int == expected, "own \(own)")
        }
        // No rotation: the file's own orientation is kept.
        let own = try jpeg("b.jpg", 400, 300, orientation: 8)
        let plain = try OriginalExporter().export(own, kind: .jpeg, rotation: nil, removeLocation: false, into: out)
        #expect(try Data(contentsOf: plain) == Data(contentsOf: own))
        #expect(try sha(src) == before)
    }

    @Test func originalOfByteCopiedKindKeepsFileOrientation() throws {
        let src = dir.appendingPathComponent("IMG_1.cr2")
        let bytes = Data((0..<1000).map { UInt8($0 % 251) })
        try bytes.write(to: src)
        let result = try OriginalExporter().export(src, kind: .raw, rotation: 6, removeLocation: false, into: out)
        #expect(try Data(contentsOf: result) == bytes)
    }

    @Test func menuFlagsRotationNotApplied() throws {
        let defaults = InMemoryPreferences()
        let action = ShareAction(exporters: [OriginalExporter(), JPEGExporter.highQuality], outputDirectory: out, defaults: defaults)
        func title(_ kind: VersionKind, _ path: String, rotation: Int?, removeLocation: Bool) throws -> String? {
            SharePreferences.setRemoveLocation(removeLocation, in: defaults)
            var photo = PhotoRecord(id: 1, locationId: "l", folderPath: "", stem: "p", stemKey: "p", addedDate: Date())
            photo.rotation = rotation
            let v = VersionRecord(photoId: 1, path: path, kind: kind, size: 1, modified: Date(), isDisplay: true)
            let entry = try #require(action.entries(for: ActionSelection(photos: [photo], versions: [1: [v]], root: dir)).first)
            return entry.children.first { $0.id == "share.original" }?.title
        }
        #expect(try title(.raw, "p.cr2", rotation: 6, removeLocation: false) == "Original (rotation not applied)")
        #expect(try title(.raw, "p.cr2", rotation: 6, removeLocation: true) == "Original (location kept, rotation not applied)")
        #expect(try title(.heic, "p.heic", rotation: 6, removeLocation: false) == "Original (rotation not applied)")
        #expect(try title(.raw, "p.cr2", rotation: nil, removeLocation: false) == "Original")
        #expect(try title(.jpeg, "p.jpg", rotation: 6, removeLocation: true) == "Original")
    }

    @Test func shareRunsWithThePhotosRotation() async throws {
        let src = try jpeg("p.jpg", 400, 300)
        let action = ShareAction(exporters: [JPEGExporter.highQuality], outputDirectory: out, defaults: InMemoryPreferences())
        var photo = PhotoRecord(id: 1, locationId: "l", folderPath: "", stem: "p", stemKey: "p", addedDate: Date())
        photo.rotation = 6
        let v = VersionRecord(photoId: 1, path: src.lastPathComponent, kind: .jpeg, size: 1, modified: Date(), isDisplay: true)
        for focused in [nil, v] {
            let selection = ActionSelection(photos: [photo], versions: [1: [v]], focusedVersion: focused, root: dir)
            let entry = try #require(action.entries(for: selection).first)
            let context = SharingContext()
            try await entry.children.first { $0.id == "share.hq" }?.perform?(context)
            let shared = try #require(context.shared.first)
            let (w, h) = try size(shared)
            #expect(w == 300 && h == 400)
        }
    }

    // MARK: Cloud folders

    /// One photo per file name, at the top of `dir`.
    func selection(_ files: [(name: String, kind: VersionKind)]) -> ActionSelection {
        var photos: [PhotoRecord] = [], versions: [Int64: [VersionRecord]] = [:]
        for (i, file) in files.enumerated() {
            let id = Int64(i + 1)
            photos.append(PhotoRecord(id: id, locationId: "l", folderPath: "", stem: file.name, stemKey: file.name, addedDate: Date()))
            versions[id] = [VersionRecord(photoId: id, path: file.name, kind: file.kind, size: 1, modified: Date(), isDisplay: true)]
        }
        return ActionSelection(photos: photos, versions: versions, root: dir)
    }
    func cloudFolder(_ name: String, in defaults: any PreferenceStore) throws -> CloudFolder {
        let url = dir.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return CloudFolders.add(url, in: defaults)
    }
    func shareAction(_ defaults: any PreferenceStore) -> ShareAction {
        ShareAction(exporters: [OriginalExporter(), JPEGExporter.highQuality, JPEGExporter.small], outputDirectory: out, defaults: defaults)
    }

    @Test func menuListsCloudFolders() throws {
        let defaults = InMemoryPreferences()
        let action = shareAction(defaults)
        var a = try cloudFolder("A", in: defaults), b = try cloudFolder("B", in: defaults)
        func entries(_ files: [(name: String, kind: VersionKind)]) throws -> [ActionMenuEntry] {
            try #require(action.entries(for: selection(files)).first).children
        }
        /// Both folders' sizes; the saved one is ticked.
        func titles(_ files: [(name: String, kind: VersionKind)]) throws -> [String] {
            let folders = try entries(files).filter { [a.path, b.path].map { "share.cloud." + $0 }.contains($0.id) }
            #expect(folders.map(\.title) == ["A", "B"] && folders.allSatisfy { $0.perform == nil })
            return folders.map { folder in
                folder.children.map { ($0.systemImage == "checkmark" ? "✓" : "") + $0.title }.joined(separator: ", ")
            }
        }
        let plain = "✓Original, High Quality, Small"
        #expect(try entries([("p.jpg", .jpeg)]).map(\.id) == [
            "share.original", "share.hq", "share.small", "share.cloud.\(a.path)", "share.cloud.\(b.path)", "share.cloud.add",
            "share.removeLocation",
        ])
        #expect(try titles([("p.jpg", .jpeg)]) == [plain, plain])

        // The note follows the folder's own settings, not Share's Remove Location.
        SharePreferences.setRemoveLocation(false, in: defaults)
        a.size = .small
        CloudFolders.update(a, in: defaults)
        let small = "Original (location kept), High Quality, ✓Small"
        let original = "✓Original (location kept), High Quality, Small"
        #expect(try titles([("p.cr2", .raw)]) == [small, original])
        #expect(try titles([("p.heic", .heic)]) == [small, original])
        #expect(try titles([("p.jpg", .jpeg), ("p.mov", .video)]) == [
            "Original (location kept), High Quality (location kept), ✓Small (location kept)",
            "✓Original (location kept), High Quality (location kept), Small (location kept)",
        ])
        #expect(try entries([("p.mov", .video)]).first { $0.id == "share.cloud.\(a.path)" }?.children.allSatisfy(\.isEnabled) == true)
        b.removeLocation = false
        CloudFolders.update(b, in: defaults)
        #expect(try titles([("p.mov", .video)]).last == plain)
    }

    @Test func sendingToACloudFolderLogsWhatWasCopied() async throws {
        let defaults = InMemoryPreferences()
        let folder = try cloudFolder("Cloud", in: defaults)
        let context = FakeContext()
        func send(_ names: [String]) async throws {
            let entries = try #require(shareAction(defaults).entries(for: selection(names.map { ($0, .jpeg) })).first).children
            try await entries.first { $0.id == "share.cloud.\(folder.path)" }?.children.first { $0.id.hasSuffix(".original") }?.perform?(context)
        }
        for (i, name) in ["a.jpg", "b.jpg", "c.jpg"].enumerated() { _ = try jpeg(name, 400 + i, 300) }
        try await send(["a.jpg"])
        try await send(["b.jpg", "c.jpg"])
        try await send(["a.jpg", "b.jpg"])
        #expect(context.logs == [
            "1 photo copied to Cloud", "2 photos copied to Cloud", "0 photos copied to Cloud, 2 already there",
        ])
        #expect(context.presented.isEmpty)

        try Data("junk".utf8).write(to: dir.appendingPathComponent("junk.jpg"))
        _ = try jpeg("d.jpg", 410, 300)
        try await send(["junk.jpg", "d.jpg", "a.jpg"])
        #expect(context.logs.last == "1 photo copied to Cloud, 1 already there")
        let message = try #require(context.presented.first)
        #expect(message.hasPrefix("1 photo couldn't be copied to Cloud") && message.contains("junk.jpg"))

        // Nothing arrived: only the error.
        try await send(["junk.jpg"])
        #expect(context.logs.count == 4 && context.presented.count == 2)

        // The library root comes from the app.
        context.libraryRoot = dir
        await #expect(throws: CloudFolderError.self) { try await send(["a.jpg"]) }
    }

    /// The viewer keeps its menu entries, so a folder's settings can change after they were made.
    @Test func sendingUsesTheFoldersCurrentSettings() async throws {
        let defaults = InMemoryPreferences()
        var folder = try cloudFolder("Cloud", in: defaults)
        _ = try jpeg("a.jpg", 4000, 3000, gps: true)
        let entries = try #require(shareAction(defaults).entries(for: selection([("a.jpg", .jpeg)])).first).children
        (folder.name, folder.removeLocation) = ("Renamed", false)
        CloudFolders.update(folder, in: defaults)
        let context = FakeContext()
        try await entries.first { $0.id == "share.cloud.\(folder.path)" }?.children.first { $0.title == "Original" }?.perform?(context)
        #expect(context.logs == ["1 photo copied to Renamed"])
        #expect(try props(URL(fileURLWithPath: folder.path).appendingPathComponent("a.jpg"))[kCGImagePropertyGPSDictionary] != nil)
    }

    @Test func aPickedSizeIsSentAndSaved() async throws {
        let defaults = InMemoryPreferences()
        let folder = try cloudFolder("Cloud", in: defaults), other = try cloudFolder("Other", in: defaults)
        _ = try jpeg("a.jpg", 4000, 3000)
        let context = FakeContext()
        let entries = try #require(shareAction(defaults).entries(for: selection([("a.jpg", .jpeg)])).first).children
        try await entries.first { $0.id == "share.cloud.\(folder.path)" }?.children.first { $0.title == "Small" }?.perform?(context)
        #expect(try size(URL(fileURLWithPath: folder.path).appendingPathComponent("a.jpg")) == (2048, 1536))
        #expect(CloudFolders.all(in: defaults).map(\.size) == [.small, .original] && context.cloudFolderChanges == 1)
        #expect(try FileManager.default.contentsOfDirectory(atPath: other.path).isEmpty)
    }

    @Test func addFolderOnlyAsksTheApp() async throws {
        let defaults = InMemoryPreferences()
        let context = FakeContext()
        let entry = try #require(shareAction(defaults).entries(for: selection([("a.jpg", .jpeg)])).first?.children
            .first { $0.id == "share.cloud.add" })
        #expect(entry.title == "Add Folder…")
        try await entry.perform?(context)
        #expect(context.addCloudFolderCalls == 1 && context.logs.isEmpty && context.presented.isEmpty)
        #expect(CloudFolders.all(in: defaults).isEmpty)
    }

    @Test func removeLocationDefaultsOnAndPersists() {
        let defaults = InMemoryPreferences()
        #expect(SharePreferences.removeLocation(in: defaults))
        SharePreferences.setRemoveLocation(false, in: defaults)
        #expect(!SharePreferences.removeLocation(in: defaults))
    }

    @Test func junkJPEGWithLocationRemovalThrowsAndWritesNothing() throws {
        let src = dir.appendingPathComponent("junk.jpg")
        try Data("not an image".utf8).write(to: src)
        #expect(throws: (any Error).self) {
            try OriginalExporter().export(src, kind: .jpeg, rotation: nil, removeLocation: true, into: out)
        }
        let leftovers = (try? FileManager.default.contentsOfDirectory(atPath: out.path)) ?? []
        #expect(leftovers.isEmpty)
    }

    @Test(.enabled(if: FileManager.default.fileExists(atPath: devRaw)))
    func realRawThroughJPEGPresets() throws {
        let raw = URL(fileURLWithPath: devRaw)
        let before = try sha(raw)
        for exporter in [JPEGExporter.small, JPEGExporter.highQuality] {
            let result = try exporter.export(raw, kind: .raw, rotation: nil, removeLocation: true, into: out)
            #expect(result.lastPathComponent == "IMG_2174.jpg")
            let source = try #require(CGImageSourceCreateWithURL(result as CFURL, nil))
            #expect(CGImageSourceGetType(source) as String? == UTType.jpeg.identifier)
            let (w, h) = try size(result)
            if exporter.maxLongEdge != nil { #expect(max(w, h) <= 2048 && max(w, h) > 0) } else { #expect(max(w, h) > 0) }
            #expect(try props(result)[kCGImagePropertyGPSDictionary] == nil)
        }
        #expect(try sha(raw) == before)
    }
}

@MainActor private final class SharingContext: ActionContext {
    var shared: [URL] = []
    func share(_ urls: [URL]) { shared += urls }
    func log(_ message: String) {}
    func present(_ error: any Error) { Issue.record(error) }
    func chooseApplication() async -> URL? { nil }
    var libraryRoot: URL? { nil }
    func addCloudFolder() async {}
    func confirm(_ question: String, detail: String, button: String) async -> Bool { false }
    func choose(_ question: String, detail: String, buttons: [String]) async -> Int? { nil }
    func askLinkPassword(maxDays: Int?, problem: String?) async -> LinkPassword? { nil }
    func copyLink(_ text: String, notice: String) {}
    func notifyBriefly(_ message: String) {}
    func cloudFoldersChanged() {}
    func showSharingSettings() {}
}
