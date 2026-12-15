import Foundation
import LoupeCore
import LoupeIndex

public struct CloudSendReport: Equatable, Sendable {
    public var copied = 0
    /// Files that were already in the folder, byte for byte.
    public var skipped = 0
    public var failed = 0
    /// The first failure's file and reason.
    public var firstFailure: String?
    /// Where the copied and skipped files are in the folder, in the order sent.
    public var files: [URL] = []
}

public enum CloudFolderError: LocalizedError {
    case unavailable(CloudFolder)
    case overlapsLibrary(URL)
    case copyMismatch(String)

    public var errorDescription: String? {
        switch self {
        case .unavailable(let folder):
            return "\(folder.title) isn't available (\(folder.path)). Is its app running, or the drive connected?"
        case .overlapsLibrary(let url):
            return "The cloud folder \(url.path) can't be inside the library, or contain it."
        case .copyMismatch(let name):
            return "The copy of \(name) didn't match the original."
        }
    }
}

/// Copies photos into a cloud folder with the folder's settings: exported as Share does, copied via a temp name and
/// verified by SHA-256 before the copy gets its own name. Nothing in the folder is ever replaced: a file that is
/// already there is skipped, and another one with the same name gets " (2)". Uploading is the folder's own app's job.
public struct CloudFolderSender: Sendable {
    let exporters: [any ShareExporter]
    let outputDirectory: URL

    /// Throws only for an unusable folder; a file that fails is counted and the rest go on.
    @concurrent func send(
        _ files: [(url: URL, kind: VersionKind, rotation: Int?)], to folder: CloudFolder, libraryRoot: URL?
    ) async throws -> CloudSendReport {
        let destination = URL(fileURLWithPath: folder.path, isDirectory: true)
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: destination.path, isDirectory: &isDir), isDir.boolValue
        else { throw CloudFolderError.unavailable(folder) }
        if let libraryRoot { try Self.checkOverlap(destination, libraryRoot: libraryRoot) }

        var report = CloudSendReport()
        for file in files {
            // Its own folder, so whatever the export leaves goes with it.
            let work = outputDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
            defer { try? FileManager.default.removeItem(at: work) }
            do {
                let exported = try exporter(for: file.kind, folder: folder).export(
                    file.url, kind: file.kind, rotation: file.rotation, removeLocation: folder.removeLocation, into: work)
                // A photo locked in Finder exports as a locked copy, which could be neither renamed nor removed.
                try FileManager.default.setAttributes([.immutable: false], ofItemAtPath: exported.path)
                let (target, isNew) = try Self.copy(exported, into: destination)
                if isNew { report.copied += 1 } else { report.skipped += 1 }
                report.files.append(target)
            } catch {
                report.failed += 1
                if report.firstFailure == nil {
                    report.firstFailure = "\(file.url.lastPathComponent): \(error.localizedDescription)"
                }
            }
        }
        return report
    }

    /// The folder's size, or Original for what can't be exported in it (videos).
    func exporter(for kind: VersionKind, folder: CloudFolder) -> any ShareExporter {
        exporters.first { $0.id == folder.size.rawValue && $0.canExport(kind) } ?? OriginalExporter()
    }

    /// Copies inside the library would be indexed as new photos. Compares real paths, so a link doesn't hide it.
    public static func checkOverlap(_ folder: URL, libraryRoot: URL) throws {
        let dest = realPath(folder), lib = realPath(libraryRoot)
        if dest == lib || dest.hasPrefix(lib + "/") || lib.hasPrefix(dest + "/") {
            throw CloudFolderError.overlapsLibrary(folder)
        }
    }

    /// Where the file is now; not new if the same file was there already, under its name or a numbered one.
    private static func copy(_ file: URL, into folder: URL) throws -> (target: URL, isNew: Bool) {
        let fm = FileManager.default
        let size = FileHash.stamp(file)?.size
        let sha = try FileHash.sha256(of: file, uncached: true)
        let temp = folder.appendingPathComponent(".loupe-upload-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: temp) }
        var number = 1
        while true {
            let target = folder.appendingPathComponent(numbered(file, number))
            number += 1
            if fm.fileExists(atPath: target.path) {
                // Size first: hashing a file that is only online downloads it.
                if FileHash.stamp(target)?.size == size, try FileHash.sha256(of: target) == sha { return (target, false) }
                continue
            }
            if !fm.fileExists(atPath: temp.path) {
                try fm.copyItem(at: file, to: temp)
                guard try FileHash.sha256(of: temp, uncached: true) == sha else {
                    throw CloudFolderError.copyMismatch(file.lastPathComponent)
                }
            }
            do {
                try fm.moveItem(at: temp, to: target)  // never replaces a file
                return (target, true)
            } catch CocoaError.fileWriteFileExists {
                continue  // taken since the check
            }
        }
    }

    /// `IMG_1.jpg`, then `IMG_1 (2).jpg`, `IMG_1 (3).jpg`…
    static func numbered(_ file: URL, _ number: Int) -> String {
        guard number > 1 else { return file.lastPathComponent }
        let stem = file.deletingPathExtension().lastPathComponent, ext = file.pathExtension
        return "\(stem) (\(number))" + (ext.isEmpty ? "" : ".\(ext)")
    }

    private static func realPath(_ url: URL) -> String {
        guard let p = realpath(url.path, nil) else { return url.standardizedFileURL.path }
        defer { free(p) }
        return String(cString: p)
    }
}
