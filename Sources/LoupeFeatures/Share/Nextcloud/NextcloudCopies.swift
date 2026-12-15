import Foundation
import LoupeCore

/// The copies made for links: how their folders are named, and deleting them again. This is the only place where
/// Loupe deletes anything in the cloud, so it deletes only what it recorded uploading, and keeps whatever is unclear.
extension Nextcloud {
    /// An album's name as a folder name that every system takes: no separators, not hidden, and not too long.
    static func folderName(for title: String) -> String {
        let forbidden = CharacterSet(charactersIn: "/\\:*?\"<>|").union(.controlCharacters).union(.newlines)
        // Not the joiners inside emoji, which count as control characters.
        var name = String(String.UnicodeScalarView(title.precomposedStringWithCanonicalMapping.unicodeScalars.map {
            forbidden.contains($0) && $0.properties.generalCategory != .format ? "-" : $0
        }))
        while name.utf8.count > 180 { name.removeLast() }  // file names have 255 bytes; the date and a number follow
        name = name.trimmingCharacters(in: CharacterSet(charactersIn: ".").union(.whitespaces))
        return name.isEmpty ? "Photos" : name
    }

    /// `path` is `folder` or somewhere in it ("" is the user's root). Ignores case, as a server's disk may.
    static func isInside(_ path: String, _ folder: String) -> Bool {
        func parts(_ path: String) -> [String] {
            path.precomposedStringWithCanonicalMapping.lowercased().split(separator: "/").map(String.init)
        }
        return parts(path).starts(with: parts(folder))
    }

    /// The folders on this Mac that are in Nextcloud, as paths on the server.
    func serverPaths(_ folders: [URL]) -> [String] {
        folders.compactMap { Self.serverPath(of: $0.resolvingSymlinksInPath().path) }
    }

    /// Never a folder Loupe uses, one that holds such a folder, or anything in the cloud upload or a cloud folder.
    private func mayDelete(_ copy: NextcloudLink.Copy) -> Bool {
        guard NextcloudAPI.isPlainPath(copy.path), copy.path.contains("/"), !copy.id.isEmpty,
            copy.files.allSatisfy({ NextcloudAPI.isPlainPath($0.name) && !$0.name.contains("/") })
        else { return false }
        let used = foldersInUse()
        return !([sharesFolder, Self.defaultSharesFolder] + [privateFolder?.path].compactMap(\.self)).contains { Self.isInside($0, copy.path) }
            && !serverPaths(used.backups + used.cloudFolders).contains {
                Self.isInside($0, copy.path) || Self.isInside(copy.path, $0)
            }
    }

    /// Asks, ends the link, and then deletes the copies made for it. If some stay, the error says where and why; the
    /// link is gone by then.
    public func stopSharingAndDeleteCopy(_ link: NextcloudLink, _ context: any ActionContext) async throws {
        guard let api, Self.owner(api.account) == link.owner else { throw NextcloudError.notConnected }
        guard let copy = link.copy, mayDelete(copy) else {
            throw NextcloudError.notDeletable(link.copy?.path ?? link.name, isPrivate: link.isPrivateLink)
        }
        if link.isPrivateLink { return try await deletePrivateCopy(copy, of: link, api, context) }
        let copies = copy.isFolder && copy.files.count != 1 ? "its \(copy.files.count) copies" : "its copy"
        guard await context.confirm(
            "Stop sharing \(link.name) and delete \(copies) from Nextcloud?",
            detail: "The photos in your library stay. Nextcloud may keep deleted copies in its trash for a while.",
            button: "Stop Sharing and Delete")
        else { return }

        var notSaved: (any Error)?
        do { try await stopSharing(link) } catch {
            // Still listed: the share is still there too. Otherwise only the Keychain refused.
            guard !links.contains(where: { $0.id == link.id }) else { throw error }
            notSaved = error
        }
        context.log("Stopped sharing \(link.name)")
        switch await deleteCopy(copy, of: link, api) {
        case .gone, .missing: say("Link removed and \(copies.dropFirst(4)) deleted", context)
        case .othersFiles(let reason), .kept(let reason):
            throw NextcloudError.copiesKept(link.name, folder: copy.folder, reason: reason, isPrivate: false)
        }
        if let notSaved { throw notSaved }
    }

