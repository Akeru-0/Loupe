import Foundation

/// What the cloud work is doing, one line per event, for Cloud Activity. The work hands each line to a sink and goes on:
/// nothing is awaited, and nothing it does depends on the line. Paths are relative to the library or the upload folder;
/// file contents are never logged. `none` drops everything, without even making the message.
public struct CloudActivity: Sendable {
    public enum Level: String, Sendable, CaseIterable, Codable {
        case info, success, warning, error
    }

    public enum Category: String, Sendable, CaseIterable, Codable {
        case upload, confirm, download, remove, putBack, move, album, retry, network

        /// As the log shows it, in capitals.
        public var label: String {
            switch self {
            case .putBack: "PUT BACK"
            default: rawValue.uppercased()
            }
        }
    }

    public struct Event: Sendable, Equatable {
        public var date: Date
        public var level: Level
        public var category: Category
        public var message: String

        public init(date: Date = Date(), level: Level, category: Category, message: String) {
            (self.date, self.level, self.category, self.message) = (date, level, category, message)
        }
    }

    private let sink: (@Sendable (Event) -> Void)?

    public static let none = CloudActivity(sink: nil)

    /// `sink` is called on the thread of the work: it must be quick and must not block.
    public init(_ sink: @escaping @Sendable (Event) -> Void) { self.sink = sink }

    private init(sink: (@Sendable (Event) -> Void)?) { self.sink = sink }

    public func info(_ category: Category, _ message: @autoclosure () -> String) { emit(.info, category, message) }
    public func success(_ category: Category, _ message: @autoclosure () -> String) { emit(.success, category, message) }
    public func warning(_ category: Category, _ message: @autoclosure () -> String) { emit(.warning, category, message) }
    public func error(_ category: Category, _ message: @autoclosure () -> String) { emit(.error, category, message) }

    private func emit(_ level: Level, _ category: Category, _ message: () -> String) {
        guard let sink else { return }
        sink(Event(level: level, category: category, message: message()))
    }

    /// "2.4 MB".
    public static func size(_ bytes: Int64) -> String { ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file) }

    /// "1 file", "12 files".
    public static func count(_ n: Int, _ word: String) -> String { n == 1 ? "1 \(word)" : "\(n.formatted()) \(word)s" }
}
