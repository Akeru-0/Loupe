import AppKit
import LoupeCore
import LoupeFeatures
import LoupeIndex

/// Connected cloud folders, whose photos Loupe shows without having them on this Mac (`Library+ConnectedFolders`):
/// connecting and following them, and what can be done with their photos. Loupe changes nothing in the folders.
extension AppModel {
    struct ConnectedFolderStatus: Equatable, Identifiable {
        var folder: ConnectedFolder
        var state: ConnectedFolderState
        var id: String { folder.id }
    }

    private static let connectedPathsKey = "connected.paths"
    private static let listingInterval = Duration.seconds(15 * 60)

    func makeConnectedPreviews() -> ConnectedPreviews {
        ConnectedPreviews { [weak self] id in
            guard let self, let library else { return .notNeeded }
            return await library.connectedPreview(of: id, source: previewSource, provider: uploadProvider)
        }
    }

    // MARK: - Settings

    /// Asks for a folder. It may not be, hold, or be inside one that Loupe writes to.
    func connectFolder() async {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        let clouds = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/CloudStorage", isDirectory: true)
        if FileManager.default.fileExists(atPath: clouds.path) { panel.directoryURL = clouds }
        panel.message = "Choose a folder your phone uploads its photos to."
        panel.prompt = "Connect"
        let response = await withCheckedContinuation { continuation in
            panel.begin { continuation.resume(returning: $0) }
        }
        if response == .OK, let url = panel.url { await connectFolder(url) }
    }

    func connectFolder(_ url: URL) async {
        guard let library else { return }
        do {
            if nextcloud.putsCopies(in: url) { throw ConnectedFolderError.overlaps("the Nextcloud folder for shared copies") }
            var others = uploadFoldersByRoot.values.map { (folder: URL(fileURLWithPath: $0, isDirectory: true), name: "the backup folder") }
            others += cloudFolders.map { (URL(fileURLWithPath: $0.path, isDirectory: true), "the cloud folder “\($0.title)”") }
            _ = try await library.connect(url, others: others, provider: uploadProvider)
            await loadConnectedFolders()
            followConnectedFolders()
        } catch { present(error) }
    }

    func setConnectedFolder(_ id: String, name: String? = nil, showsInLibrary: Bool? = nil) {
        guard let library else { return }
        Task {
            do { try await library.setConnectedFolder(id, name: name, showsInLibrary: showsInLibrary) } catch { present(error) }
        }
    }

    /// nil: Automatic, guessed from the name.
    func setConnectedFolderIcon(_ id: String, _ icon: ConnectedFolder.Icon?) {
        guard let library else { return }
        Task {
            do { try await library.setConnectedFolderIcon(id, icon) } catch { present(error) }
        }
    }

    func disconnectFolder(_ id: String) async {
        guard let library else { return }
        do { try await library.disconnect(id) } catch { return present(error) }
        if selectedItemID == "connected:" + id { selectedItemID = "library" }
        await loadConnectedFolders()
        followConnectedFolders()
    }

    /// Refuses a folder Loupe is to write to (or take as its library) if it overlaps a connected one of any library.
    func checkNotConnected(_ url: URL) throws {
        let path = CloudUploader.recordedPath(of: url)
        guard let taken = connectedPaths.first(where: { Library.overlap($0, path) }) else { return }
        let name = connectedFolders.first { $0.folder.path == taken }?.folder.name ?? (taken as NSString).lastPathComponent
        throw ConnectedFolderError.overlaps("the connected folder “\(name)”")
    }

    var connectedPaths: [String] { connectedPathsByRoot.values.flatMap(\.self) }

    func loadConnectedPaths() {
        connectedPathsByRoot = preferences.string(forKey: Self.connectedPathsKey)
            .flatMap { try? JSONDecoder().decode([String: [String]].self, from: Data($0.utf8)) } ?? [:]
    }

    // MARK: - Following

