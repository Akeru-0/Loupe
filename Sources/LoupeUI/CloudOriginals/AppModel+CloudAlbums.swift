import AppKit
import LoupeCore
import LoupeIndex

/// Cloud albums (docs/superpowers/specs/2026-12-20-cloud-albums-design.md): where an album keeps its originals, either way,
/// and photos moved or dropped onto an album, which go there as befits where they are and what the album is.
extension AppModel {
    // MARK: - Where an album keeps its originals

    /// Why an album can't keep its originals only in the cloud, as Keep Only in Cloud says it for photos; nil if it can.
    /// `path`: an album whose photos must not all stay anyway; nil for a new one.
    func cloudAlbumRefusal(_ path: String?) -> String? {
        guard removesOriginals else { return "Turn on “Free up space on this Mac” in Settings ▸ Cloud." }
        guard let path, let index = library?.index else { return nil }
        let ids = (try? index.photoIDs(inAlbum: path)) ?? []
        let done = Set((try? index.cloudOnly(among: ids)) ?? [])
        let here = ids.filter { !done.contains($0) }
        let staying = stayingAnyway(here)
        return !here.isEmpty && staying.count == here.count ? Self.stayTip(Array(staying.values), keeping) : nil
    }

    /// The album's Keep Only in Cloud: it becomes a cloud album, and its photos are chosen as Keep Only in Cloud chooses
    /// them, with the same notices and dialogs.
    func keepAlbumOnlyInCloud(_ path: String) async {
        guard let library else { return }
        guard removesOriginals else {
            return cloudAlert = CloudAlert(
                title: "Free up space on this Mac is off",
                message: "An album's originals leave this Mac only when it is on. Turn it on in Settings ▸ Cloud once the "
                    + "cloud's disk is backed up.",
                opensSettings: true, dismiss: "Cancel")
        }
        do { try await library.setCloudAlbum(path, true) } catch { return present(error) }
        refreshSidebar()
        let ids = (try? library.index.photoIDs(inAlbum: path)) ?? []
        let done = Set((try? library.index.cloudOnly(among: ids)) ?? [])
        let here = ids.filter { !done.contains($0) }
        if here.isEmpty { return notifyBriefly("\(Self.folderTitle(path)) keeps its originals only in \(cloudName).") }
        await keepOnlyInCloud(choosing: here)
    }

    /// The album's Keep on This Mac: an ordinary album again. Every original of it is marked Keep on This Mac and downloaded.
    func keepAlbumOnThisMac(_ path: String) async {
        guard let library else { return }
        do { try await library.setCloudAlbum(path, false) } catch { return present(error) }
        refreshSidebar()
        let ids = (try? library.index.photoIDs(inAlbum: path)) ?? []
        guard !ids.isEmpty else { return }
        unchoose(ids)
        if let error = await library.apply([.setKeepLocal(true)], to: ids).values.first { return present(error) }
        let missing = (try? library.index.cloudOnly(among: ids)) ?? []
        if !missing.isEmpty { cloudDownloads.download(missing) }
    }

    // MARK: - Into an album

    /// Why these photos can't go into the album; nil if they can. Phone photos go into a cloud album only from a folder in
    /// the same cloud as the backup's.
    func albumRefusal(_ photos: [PhotoRecord], into folder: String, isInCloud: Bool) -> String? {
        let phones = Set(photos.compactMap(\.connectedFolder))
        guard !phones.isEmpty, !folder.isEmpty, isInCloud, let library else { return nil }
        guard let upload = uploadFolder else { return "Cloud upload is off, so phone photos can't go into a cloud album." }
        guard let other = phones.sorted().first(where: { !library.canMoveConnected(from: $0, into: upload, provider: uploadProvider) })
        else { return nil }
        let name = connectedFolders.first { $0.id == other }?.folder.name ?? "The connected folder"
        return CloudAlbumError.otherCloud(name).errorDescription
    }

    /// Photos dropped on an album in the sidebar: as Add to. False, saying why, if they can't go there.
    @discardableResult
    func dropPhotos(_ ids: [Int64], onto folder: String) -> Bool {
        guard let library, !ids.isEmpty else { return false }
        let photos = ids.compactMap { try? library.index.photo(id: $0) }
        if let refusal = albumRefusal(photos, into: folder, isInCloud: library.isCloudAlbum(folder)) {
            present(OrganizeError(refusal))
            return false
        }
        move(ids, toFolder: folder)
        return true
    }

    /// Moves photos into an album folder (`""`: the top of the library, in no album), and presents per-photo errors. The
    /// library's own photos move there; into a cloud album they are then chosen to leave. Phone photos are downloaded into
    /// an ordinary album and kept there, and moved on the server into a cloud album.
    func moveNow(_ ids: [Int64], toFolder folder: String) async {
        guard let library, !ids.isEmpty else { return }
        let index = library.index
        let names = await Task.detached(priority: .userInitiated) { Self.stems(ids, index: index) }.value
        let photos = ids.compactMap { try? index.photo(id: $0) }
        let phone = folder.isEmpty ? [] : photos.filter { $0.connectedFolder != nil }.compactMap(\.id)
        let own = ids.filter { !phone.contains($0) }
        let isInCloud = !folder.isEmpty && library.isCloudAlbum(folder)
        if !own.isEmpty {
            let (errors, keys) = await library.moveReturningKeys(own, toFolder: folder)
            PhotoGridController.presentErrors(errors, "Couldn't move to \(Self.folderTitle(folder))", names: names, model: self)
            if isInCloud, removesOriginals {
                let moved = keys.compactMap { try? index.photo(key: $0)?.id }
                let done = Set((try? index.cloudOnly(among: moved)) ?? [])
                let leaving = moved.filter { !done.contains($0) }
                if !leaving.isEmpty { await keepOnlyInCloud(choosing: leaving) }
            }
        }
        guard !phone.isEmpty else { return }
        guard isInCloud else { return await copyToLibraryNow(phone, keeping: true, into: folder) }
        if let refusal = albumRefusal(photos, into: folder, isInCloud: true) { return present(OrganizeError(refusal)) }
        guard let upload = uploadFolder else { return }
        let errors = await library.moveConnected(phone, toAlbum: folder, uploadFolder: upload, provider: uploadProvider)
        PhotoGridController.presentErrors(errors, "Couldn't move to \(Self.folderTitle(folder))", names: names, model: self)
        let moved = phone.count - errors.count
        if moved > 0 {
            notifyBriefly("Moved \(moved == 1 ? "1 photo" : "\(moved.formatted()) photos") into \(Self.folderTitle(folder)) in "
                + "\(cloudName), without a download.")
        }
    }
}
