import Foundation
import ImageIO
import LoupeCore
import QuickLookThumbnailing
import UniformTypeIdentifiers

/// The picture Loupe shows for an original that is only in the cloud: the display version at `pixelSize`, or a video's
/// poster frame. It has the file's own orientation; the photo's rotation is applied when it is shown, so it can still
/// be rotated. It keeps the original's EXIF data for Info.
public enum CloudPreview {
    public static let pixelSize = 2560

    /// Makes the preview of a file on this Mac.
    public static func write(of file: URL, kind: VersionKind, to preview: URL) async throws {
        switch kind {
        case .video, .live:
            guard let frame = await ThumbnailCache.videoThumbnail(file, maxPixelSize: pixelSize)
            else { throw CocoaError(.fileReadCorruptFile) }
            try write(frame, to: preview)
        default:
            guard let source = CGImageSourceCreateWithURL(file as CFURL, nil),
                let image = ImageLoader.image(from: source, maxPixelSize: pixelSize, rotation: nil)
            else { throw CocoaError(.fileReadCorruptFile) }
            let all = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] ?? [:]
            var kept: [CFString: Any] = [:]
            kept[kCGImagePropertyExifDictionary] = all[kCGImagePropertyExifDictionary]
            var tiff = all[kCGImagePropertyTIFFDictionary] as? [CFString: Any] ?? [:]
            tiff[kCGImagePropertyTIFFOrientation] = nil  // the picture is upright already
            kept[kCGImagePropertyTIFFDictionary] = tiff
            try write(image, properties: kept, to: preview)
        }
    }

    /// HEIC, or JPEG where that fails (the name stays; readers go by the content). Complete before it gets its name.
    public static func write(_ image: CGImage, properties: [CFString: Any] = [:], to preview: URL) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: preview.deletingLastPathComponent(), withIntermediateDirectories: true)
        let temp = preview.deletingLastPathComponent().appendingPathComponent(".\(UUID().uuidString)")
        defer { try? fm.removeItem(at: temp) }
        var options = properties
        options[kCGImageDestinationLossyCompressionQuality] = 0.8
        for type in [UTType.heic, .jpeg] {
            guard let destination = CGImageDestinationCreateWithURL(temp as CFURL, type.identifier as CFString, 1, nil) else { continue }
            CGImageDestinationAddImage(destination, image, options as CFDictionary)
            guard CGImageDestinationFinalize(destination), isReadable(temp) else { continue }
            guard rename(temp.path, preview.path) == 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
            return
        }
        throw CocoaError(.fileWriteUnknown)
    }

    /// Whether the file is a whole picture. Decodes it small.
    public static func isReadable(_ preview: URL) -> Bool {
        guard let source = CGImageSourceCreateWithURL(preview as CFURL, nil), CGImageSourceGetCount(source) > 0,
            CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: 64,
            ] as CFDictionary) != nil
        else { return false }
        return CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete
    }
}

/// A picture of a file in a connected cloud folder, without downloading the file. For a preview that is missing or
/// damaged; also meant for photos that are only in such a folder and never were in the library.
public protocol CloudPreviewSource: Sendable {
    /// With the file's own orientation. Nil if the cloud gives none.
    func picture(of file: URL, maxPixelSize: Int) async -> CGImage?
}

/// What the folder's app gives Finder. Measured with Nextcloud and JPEG or PNG files only: about half a second, and the
/// files stayed online-only. Callers must check that they did.
public struct QuickLookPreviewSource: CloudPreviewSource {
    public init() {}

    public func picture(of file: URL, maxPixelSize: Int) async -> CGImage? {
        let request = QLThumbnailGenerator.Request(
            fileAt: file, size: CGSize(width: maxPixelSize, height: maxPixelSize), scale: 1, representationTypes: .thumbnail)
        return try? await QLThumbnailGenerator.shared.generateBestRepresentation(for: request).cgImage
    }
}
