import AVFoundation
import AppKit
import LoupeCore
import LoupeIndex
import LoupeMedia
import Observation
import SwiftUI

/// The viewer's state: the photo `AppModel.viewerPhotoID` names, its versions, the focused version and its image
/// or player. Database reads and image decodes run off the main thread; every result is checked against the
/// current photo and focused version before it is shown, so a late result never shows a different photo.
@MainActor @Observable final class PhotoViewerModel {
    struct Records: Sendable {
        var photo: PhotoRecord
        var versions: [VersionRecord]
        var metadata: PhotoMetadata
    }

    /// Full-size images decoded at window size, for the current photo and its neighbours only.
    private struct ImageKey: Hashable {
        var photoID: Int64
        var path: String
        var size: Int64
        var modified: Date
        var maxPixelSize: Int
        /// The photo's extra turn (`PhotoRecord.rotation`); a rotated photo is decoded again.
        var rotation: Int?
    }

    let app: AppModel
    private(set) var photoID: Int64?
    private(set) var records: Records? {
        // While the next photo loads, the title bar keeps the previous date rather than flashing empty.
        didSet { if let records { app.viewerPhoto = records.photo } }
    }
    /// The photo is no longer in the index.
    private(set) var isMissing = false
    private(set) var focusedVersion: VersionRecord?
    private(set) var image: CGImage?
    private(set) var imageFailed = false
    private(set) var player: AVPlayer?
    private(set) var actionEntries: [ActionMenuEntry] = []
    private(set) var isInCloud = false
    var showsInfo = false

    @ObservationIgnored weak var window: NSWindow?
    @ObservationIgnored weak var zoomView: ZoomScrollView?
    /// Bumped whenever the photo or the focused version changes; older results are dropped.
    @ObservationIgnored private var generation = 0
    /// The version the shown `image` belongs to.
    @ObservationIgnored private var imageVersionID: Int64?
    @ObservationIgnored private var fullResolutionRequested = false
    @ObservationIgnored private var recordsTask: Task<Void, Never>?
    @ObservationIgnored private var imageTask: Task<Void, Never>?
    @ObservationIgnored private var prefetchTasks: [Int64: Task<Void, Never>] = [:]
    @ObservationIgnored private var cachedRecords: [Int64: Records] = [:]
    @ObservationIgnored private var fullImages: [ImageKey: CGImage] = [:]
    /// Where the current photo was in the query order, for navigating after it disappeared.
    @ObservationIgnored private var lastIndex = 0
    @ObservationIgnored private var changeObserver: (any NSObjectProtocol)?
    @ObservationIgnored private var cloudObserver: (any NSObjectProtocol)?
    @ObservationIgnored private var downloadTask: Task<Void, Never>?

    init(app: AppModel) { self.app = app }

    // MARK: - Lifetime