    /// There is no share to end: people lose access because the copies go. While some stay, so does the link in the list.
    private func deletePrivateCopy(
        _ copy: NextcloudLink.Copy, of link: NextcloudLink, _ api: NextcloudAPI, _ context: any ActionContext
    ) async throws {
        let one = !copy.isFolder || copy.files.count == 1
        guard await context.confirm(
            "Delete the \(one ? "copy" : "\(copy.files.count) copies") of \(link.name) from Nextcloud?",
            detail: "People lose access, because the \(one ? "copy is" : "copies are") deleted. The photos in your library stay. "
                + "Nextcloud may keep deleted copies in its trash for a while.",
            button: one ? "Delete Copy" : "Delete Copies")
        else { return }
        switch await deleteCopy(copy, of: link, api) {
        case .gone:
            try forget(link)
            say(one ? "Copy of \(link.name) deleted" : "Copies of \(link.name) deleted", context)
        case .missing:
            try forget(link)
            say("Link removed. \(link.name) is no longer in \((copy.path as NSString).deletingLastPathComponent).", context)
        case .othersFiles(let reason):
            try forget(link)
            say("Copies of \(link.name) deleted", context)
            throw NextcloudError.notEmptied(copy.path, reason: reason)
        case .kept(let reason):
            throw NextcloudError.copiesKept(link.name, folder: copy.folder, reason: reason, isPrivate: true)
        }
    }

    private enum Outcome {
        case gone
        /// Nothing was there any more; it may have been moved.
        case missing
        /// The copies are gone, but their folder has other files.
        case othersFiles(String)
        case kept(String)
    }

    private func deleteCopy(_ copy: NextcloudLink.Copy, of link: NextcloudLink, _ api: NextcloudAPI) async -> Outcome {
        do {
            guard try await api.info(copy.path) != nil else {
                return usesCopy(at: copy.path, besides: link) ? .kept("Another link still uses them.") : .missing
            }
            var hasOthersFiles = false
            guard let reason = try await reasonToKeep(copy, of: link, api, &hasOthersFiles) else { return .gone }
            return hasOthersFiles ? .othersFiles(reason) : .kept(reason)
        } catch { return .kept(error.localizedDescription) }
    }

    /// Deletes what may go. Returns why something was kept; nil if it is all gone. `hasOthersFiles`: only others' is left.
    private func reasonToKeep(
        _ copy: NextcloudLink.Copy, of link: NextcloudLink, _ api: NextcloudAPI, _ hasOthersFiles: inout Bool
    ) async throws -> String? {
        if usesCopy(at: copy.path, besides: link) { return "Another link still uses them." }
        guard let there = try await api.info(copy.path) else { return nil }
        let changed = "Something there was changed or replaced since Loupe uploaded it."
        guard there.id == copy.id, there.isFolder == copy.isFolder else { return changed }
        if try await api.isShared(copy.path, isFolder: copy.isFolder) { return "They are also shared in Nextcloud." }

        guard copy.isFolder else {
            guard let file = copy.files.first, try await Self.delete(file, at: copy.path, api) else { return changed }
            return nil
        }
        guard let listed = try await api.list(copy.path) else { return nil }
        let names = Set(listed.map { $0.name.precomposedStringWithCanonicalMapping })
        var hasChanged = false
        for file in copy.files where names.contains(file.name.precomposedStringWithCanonicalMapping) {
            if try await !Self.delete(file, at: copy.path + "/" + file.name, api) { hasChanged = true }
        }
        // Deleting a folder takes everything in it along, so only an empty one that is still the same goes.
        guard let left = try await api.list(copy.path) else { return nil }
        guard left.isEmpty else {
            hasOthersFiles = !hasChanged
            return hasChanged ? changed : "Other files are still in the folder."
        }
        guard let folder = try await api.info(copy.path) else { return nil }
        guard folder.id == copy.id, folder.isFolder else { return changed }
        try await api.delete(copy.path)
        return nil
    }

    /// False if it isn't the file Loupe uploaded any more.
    private static func delete(_ file: NextcloudLink.Copy.File, at path: String, _ api: NextcloudAPI) async throws -> Bool {
        guard let there = try await api.info(path) else { return true }
        guard there.id == file.id, there.size == file.size, !there.isFolder else { return false }
        try await api.delete(path)
        return true
    }
}