    /// The folders and how they looked last, for Settings.
    func loadConnectedFolders() async {
        guard let library else { return connectedFolders = [] }
        var loaded: [ConnectedFolderStatus] = []
        for folder in library.connectedFolders {
            loaded.append(ConnectedFolderStatus(folder: folder, state: await library.connectedFolderState(folder.id)))
        }
        guard self.library === library else { return }
        let covering = coveringFolders
        connectedFolders = loaded
        if coveringFolders != covering { refreshSidebar() }  // Backed Up counts their files
        let paths = loaded.map(\.folder.path), root = effectiveSettings.rootPath
        guard connectedPathsByRoot[root] ?? [] != paths else { return }
        connectedPathsByRoot[root] = paths.isEmpty ? nil : paths
        if let data = try? JSONEncoder().encode(connectedPathsByRoot) {
            preferences.set(String(decoding: data, as: UTF8.self), forKey: Self.connectedPathsKey)
        }
    }

    /// Lists every connected folder now, when macOS reports a change in it, and every quarter of an hour: a cloud's app
    /// doesn't always tell.
    func followConnectedFolders() {
        stopFollowingConnectedFolders()
        guard let library, !library.connectedFolders.isEmpty else { return }
        let provider = uploadProvider
        for folder in library.connectedFolders {
            let watcher = FolderWatcher(root: folder.url, latency: 2) { _ in
                Task { await library.scanConnectedFolder(folder.id, provider: provider) }
            }
            watcher.start()
            connectedWatchers.append(watcher)
        }
        connectedListing = Task {
            while !Task.isCancelled {
                for folder in library.connectedFolders { await library.scanConnectedFolder(folder.id, provider: provider) }
                try? await Task.sleep(for: Self.listingInterval)
            }
        }
    }

    func stopFollowingConnectedFolders() {
        connectedWatchers.forEach { $0.stop() }
        connectedWatchers = []
        connectedListing?.cancel()
        connectedListing = nil
    }

    // MARK: - Previews and copies

    /// A tile has no picture to show.
    func tileMissesPreview(_ info: CellInfo) {
        if let request = info.connectedFolder.map({ Self.previewRequest(info.id, $0, info.displayFile.url) }) {
            connectedPreviews.request(request)
        } else {
            Task { await repairPreview(of: info.id, onlyQuick: true) }
        }
    }

    /// For the photo being looked at; nil if it isn't in a connected folder.
    func connectedPreview(of id: Int64) async -> Bool? {
        guard let library, let photo = try? library.index.photo(id: id), let folder = photo.connectedFolder,
            let display = try? library.index.versions(ofPhoto: id).first(where: \.isDisplay)
        else { return nil }
        return await connectedPreviews.fetch(Self.previewRequest(id, folder, display.url(in: library.location.rootURL)))
    }

    private static func previewRequest(_ id: Int64, _ folder: String, _ file: URL) -> ConnectedPreviews.Request {
        ConnectedPreviews.Request(id: id, folder: folder, kind: file.pathExtension.lowercased())
    }

    /// These photos' copies go to another app, or are being worked on: none is removed until Loupe quits.
    func useConnected(_ ids: [Int64]) {
        guard let library, !connectedFolders.isEmpty, let used = try? library.index.connected(among: ids), !used.isEmpty
        else { return }
        connectedInUse.formUnion(used)
        library.touchConnected(Array(used))
    }

    /// After downloads: keeps the copies within their limit.
    func trimConnectedCopies() {
        guard let library, !connectedFolders.isEmpty else { return }
        let inUse = connectedCopiesInUse
        Task { await library.trimConnectedCache(inUse: inUse) }
    }

    /// Connected cloud folders: what they have needn't be backed up again.
    var coveringFolders: [String] { connectedFolders.filter(\.folder.isCloud).map(\.id) }

    var connectedCopiesInUse: Set<Int64> {
        let open = [viewerPhotoID, slideshow?.show.currentID, slideshow?.show.nextID].compactMap(\.self)
        return connectedInUse.union(cloudDownloads.states.keys).union(open)
    }

    /// Copy to Library: downloads what is missing, then copies. `keeping`: Keep on This Mac, into "Photos/iPhone", or into
    /// `album`.
    func copyToLibrary(_ ids: [Int64], keeping: Bool = false) {
        Task { await copyToLibraryNow(ids, keeping: keeping) }
    }

