import Foundation

/// What a cloud upload asks about the folder it copies to. Tests use a fake one.
public protocol CloudProvider: Sendable {
    /// Whether the folder's own app reports uploads and can make files online-only. Not so for a NAS or plain folder.
    func tracksUploads(_ folder: URL) -> Bool
    func isUploaded(_ file: URL) -> Bool
    /// Makes the file online-only: its space is freed, and reading it downloads it again.
    func evict(_ file: URL) throws
    /// Free bytes on the folder's volume; nil if the volume doesn't say.
    func freeSpace(at folder: URL) -> Int64?
}

/// iCloud Drive and File Provider folders (Nextcloud, Proton Drive, Dropbox…), as macOS reports them.
public struct SystemCloudProvider: CloudProvider {
    public init() {}

    public func tracksUploads(_ folder: URL) -> Bool { values(folder, .isUbiquitousItemKey)?.isUbiquitousItem == true }

    /// An upload error doesn't count either way: iCloud reports one for a moment after every copy.
    public func isUploaded(_ file: URL) -> Bool {
        values(file, .ubiquitousItemIsUploadedKey)?.ubiquitousItemIsUploaded == true
    }

    public func evict(_ file: URL) throws { try FileManager.default.evictUbiquitousItem(at: file) }

    public func freeSpace(at folder: URL) -> Int64? {
        values(folder, .volumeAvailableCapacityKey)?.volumeAvailableCapacity.map(Int64.init)
    }

    /// A URL keeps the values it has read, so each question uses a new one.
    private func values(_ url: URL, _ key: URLResourceKey) -> URLResourceValues? {
        try? URL(fileURLWithPath: url.path).resourceValues(forKeys: [key])
    }
}