    func start() {
        changeObserver = NotificationCenter.default.addObserver(forName: Library.didChange, object: nil, queue: .main) {
            [weak self] _ in
            MainActor.assumeIsolated { self?.reloadCurrent() }
        }
        cloudObserver = NotificationCenter.default.addObserver(
            forName: Library.cloudStateDidChange, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.loadCloudState() }
        }
        show(app.viewerPhotoID)
    }

    /// Releases the player, the images and all pending work.
    func stop() {
        if let changeObserver { NotificationCenter.default.removeObserver(changeObserver) }
        changeObserver = nil
        if let cloudObserver { NotificationCenter.default.removeObserver(cloudObserver) }
        cloudObserver = nil
        downloadTask?.cancel()
        recordsTask?.cancel()
        for task in prefetchTasks.values { task.cancel() }
        prefetchTasks = [:]
        focus(nil)
        cachedRecords = [:]
        fullImages = [:]
        records = nil
        photoID = nil
        app.viewerPhoto = nil
    }

    func close() { app.closeViewer() }

    // MARK: - Photo

    func show(_ id: Int64?) {
        guard let id, id != photoID else { return }
        photoID = id
        if let i = order().firstIndex(of: id) { lastIndex = i }
        recordsTask?.cancel()
        records = nil
        isMissing = false
        isInCloud = false
        downloadTask?.cancel()
        focus(nil)
        if let cached = cachedRecords[id] {
            apply(cached, keepFocus: false)
        } else {
            loadRecords(of: id, keepFocus: false)
        }
    }

    private func loadRecords(of id: Int64, keepFocus: Bool) {
        guard let index = app.library?.index else { return }
        recordsTask = Task { [weak self] in
            let loaded = await Self.readRecords(id, index: index)
            guard let self, !Task.isCancelled, self.photoID == id else { return }
            if let loaded {
                cachedRecords[id] = loaded
                apply(loaded, keepFocus: keepFocus)
            } else {
                records = nil
                isMissing = true
                focus(nil)
            }
        }
    }

    private func apply(_ loaded: Records, keepFocus: Bool) {
        let isNew = records == nil  // also if the library changed while it was being opened
        let sameOrientation = loaded.photo.rotation == records?.photo.rotation
        records = loaded
        isMissing = false
        loadCloudState()
        if keepFocus, sameOrientation, let current = focusedVersion, loaded.versions.contains(current) {
            rebuildActionEntries()
        } else if keepFocus, !sameOrientation, let current = focusedVersion,
            let rotated = loaded.versions.first(where: { $0.id == current.id })
        {
            focus(rotated)  // same version, turned (its width and height may have swapped)
        } else if keepFocus, let current = focusedVersion, current.isCloudOnly,
            let arrived = loaded.versions.first(where: { $0.path == current.path })
        {
            focus(arrived)  // its original is here now; the preview stays up until it is decoded
        } else {
            focus(loaded.versions.first(where: \.isDisplay) ?? loaded.versions.first)
        }
        prefetchNeighbours()
        if isNew {
            downloadOriginal(of: loaded.photo)
            if loaded.photo.connectedFolder != nil, let id = loaded.photo.id { app.library?.touchConnected([id]) }
        }
    }

    /// Opening a photo brings its original back, if it stays open for a moment. Going on to another photo doesn't stop it.
    private func downloadOriginal(of photo: PhotoRecord) {
        downloadTask?.cancel()
        guard let id = photo.id, photo.cloudID != nil else { return }
        let app = app
        downloadTask = Task {
            try? await Task.sleep(for: .milliseconds(500))
            guard !Task.isCancelled, app.viewerPhotoID == id else { return }
            app.cloudDownloads.download([id], first: true)
        }
    }

    /// The bar over the photo, and what to say if the original can't be had.
    var download: CloudDownloads.State? { photoID.flatMap { app.cloudDownloads.states[$0] } }
    var downloadProblem: String? {
        guard let records, records.photo.cloudID != nil else { return nil }
        return app.downloadProblem(of: records.photo)
    }

    /// The badge in the bottom bar and its help; nil without an upload folder, or for a photo that is only here. Its folder's
    /// icon for a photo in a connected folder.
    var cloudBadge: (symbol: String, help: String)? {
        if let records, let name = app.connectedName(of: records.photo) {
            return (app.connectedSymbol(of: records.photo), records.photo.cloudID != nil ? "In \(name) — showing a preview" : "In \(name) — a copy is on this Mac for now")
        }
        guard app.uploadFolder != nil, let records else { return nil }
        if records.photo.cloudID != nil { return ("icloud", "Only in \(app.cloudName) — showing a preview") }
        return isInCloud ? ("icloud.fill", "In \(app.cloudName), original on this Mac") : nil
    }

    /// Whether the cloud has the photo, read again for each photo and after each backup pass.
    private func loadCloudState() {
        guard let id = photoID, let library = app.library else { return isInCloud = false }
        let folder = app.uploadFolder.map(CloudUploader.recordedPath), covering = app.coveringFolders
        Task { [weak self] in
            let state = await Task.detached {
                try? library.index.cloudStates(ids: [id], folder: folder, covering: covering)[id]
            }.value
            guard let self, self.photoID == id else { return }
            isInCloud = state == .inCloud
        }
    }

    /// After a library change: re-reads the current photo; its image stays if the focused file didn't change.
    private func reloadCurrent() {
        for task in prefetchTasks.values { task.cancel() }
        prefetchTasks = [:]
        cachedRecords = [:]
        guard let id = photoID else { return }
        recordsTask?.cancel()
        loadRecords(of: id, keepFocus: true)
    }

    // MARK: - Focused version

    func focus(_ version: VersionRecord?) {
        let samePhoto = version != nil && version?.photoId == focusedVersion?.photoId
        generation += 1
        imageTask?.cancel()
        stopPlayer()
        fullResolutionRequested = false
        imageFailed = false
        focusedVersion = version
        app.viewerFocusedVersion = version
        // A still's zoom view reports its zoom (`zoomChanged`); anything else has none.
        if !isStill { app.viewerZoom = nil }
        rebuildActionEntries()
        // Within one photo the previous version stays up until the new one is decoded; another photo starts blank.
        if !samePhoto { setImage(nil, version: nil) }
        guard let version, let url = url(of: version) else { return }
        if Self.isMotion(version) {
            setImage(nil, version: nil)
            let player = AVPlayer(url: url)
            self.player = player
            player.play()
        } else {
            loadImage(version)
        }
    }

    var isStill: Bool { focusedVersion.map { !Self.isMotion($0) } ?? false }

    /// From the zoom view, for the toolbar's zoom slider; a zoom view being taken down doesn't count.
    func zoomChanged(_ zoom: ViewerZoom) {
        let zoom = isStill ? zoom : nil
        if app.viewerZoom != zoom { app.viewerZoom = zoom }
    }

    /// The focused version's full size, for the zoom geometry.
    var pixelSize: CGSize {
        if let v = focusedVersion, let w = v.pixelWidth, let h = v.pixelHeight, w > 0, h > 0 {
            return CGSize(width: w, height: h)
        }
        return image.map { CGSize(width: $0.width, height: $0.height) } ?? CGSize(width: 1, height: 1)
    }

    func url(of version: VersionRecord) -> URL? {
        app.library.map { version.url(in: $0.location.rootURL) }
    }

    private func setImage(_ image: CGImage?, version: Int64?) {
        self.image = image
        imageVersionID = version
    }

    private func stopPlayer() {
        player?.pause()
        player?.replaceCurrentItem(with: nil)
        player = nil
    }

    /// A video that is only in the cloud shows its preview, a still.
    private static func isMotion(_ version: VersionRecord) -> Bool {
        !version.isCloudOnly && (version.kind == .video || version.kind == .live)
    }

    /// Thumbnail first (instantly from the grid's memory cache when it has it), then the window-size decode.
    private func loadImage(_ version: VersionRecord, repairs: Bool = true) {
        guard let photo = records?.photo, let root = app.library?.location.rootURL else { return }
        let gen = generation
        let maxPixelSize = windowPixelSize()
        let (file, kind, rotation) = LibraryIndex.picture(of: version, in: photo, root: root)
        let url = file.url
        let key = Self.key(version, url: url, maxPixelSize: maxPixelSize, rotation: rotation)
        if let full = fullImages[key] {
            setImage(full, version: version.id)
            return
        }
        let loader = app.thumbnailLoader
        let thumbnails = app.library?.thumbnails
        if image == nil, let thumbnail = loader?.cached(file, rotation: rotation) {
            setImage(thumbnail, version: version.id)
        }
        imageTask = Task { [weak self] in
            if self?.image == nil {
                let thumbnail: CGImage?
                if let loader {
                    thumbnail = await loader.image(for: file, kind: kind, rotation: rotation)
                } else {
                    thumbnail = await thumbnails?.thumbnail(for: file, kind: kind, rotation: rotation)
                }
                guard let self, gen == self.generation, !Task.isCancelled else { return }
                if let thumbnail, self.image == nil { self.setImage(thumbnail, version: version.id) }
            }
            // While ←/→ is held, photos flash by on their thumbnails; only the one that stays gets decoded.
            try? await Task.sleep(for: .milliseconds(60))
            guard !Task.isCancelled else { return }
            let full = await Self.decode(url, maxPixelSize: maxPixelSize, rotation: rotation)
            guard let self, gen == self.generation, !Task.isCancelled else { return }
            if let full {
                fullImages[key] = full
                if !fullResolutionRequested { setImage(full, version: version.id) }
            } else if version.isCloudOnly, repairs, await app.repairPreview(of: version.photoId, onlyQuick: false) {
                if gen == generation, !Task.isCancelled { loadImage(version, repairs: false) }
            } else if gen == generation, imageVersionID != version.id {
                setImage(nil, version: nil)
                imageFailed = true
            }
        }
    }

    /// Zoomed beyond fit: decodes the focused version at its own size (once per focus), replacing the window-size image.
    func requestFullResolution() {
        guard !fullResolutionRequested, let version = focusedVersion, !version.isCloudOnly,
            !Self.isMotion(version), let url = url(of: version)
        else { return }
        let target = min(16384, max(version.pixelWidth ?? 16384, version.pixelHeight ?? 16384))
        guard target > windowPixelSize() else { return }
        fullResolutionRequested = true
        let gen = generation
        let rotation = photoRotation(of: version)
        imageTask?.cancel()
        imageTask = Task { [weak self] in
            let full = await Self.decode(url, maxPixelSize: target, rotation: rotation)
            guard let self, gen == self.generation, !Task.isCancelled, let full else { return }
            setImage(full, version: version.id)
        }
    }

    private func windowPixelSize() -> Int {
        guard let window = window ?? NSApp.keyWindow else { return 2048 }
        let size = window.frame.size
        return max(512, Int((max(size.width, size.height) * window.backingScaleFactor).rounded()))
    }

    /// The extra turn of the photo `version` belongs to; the same for all its versions.
    private func photoRotation(of version: VersionRecord) -> Int? {
        records?.photo.id == version.photoId ? records?.photo.rotation : nil
    }

    private static func key(_ version: VersionRecord, url: URL, maxPixelSize: Int, rotation: Int?) -> ImageKey {
        ImageKey(photoID: version.photoId, path: url.path, size: version.size, modified: version.modified,
                 maxPixelSize: maxPixelSize, rotation: rotation)
    }

    // MARK: - Neighbours

    private func order() -> [Int64] { app.photoSections.flatMap(\.photoIDs) }

    /// Loads the previous and next photos' records and window-size images; everything else is released.
    private func prefetchNeighbours() {
        guard let id = photoID, let library = app.library else { return }
        let order = order()
        guard let i = order.firstIndex(of: id) else { return }
        let neighbours = [i - 1, i + 1].filter(order.indices.contains).map { order[$0] }
        let keep = Set(neighbours + [id])
        cachedRecords = cachedRecords.filter { keep.contains($0.key) }
        fullImages = fullImages.filter { keep.contains($0.key.photoID) }
        for (nid, task) in prefetchTasks where !keep.contains(nid) { task.cancel() }
        prefetchTasks = prefetchTasks.filter { keep.contains($0.key) }

        let maxPixelSize = windowPixelSize()
        let index = library.index, root = library.location.rootURL
        for nid in neighbours where prefetchTasks[nid] == nil {
            prefetchTasks[nid] = Task(priority: .utility) { [weak self] in
                // Skip neighbours of photos that are only flashed past.
                try? await Task.sleep(for: .milliseconds(150))
                guard !Task.isCancelled else { return }
                var loaded = self?.cachedRecords[nid]
                if loaded == nil {
                    loaded = await Self.readRecords(nid, index: index)
                    guard let self, !Task.isCancelled, let loaded else { return }
                    cachedRecords[nid] = loaded
                }
                guard let loaded, let display = loaded.versions.first(where: \.isDisplay) ?? loaded.versions.first,
                    !Self.isMotion(display)
                else { return }
                let (file, _, rotation) = LibraryIndex.picture(of: display, in: loaded.photo, root: root)
                let url = file.url
                let key = Self.key(display, url: url, maxPixelSize: maxPixelSize, rotation: rotation)
                guard self?.fullImages[key] == nil else { return }
                let full = await Self.decode(url, maxPixelSize: maxPixelSize, rotation: rotation)
                guard let self, !Task.isCancelled, let full else { return }
                fullImages[key] = full
            }
        }
    }

    // MARK: - Navigation

    func navigate(_ delta: Int) {
        let order = order()
        guard !order.isEmpty else { return }
        let target: Int
        if let i = photoID.flatMap(order.firstIndex(of:)) {
            target = i + delta
        } else {
            // The photo left the query; `lastIndex` now holds the photo after it.
            target = delta > 0 ? lastIndex : lastIndex - 1
        }
        guard order.indices.contains(target) else { return NSSound.beep() }
        app.viewerPhotoID = order[target]
    }

    // MARK: - Keys

    /// `characters` as in `NSEvent.charactersIgnoringModifiers`. Returns false for keys the viewer doesn't use.
    func handleKey(characters: String, modifiers: NSEvent.ModifierFlags) -> Bool {
        guard let command = KeyCommand.from(characters: characters, modifiers: modifiers) else { return false }
        switch command {
        case .rate(let n): rate(n)
        case .toggleFavorite: toggleFavorite()
        case .edit: performShortcut("e")
        case .trash: trash()
        case .toggleViewer, .closeViewer: close()
        case .previous: navigate(-1)
        case .next: navigate(1)
        case .zoomIn: if isStill { zoomView?.zoom(by: ViewerZoom.step) }
        case .zoomOut: if isStill { zoomView?.zoom(by: 1 / ViewerZoom.step) }
        }
        return true
    }

    // MARK: - Metadata, trash and actions

    func rate(_ rating: Int) {
        change(.setRating(rating)) {
            $0.photo.rating = rating
            $0.metadata.rating = rating
        }
    }

    func toggleFavorite() {
        guard let records else { return }
        let favorite = ActionBar.favoriteValue(after: [records.photo.isFavorite])
        change(.setFavorite(favorite)) {
            $0.photo.isFavorite = favorite
            $0.metadata.isFavorite = favorite
        }
    }

    /// Shows the change at once; the reload after `Library.didChange` confirms or reverts it.
    private func change(_ change: MetadataChange, _ update: (inout Records) -> Void) {
        guard let id = photoID, var updated = records, let library = app.library else { return }
        update(&updated)
        records = updated
        cachedRecords[id] = updated
        let app = app
        Task {
            let errors = await library.apply([change], to: [id])
            if let error = errors[id] { app.present(error) }
        }
    }

    /// The grid's context menu for the shown photo; Hide and Delete then move on to the next photo.
    func contextMenu() -> NSMenu? {
        guard let id = photoID, let records, let version = focusedVersion else { return nil }
        return PhotoContextMenu.make(
            ids: [id], photos: [records.photo], shown: [version],
            actions: [actionEntries], model: app,
            run: { [weak self] in self?.run($0) }, trash: { [weak self] in self?.trash() },
            setHidden: { [weak self] hidden in self?.setHidden(hidden) })
    }

    /// Hides (or shows again) the shown photo; if it leaves the list, the next photo is shown.
    func setHidden(_ hidden: Bool) {
        guard let id = photoID, let library = app.library else { return }
        let order = order()
        Task { [weak self] in
            let errors = await library.apply([.setHidden(hidden)], to: [id])
            guard let self else { return }
            if let error = errors[id] { return self.app.present(error) }
            guard self.app.viewerPhotoID == id, (self.app.query.scope == .hidden) != hidden else { return }
            self.moveOn(from: id, gone: [id], order: order)
        }
    }

    private func moveOn(from id: Int64, gone: Set<Int64>, order: [Int64]) {
        let i = order.firstIndex(of: id) ?? 0
        let next = order[min(i + 1, order.count)...].first { !gone.contains($0) }
            ?? order[..<min(i, order.count)].last { !gone.contains($0) }
        if let next { app.viewerPhotoID = next } else { app.closeViewer() }
    }

    /// The grid's confirmation and trash flow; afterwards the next photo (or the previous one) is shown.
    func trash() {
        guard let id = photoID, let library = app.library, let window else { return }
        let order = order()
        PhotoGridController.confirmTrash([id], library: library, window: window, model: app) { [weak self] trashed in
            guard let self, trashed.contains(id), self.app.viewerPhotoID == id else { return }
            self.moveOn(from: id, gone: Set(trashed), order: order)
        }
    }

    /// The shown photo as the viewer draws it, for its flight back to the grid; without an image (a video, a photo
    /// still loading) the viewer only fades.
    func flightBack() -> ViewerFlight? {
        guard ViewerFlight.isEnabled, let id = photoID else { return nil }
        if isStill, let image, let rect = zoomView?.imageFlightRect {
            return ViewerFlight(photoID: id, image: image, from: rect)
        }
        return ViewerFlight(photoID: id, image: nil, from: .zero)
    }

    func showInFinder() {
        guard let version = focusedVersion else { return }
        let app = app
        Task { await app.showInFinder([version]) }
    }

    func rebuildActionEntries() {
        guard let records, let photoID = records.photo.id, let version = focusedVersion, let root = app.library?.location.rootURL
        else {
            actionEntries = []
            return
        }
        let selection = ActionSelection(
            photos: [records.photo], versions: [photoID: records.versions], focusedVersion: version, root: root)
        actionEntries = app.actionEntries(for: selection).flatMap { $0 }
    }

    func run(_ perform: @escaping ActionPerform) {
        let app = app
        Task { [weak self] in
            do { try await perform(app) } catch { app.present(error) }
            // Entries can show state the action changed (e.g. Share's "Remove Location" checkmark).
            self?.rebuildActionEntries()
        }
    }

    private func performShortcut(_ key: Character) {
        guard let entry = actionEntries.first(where: { $0.shortcut == key && $0.isEnabled }), let perform = entry.perform
        else { return }
        run(perform)
    }

    // MARK: - Off the main thread

    @concurrent nonisolated private static func readRecords(_ id: Int64, index: LibraryIndex) async -> Records? {
        guard !Task.isCancelled, let photo = try? index.photo(id: id), let versions = try? index.versions(ofPhoto: id),
            !versions.isEmpty
        else { return nil }
        return Records(photo: photo, versions: versions, metadata: (try? index.metadata(ofPhoto: id)) ?? PhotoMetadata())
    }

    @concurrent nonisolated private static func decode(_ url: URL, maxPixelSize: Int, rotation: Int?) async -> CGImage? {
        guard !Task.isCancelled else { return nil }
        return ImageLoader.image(at: url, maxPixelSize: maxPixelSize, rotation: rotation)
    }
}

