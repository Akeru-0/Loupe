import Foundation
import LoupeCore

public enum CloudOriginalError: LocalizedError, Equatable {
    /// The cloud's folder isn't there, or it didn't deliver the file.
    case unavailable
    /// The cloud's copy isn't the file that was recorded.
    case changed(String)
    case noSpace
    /// A file of that name is in the library already.
    case nameTaken(String)
    /// The work needs the original.
    case notOnThisMac(String)

    public var errorDescription: String? {
        switch self {
        case .unavailable: "The original can't be downloaded right now."
        case .changed(let name): "\(name) was changed in the cloud, so it isn't the original any more. It wasn't downloaded."
        case .noSpace: "There isn't enough free space on this Mac to download the original."
        case .nameTaken(let name): "\(name) is in the library already."
        case .notOnThisMac(let name): "The original of \(name) isn't on this Mac. Download it first."
        }
    }
}

/// The cloud's copies that are being downloaded now. A move in the library leaves them where they are.
final class CloudCopiesInUse: @unchecked Sendable {
    private let lock = NSLock()
    private var counts: [String: Int] = [:]

    private static func key(_ folder: String, _ cloudPath: String) -> String {
        folder + "\u{0}" + CloudUploadPass.key(cloudPath)
    }

    func begin(_ files: [(folder: String, cloudPath: String)]) {
        lock.withLock { for file in files { counts[Self.key(file.folder, file.cloudPath), default: 0] += 1 } }
    }

    func end(_ files: [(folder: String, cloudPath: String)]) {
        lock.withLock {
            for file in files {
                let key = Self.key(file.folder, file.cloudPath)
                counts[key] = (counts[key] ?? 1) > 1 ? counts[key]! - 1 : nil
            }
        }
    }

    func contains(_ folder: String, _ cloudPath: String) -> Bool { lock.withLock { counts[Self.key(folder, cloudPath)] != nil } }
}

/// How far a photo's download is, by bytes over all its files. The fraction is nil as long as the cloud doesn't say how
/// much of the current file is here.
struct CloudDownloadBytes {
    let sizes: [Int64]
    private(set) var done = 0
    private var current: Double?

    init(sizes: [Int64]) { self.sizes = sizes }

    mutating func report(_ fraction: Double) { current = max(current ?? 0, min(max(fraction, 0), 1)) }

    mutating func fileDone() {
        done += 1
        current = nil
    }

    var fraction: Double? {
        let total = sizes.reduce(0, +)
        guard done < sizes.count else { return 1 }
        guard total > 0, let current else { return nil }
        return (Double(sizes.prefix(done).reduce(0, +)) + Double(sizes[done]) * current) / Double(total)
    }
}
