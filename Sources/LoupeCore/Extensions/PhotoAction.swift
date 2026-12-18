import Foundation

/// What an action is invoked on: the selected photos and (optionally) the focused version.
public struct ActionSelection: Sendable {
    public var photos: [PhotoRecord]
    public var versions: [Int64: [VersionRecord]]
    public var focusedVersion: VersionRecord?
    public var root: URL

    public init(photos: [PhotoRecord], versions: [Int64: [VersionRecord]], focusedVersion: VersionRecord? = nil, root: URL) {
        self.photos = photos
        self.versions = versions
        self.focusedVersion = focusedVersion
        self.root = root
    }

    /// The focused version if set, otherwise each photo's display version, with its photo.
    public func targets() -> [(url: URL, photo: PhotoRecord?, version: VersionRecord)] {
        if let focusedVersion {
            let photo = photos.first(where: { $0.id == focusedVersion.photoId }) ?? photos.first
            return [(focusedVersion.url(in: root), photo, focusedVersion)]
        }
        return photos.compactMap { photo in
            guard let id = photo.id, let display = versions[id]?.first(where: \.isDisplay) else { return nil }
            return (display.url(in: root), photo, display)
        }
    }

    public func targetFiles() -> [URL] { targets().map(\.url) }
}

/// What protects a share link. Never stored.
public struct LinkPassword: Sendable {
    public var password: String
    public var endDate: Date?

    public init(password: String, endDate: Date?) {
        self.password = password
        self.endDate = endDate
    }
}

/// Services the app offers to actions.
@MainActor public protocol ActionContext: AnyObject {
    func share(_ urls: [URL])
    func log(_ message: String)
    func present(_ error: any Error)
    func chooseApplication() async -> URL?
    /// The open library's folder, which cloud folders must stay out of.
    var libraryRoot: URL? { get }
    /// Asks for a folder and adds it to Share's cloud folders.
    func addCloudFolder() async
    func confirm(_ question: String, detail: String, button: String) async -> Bool
    /// The index of the button that was clicked; the first is the default one. Nil if cancelled.
    func choose(_ question: String, detail: String, buttons: [String]) async -> Int?
    /// Asks for a link's password, and an end date: optional, or at most `maxDays` away if given. `problem` is why the
    /// last answer wasn't accepted. Nil if cancelled.
    func askLinkPassword(maxDays: Int?, problem: String?) async -> LinkPassword?
    /// Puts links on the clipboard and shows `notice`. They are not logged.
    func copyLink(_ text: String, notice: String)
    /// Shows a message for a few seconds.
    func notifyBriefly(_ message: String)
    /// An action saved other settings for a cloud folder.
    func cloudFoldersChanged()
    /// Opens Settings ▸ Sharing.
    func showSharingSettings()
}

public struct ActionMenuEntry: Identifiable {
    public var id: String
    public var title: String
    public var systemImage: String?
    public var shortcut: Character?
    public var isEnabled: Bool
    public var children: [ActionMenuEntry]
    public var perform: (@MainActor (any ActionContext) async throws -> Void)?

    public init(
        id: String, title: String, systemImage: String? = nil, shortcut: Character? = nil, isEnabled: Bool = true,
        children: [ActionMenuEntry] = [], perform: (@MainActor (any ActionContext) async throws -> Void)? = nil
    ) {
        self.id = id
        self.title = title
        self.systemImage = systemImage
        self.shortcut = shortcut
        self.isEnabled = isEnabled
        self.children = children
        self.perform = perform
    }
}

public protocol PhotoAction: Sendable {
    var id: String { get }
    @MainActor func entries(for selection: ActionSelection) -> [ActionMenuEntry]
}