    func copyToLibraryNow(_ ids: [Int64], keeping: Bool = false, into album: String? = nil) async {
        guard let library, let ids = try? library.index.connected(among: ids).sorted(), !ids.isEmpty else { return }
        do {
            try await withOriginals(of: ids) {
                let result = await library.copyToLibrary(ids, keeping: keeping, into: album)
                var parts: [String] = []
                if result.copied > 0 {
                    let folders = keeping ? Set(ids.compactMap { (try? library.index.photo(id: $0)).flatMap(connectedName) }) : []
                    let place = album.map(Self.folderTitle)
                        ?? (folders.count == 1 ? "\(LibrarySettings.photosFolderName) ▸ \(folders.first!)" : "the library")
                    parts.append("\(keeping ? "Saved" : "Copied") \(Self.photos(result.copied)) \(keeping ? "in" : "to") \(place).")
                }
                if result.skipped > 0 { parts.append("\(Self.photos(result.skipped)) \(result.skipped == 1 ? "was" : "were") in it already.") }
                if !parts.isEmpty { notifyBriefly(parts.joined(separator: " ")) }
                if let error = result.errors.values.first {
                    present(NamedError(errorDescription: "Couldn't copy \(Self.photos(result.errors.count)) to the library: "
                        + error.localizedDescription))
                }
            }
        } catch { present(error) }
    }

    private static func photos(_ n: Int) -> String { n == 1 ? "1 photo" : "\(n.formatted()) photos" }

    private struct NamedError: LocalizedError { var errorDescription: String? }

    // MARK: - Show in Finder

    /// Photos in connected folders and originals that are only in the cloud are shown in the cloud's folder.
    func showInFinder(_ versions: [VersionRecord], reveal: ([URL]) -> Void = { NSWorkspace.shared.activateFileViewerSelecting($0) }) async {
        guard let library else { return }
        var urls: [URL] = []
        for version in versions {
            if let url = await library.finderURL(of: version), FileManager.default.fileExists(atPath: url.path) { urls.append(url) }
        }
        guard urls.isEmpty else { return reveal(urls) }
        present(NamedError(errorDescription: "Finder can't show \(versions.count == 1 ? "this photo" : "these photos"): "
            + "the file wasn't found. If it is in a cloud folder, check that the cloud's app is running."))
    }

    /// Show in Nextcloud: the cloud's copy, also of a photo that is here.
    func showInCloud(_ versions: [VersionRecord], reveal: ([URL]) -> Void = { NSWorkspace.shared.activateFileViewerSelecting($0) }) async {
        guard let library else { return }
        let folder = uploadFolder.map(CloudUploader.recordedPath)
        var urls: [URL] = []
        for version in versions {
            if let url = await library.cloudURL(of: version, uploadFolder: folder), FileManager.default.fileExists(atPath: url.path) {
                urls.append(url)
            }
        }
        guard urls.isEmpty else { return reveal(urls) }
        present(NamedError(errorDescription: "\(cloudName) doesn't have \(versions.count == 1 ? "this photo" : "these photos") yet. "
            + "The backup copies new photos a moment after they arrive."))
    }

    // MARK: - What can't be done

    /// Why photos can't be moved, duplicated or deleted; nil if they can.
    nonisolated static func connectedRefusal(_ photos: [PhotoRecord]) -> String? {
        let connected = photos.filter { $0.connectedFolder != nil }
        guard !connected.isEmpty else { return nil }
        return (connected.count == photos.count
            ? (photos.count == 1 ? "This photo is" : "These photos are") : "Some of these photos are")
            + " in a connected folder, where Loupe changes nothing. Use Copy to Library first."
    }

    /// Says so and returns true if one of these photos is in a connected folder.
    func refusesConnected(_ photos: [PhotoRecord]) -> Bool {
        guard let reason = Self.connectedRefusal(photos) else { return false }
        present(NamedError(errorDescription: reason))
        return true
    }

    /// "iPhone": what to call the place a photo is in.
    func connectedName(of photo: PhotoRecord) -> String? {
        photo.connectedFolder.map { id in connectedFolders.first { $0.id == id }?.folder.name ?? "the connected folder" }
    }

    /// The SF Symbol of the icon of the connected folder a photo is in.
    func connectedSymbol(of photo: PhotoRecord) -> String {
        connectedFolders.first { $0.id == photo.connectedFolder }?.folder.symbol ?? ConnectedFolder.Icon.folder.symbol
    }
}