typealias ActionPerform = @MainActor (any ActionContext) async throws -> Void

/// The full-size viewer, shown over the grid while `AppModel.viewerPhotoID` is set.
struct PhotoViewer: View {
    var model: AppModel
    // `@State` is a macro whose plugin ships only with Xcode; see SettingsView.
    private let viewer: State<PhotoViewerModel>
    /// The photo flying in from its grid tile as the viewer opens; nil once it has landed (or without a tile).
    private let flight: State<ViewerFlight?>
    /// The viewer has faded in (at once under Reduce Motion).
    private let isShown: State<Bool>
    /// The photo area in global coordinates, where the flying photo lands.
    private let contentFrame: State<CGRect?>
    @Environment(\.displayScale) private var displayScale

    init(model: AppModel) {
        self.model = model
        viewer = State(initialValue: PhotoViewerModel(app: model))
        let animated = ViewerFlight.isEnabled
        flight = State(initialValue: animated ? model.takeViewerOpening(for: model.viewerPhotoID) : nil)
        isShown = State(initialValue: !animated)
        contentFrame = State(initialValue: nil)
    }

    var body: some View {
        let viewer = viewer.wrappedValue
        HStack(spacing: 0) {
            VStack(spacing: 0) {
                ViewerContent(viewer: viewer)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .opacity(flight.wrappedValue == nil ? 1 : 0)
                    .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: {
                        contentFrame.wrappedValue = $0
                        reveal()
                    }
                Divider()
                ViewerBottomBar(viewer: viewer)
            }
            if viewer.showsInfo, let photoID = viewer.photoID {
                Divider()
                InfoPanel(model: model, photoID: photoID, versionID: viewer.focusedVersion?.id)
                    .frame(width: 300)
            }
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .opacity(isShown.wrappedValue ? 1 : 0)
        .overlay {
            if let flight = flight.wrappedValue, let image = flight.image {
                let rect = isShown.wrappedValue ? landingRect(image) : flight.from
                FlightImage(
                    image: image, rect: rect,
                    cornerRadius: isShown.wrappedValue ? 0 : PhotoCellView.cornerRadius(for: flight.from))
            }
        }
        .background(ViewerKeyCatcher(viewer: viewer))
        .onAppear {
            viewer.start()
            // Weak: the model outlives the viewer and must not keep it alive.
            model.viewerSnapshot = { [weak viewer = viewer] in viewer?.flightBack() }
            model.zoomViewer = { [weak viewer = viewer] in viewer?.zoomView?.zoom(to: $0) }
        }
        .task {
            // Normally the first geometry change reveals the viewer; this is a backstop.
            try? await Task.sleep(for: .milliseconds(50))
            reveal()
        }
        .onChange(of: model.viewerPhotoID) { _, id in viewer.show(id) }
        .onChange(of: model.cloudFolders) { viewer.rebuildActionEntries() }  // Share lists them
        .onChange(of: model.nextcloud.links) { viewer.rebuildActionEntries() }  // and these
        .onChange(of: model.nextcloud.account) { viewer.rebuildActionEntries() }
        .onChange(of: model.nextcloud.privateFolder) { viewer.rebuildActionEntries() }
        .onChange(of: model.slideshow == nil) { _, ended in if !ended { viewer.player?.pause() } }  // no sound behind it
        .onDisappear {
            model.viewerSnapshot = nil
            model.zoomViewer = nil
            viewer.stop()
        }
    }

    /// Fades the viewer in while the photo flies from its tile to where the viewer draws it.
    private func reveal() {
        guard !isShown.wrappedValue else { return }
        withAnimation(ViewerFlight.animation) {
            isShown.wrappedValue = true
        } completion: {
            flight.wrappedValue = nil
        }
    }

    /// Where the viewer will draw the photo: at fit in the photo area. Until its size is known, the thumbnail's
    /// shape stands in (without the 100 % limit).
    private func landingRect(_ thumbnail: CGImage) -> CGRect {
        guard let area = contentFrame.wrappedValue else { return flight.wrappedValue?.from ?? .zero }
        let viewer = viewer.wrappedValue
        if viewer.focusedVersion != nil { return ViewerFlight.fitRect(pixelSize: viewer.pixelSize, in: area, scale: displayScale) }
        let huge = 1_000_000 / CGFloat(max(thumbnail.width, thumbnail.height, 1))
        let size = CGSize(width: CGFloat(thumbnail.width) * huge, height: CGFloat(thumbnail.height) * huge)
        return ViewerFlight.fitRect(pixelSize: size, in: area, scale: displayScale)
    }
}

private struct ViewerContent: View {
    var viewer: PhotoViewerModel
    @Environment(\.displayScale) private var displayScale

