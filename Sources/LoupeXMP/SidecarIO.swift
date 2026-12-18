import Foundation
import LoupeCore

/// Reads and writes `<stem>.xmp` sidecars. Never touches image or video files.
public enum SidecarIO {
    /// The sidecar that exists on disk for this group, if any.
    private static func existingSidecar(_ group: PhotoGroup) -> URL? {
        if let s = group.sidecar { return s }
        let candidate = group.sidecarURLForWriting
        return FileManager.default.fileExists(atPath: candidate.path) ? candidate : nil
    }

    /// Sidecar, then the first readable legacy sidecar, then the display version's embedded XMP.
    public static func read(_ group: PhotoGroup) throws -> PhotoMetadata {
        if let sidecar = existingSidecar(group) {
            return try XMPDocument(data: Data(contentsOf: sidecar)).metadata
        }
        for legacy in group.legacySidecars {
            if let data = try? Data(contentsOf: legacy), let doc = try? XMPDocument(data: data) { return doc.metadata }
        }
        // Its file is only in the cloud: what it said when it was here.
        if let absent = group.absent, group.isAbsent(group.displayVersion.file.url) { return absent.metadata }
        var embedded = EmbeddedMetadataReader.metadata(in: group.displayVersion.file.url) ?? PhotoMetadata()
        // A file's own XMP describes the file itself; only a sidecar overrides its orientation.
        embedded.orientation = nil
        return embedded
    }

    @discardableResult
    public static func write(_ changes: [MetadataChange], to group: PhotoGroup) throws -> PhotoMetadata {
        // Only read (never written): what the file the sidecar describes says by itself, for turning from it.
        let embedded = changes.contains { if case .rotate = $0 { true } else { false } }
            ? baseOrientation(of: group) : nil
        if let url = existingSidecar(group) {
            return try update(existing: url, changes, embeddedOrientation: embedded)
        }
        return try create(group, changes, embeddedOrientation: embedded)
    }

    /// The photo's rotation (the extra turn for every version) for a sidecar `tiff:Orientation` of `override`:
    /// read against the file the sidecar describes. Reads that file's orientation only when there is an override.
    public static func rotation(of group: PhotoGroup, override: Int?) -> Orientation? {
        guard override != nil else { return nil }
        return Orientation.rotation(override: override, baseEmbedded: baseOrientation(of: group))
    }

    private static func baseOrientation(of group: PhotoGroup) -> Int? {
        let url = group.orientationBase.file.url
        if let absent = group.absent, group.isAbsent(url) { return absent.baseOrientation }
        return EmbeddedMetadataReader.orientation(in: url)
    }

    // MARK: -

    private static func modificationDate(_ url: URL) -> Date? {
        (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
    }

    private static func update(
        existing url: URL, _ changes: [MetadataChange], embeddedOrientation: Int?
    ) throws -> PhotoMetadata {
        var retried = false
        while true {
            let stamp = modificationDate(url)
            var doc = try XMPDocument(data: Data(contentsOf: url))
            guard doc.hasRDF else { throw XMPError.malformed("no rdf:RDF element") }
            let before = doc.serialized()
            doc.apply(changes, embeddedOrientation: embeddedOrientation)
            let after = doc.serialized()
            if after == before { return doc.metadata }
            // Someone (LightCraft, Finder) may have rewritten it since we read; redo once on the fresh bytes.
            if !retried, modificationDate(url) != stamp {
                retried = true
                continue
            }
            _ = try XMPDocument(data: after)  // never write bytes we cannot parse back
            try after.write(to: url, options: .atomic)
            return doc.metadata
        }
    }

    private static func create(
        _ group: PhotoGroup, _ changes: [MetadataChange], embeddedOrientation: Int?
    ) throws -> PhotoMetadata {
        let seed = try read(group)
        var doc = document(seed)
        doc.apply(changes, embeddedOrientation: embeddedOrientation)

        var result = doc.metadata
        result.hasLightCraftEdits = seed.hasLightCraftEdits
        // Nothing the user can see changed: do not create a sidecar.
        if result == seed { return seed }

        let out = doc.serialized()
        _ = try XMPDocument(data: out)
        try out.write(to: group.sidecarURLForWriting, options: .atomic)
        return result
    }

    private static func document(_ seed: PhotoMetadata) -> XMPDocument {
        var doc = XMPDocument.empty()
        var seeding: [MetadataChange] = []
        if seed.rating > 0 { seeding.append(.setRating(seed.rating)) }
        seeding += seed.tags.map { .addTag($0) }
        seeding += seed.albums.map { .addToAlbum($0) }
        if seed.isFavorite { seeding.append(.setFavorite(true)) }
        if seed.isHidden { seeding.append(.setHidden(true)) }
        if seed.keepsLocal { seeding.append(.setKeepLocal(true)) }
        doc.apply(seeding)
        if let orientation = seed.orientation { doc.setOrientation(orientation) }  // from a legacy sidecar
        return doc
    }

    // MARK: - Photos without a sidecar (connected cloud folders)

    /// What a sidecar with `metadata` would say after these changes. Its orientation is an extra turn: there is no file
    /// to read one from.
    public static func applying(_ changes: [MetadataChange], to metadata: PhotoMetadata) -> PhotoMetadata {
        var doc = document(metadata)
        doc.apply(changes)
        return doc.metadata
    }

    /// Writes a new sidecar for such a photo's copy in the library; none if there is nothing to say. Never replaces one.
    public static func writeNew(_ metadata: PhotoMetadata, for group: PhotoGroup) throws {
        guard metadata != PhotoMetadata() else { return }
        var metadata = metadata
        if let turn = Orientation.turn(metadata.orientation) {
            metadata.orientation = turn.composed(after: .effective(override: nil, embedded: baseOrientation(of: group))).exif
        }
        try document(metadata).serialized().write(to: group.sidecarURLForWriting, options: .withoutOverwriting)
    }
}
