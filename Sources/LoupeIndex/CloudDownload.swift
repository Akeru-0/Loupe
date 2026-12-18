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