    var body: some View {
        ZStack {
            if let player = viewer.player {
                VideoPlayerView(player: player)
            } else if viewer.isStill {
                ZoomableImageView(
                    image: viewer.image, pixelSize: viewer.pixelSize,
                    content: AnyHashable(viewer.focusedVersion?.id), viewer: viewer)
                if viewer.imageFailed {
                    ContentUnavailableView("Can't Display This File", systemImage: "exclamationmark.triangle")
                }
            } else if viewer.isMissing {
                ContentUnavailableView("Photo Unavailable", systemImage: "photo")
            }
        }
        .overlay { GeometryReader { downloadBar(in: $0.size) } }
        .overlay(alignment: .bottom) {
            if viewer.download == nil, let problem = viewer.downloadProblem {
                Text(problem)
                    .font(.callout)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(.regularMaterial, in: Capsule())
                    .padding(.bottom, 16)
            }
        }
    }

    /// Along the bottom of the picture, where it is when it fits.
    @ViewBuilder private func downloadBar(in area: CGSize) -> some View {
        if let download = viewer.download {
            let photo = ViewerFlight.fitRect(
                pixelSize: viewer.pixelSize, in: CGRect(origin: .zero, size: area), scale: displayScale)
            let bar = DownloadBarLayer.frame(in: photo)
            DownloadBar(state: download)
                .frame(width: bar.width, height: bar.height)
                .position(x: bar.midX, y: bar.midY - 6)
                .allowsHitTesting(false)
        }
    }
}

private struct ViewerBottomBar: View {
    var viewer: PhotoViewerModel

