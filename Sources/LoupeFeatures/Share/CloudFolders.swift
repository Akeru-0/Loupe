import Foundation

/// A folder Share copies photos to, with its own settings: usually one a cloud's app uploads, but any folder works.
public struct CloudFolder: Codable, Equatable, Identifiable, Sendable {
    /// The raw values are the share exporters' ids.
    public enum Size: String, Codable, CaseIterable, Sendable { case original, hq, small

        public var title: String {
            switch self {
            case .original: "Original"
            case .hq: "High Quality"
            case .small: "Small"
            }
        }
    }

    public var path: String
    public var name: String
    public var size: Size
    public var removeLocation: Bool
    public var id: String { path }

    /// The name to show: the default one while the user's is blank.
    public var title: String {
        name.allSatisfy(\.isWhitespace) ? CloudFolders.defaultName(for: URL(fileURLWithPath: path)) : name
    }
}

/// The saved cloud folders, shared by all libraries.
public enum CloudFolders {
    static let key = "share.cloudFolders"

    private struct Saved: Codable {
        var folders: [CloudFolder] = []
        /// Folders taken off the list, so adding one again brings its settings back.
        var removed: [CloudFolder] = []
        /// The settings last chosen for any folder; a new one starts with them.
        var size = CloudFolder.Size.original
        var removeLocation = true
    }

    /// In the order added.
    public static func all(in store: any PreferenceStore) -> [CloudFolder] { load(from: store).folders }

    /// A folder already listed stays as it is.
    @discardableResult public static func add(_ url: URL, in store: any PreferenceStore) -> CloudFolder {
        var saved = load(from: store)
        let path = url.path
        if let listed = saved.folders.first(where: { $0.path == path }) { return listed }
        let folder = saved.removed.first { $0.path == path }
            ?? CloudFolder(path: path, name: defaultName(for: url), size: saved.size, removeLocation: saved.removeLocation)
        saved.removed.removeAll { $0.path == path }
        saved.folders.append(folder)
        save(saved, in: store)
        return folder
    }

    public static func update(_ folder: CloudFolder, in store: any PreferenceStore) {
        var saved = load(from: store)
        guard let i = saved.folders.firstIndex(where: { $0.path == folder.path }) else { return }
        if saved.folders[i].size != folder.size { saved.size = folder.size }
        if saved.folders[i].removeLocation != folder.removeLocation { saved.removeLocation = folder.removeLocation }
        saved.folders[i] = folder
        save(saved, in: store)
    }

    /// Takes the folder off the list; nothing on disk changes.
    public static func remove(_ folder: CloudFolder, in store: any PreferenceStore) {
        var saved = load(from: store)
        guard let i = saved.folders.firstIndex(where: { $0.path == folder.path }) else { return }
        saved.removed.append(saved.folders.remove(at: i))
        save(saved, in: store)
    }

    /// "Nextcloud ▸ Photos" for a folder in a cloud, otherwise the folder's own name.
    public static func defaultName(for url: URL) -> String {
        let parts = url.pathComponents
        let cloud: String, top: Int
        if let i = parts.firstIndex(of: "CloudStorage"), i + 1 < parts.count {
            // macOS names these "<app>-<account>".
            let app = String(parts[i + 1].prefix { $0 != "-" })
            cloud = ["ProtonDrive": "Proton Drive", "GoogleDrive": "Google Drive"][app] ?? app
            top = i + 1
        } else if let i = parts.firstIndex(of: "com~apple~CloudDocs") {
            cloud = "iCloud Drive"
            top = i
        } else {
            return url.lastPathComponent
        }
        return top == parts.count - 1 ? cloud : "\(cloud) ▸ \(url.lastPathComponent)"
    }

    private static func load(from store: any PreferenceStore) -> Saved {
        store.string(forKey: key).flatMap { try? JSONDecoder().decode(Saved.self, from: Data($0.utf8)) } ?? Saved()
    }

    private static func save(_ saved: Saved, in store: any PreferenceStore) {
        guard let data = try? JSONEncoder().encode(saved) else { return }
        store.set(String(decoding: data, as: UTF8.self), forKey: key)
    }
}
