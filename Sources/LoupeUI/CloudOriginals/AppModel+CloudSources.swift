import Foundation
import LoupeIndex

/// What Nextcloud links ask about photos whose originals aren't on this Mac.
extension AppModel {
    func cloudSources(of files: [URL]) async throws -> [URL: CloudSource] {
        guard let library else { return [:] }
        return try await Self.cloudSources(of: files, in: library)
    }

    @concurrent nonisolated private static func cloudSources(of files: [URL], in library: Library) async throws -> [URL: CloudSource] {
        try library.cloudSources(of: files)
    }

    /// Returns once the file is on this Mac. Unlike `withOriginals` it ends at once when cancelled.
    func fetchOriginal(_ file: URL) async throws {
        guard let library, let id = try library.index.photoID(of: file, root: library.location.rootURL) else { return }
        useConnected([id])
        guard try await !Self.cloudOnly(among: [id], in: library).isEmpty else { return }
        let isOurs = !cloudDownloads.isActive(id)
        cloudDownloads.download([id], first: true)
        do {
            while cloudDownloads.isActive(id) { try await Task.sleep(for: .milliseconds(50)) }
        } catch {
            if isOurs { cloudDownloads.cancel(id) }
            throw error
        }
        if let error = cloudDownloads.errors[id] { throw explained(error, [id]) }
        guard try await Self.cloudOnly(among: [id], in: library).isEmpty else { throw explained(CancellationError(), [id]) }
    }
}