    var body: some View {
        VStack(spacing: 8) {
            if let versions = viewer.records?.versions, versions.count > 1 {
                VersionStrip(viewer: viewer)
            }
            HStack(spacing: 10) {
                Button { viewer.close() } label: { Image(systemName: "xmark") }
                    .buttonStyle(.borderless)
                    .help("Close (Esc)")
                Text(viewer.records?.photo.stem ?? "")
                    .lineLimit(1)
                    .truncationMode(.middle)
                if let rating = viewer.records?.photo.rating, rating > 0 {
                    Text(String(repeating: "★", count: rating)).foregroundStyle(.secondary)
                }
                if viewer.records?.photo.isFavorite == true {
                    Image(systemName: "heart.fill").foregroundStyle(.secondary)
                }
                if let badge = viewer.cloudBadge {
                    Image(systemName: badge.symbol)
                        .foregroundStyle(.secondary)
                        .help(badge.help)
                        .accessibilityLabel(badge.help)
                }
                Spacer(minLength: 10)
                ForEach(viewer.actionEntries) { entry in
                    ActionEntryView(entry: entry, run: viewer.run).fixedSize()
                }
                Button("Show in Finder", systemImage: "folder") { viewer.showInFinder() }
                    .disabled(viewer.focusedVersion == nil)
                Toggle(isOn: Binding(get: { viewer.showsInfo }, set: { viewer.showsInfo = $0 })) {
                    Image(systemName: "info.circle")
                }
                .toggleStyle(.button)
                .help("Info")
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }
}

/// A registry action entry as a button, a menu, or (with a default action and choices, like Edit) a split button.
struct ActionEntryView: View {
    let entry: ActionMenuEntry
    let run: (@escaping ActionPerform) -> Void

    var body: some View {
        if entry.children.isEmpty {
            Button {
                if let perform = entry.perform { run(perform) }
            } label: { label }
                .disabled(!entry.isEnabled)
        } else if let perform = entry.perform {
            Menu {
                ActionEntryList(entries: entry.children, run: run)
            } label: { label } primaryAction: { run(perform) }
                .disabled(!entry.isEnabled)
        } else {
            Menu {
                ActionEntryList(entries: entry.children, run: run)
            } label: { label }
                .disabled(!entry.isEnabled)
        }
    }

    @ViewBuilder private var label: some View {
        if let symbol = entry.systemImage {
            Label(entry.title, systemImage: symbol)
        } else {
            Text(entry.title)
        }
    }
}

private struct ActionEntryList: View {
    let entries: [ActionMenuEntry]
    let run: (@escaping ActionPerform) -> Void

    var body: some View {
        ForEach(entries) { ActionEntryView(entry: $0, run: run) }
    }
}

/// Routes the viewer's keys, whichever view inside it (the player, a button) is first responder.
/// It takes first responder from the grid when the viewer opens; the grid takes it back when the viewer closes.
private struct ViewerKeyCatcher: NSViewRepresentable {
    let viewer: PhotoViewerModel

    func makeNSView(context: Context) -> ViewerKeyView {
        let view = ViewerKeyView()
        view.viewer = viewer
        return view
    }

    func updateNSView(_ view: ViewerKeyView, context: Context) {}

    static func dismantleNSView(_ view: ViewerKeyView, coordinator: ()) {
        view.stopMonitoring()
    }
}

private final class ViewerKeyView: NSView {
    weak var viewer: PhotoViewerModel?
    private var monitor: Any?

    override var acceptsFirstResponder: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        stopMonitoring()
        guard let window else { return }
        viewer?.window = window
        window.makeFirstResponder(self)
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            let characters = event.charactersIgnoringModifiers ?? "", modifiers = event.modifierFlags
            let eventWindow = event.window.map(ObjectIdentifier.init)
            let handled = MainActor.assumeIsolated {
                // Not for other windows, sheets and alerts, or text fields (the search field).
                guard let self, let window = self.window, eventWindow == ObjectIdentifier(window),
                    window.attachedSheet == nil, !(window.firstResponder is NSText), let viewer = self.viewer
                else { return false }
                return viewer.handleKey(characters: characters, modifiers: modifiers)
            }
            return handled ? nil : event
        }
    }

    func stopMonitoring() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
    }
}
