import Foundation
import LoupeIndex
import Observation

/// Cloud Activity's file: `cloud.log`, and the one before it as `cloud.1.log` once it reaches `maxBytes`. Only the
/// recorder's queue uses it. A file that can't be written is given up on quietly: logging never changes what happens.
final class CloudLogFile {
    static let name = "cloud.log"
    static let previousName = "cloud.1.log"

    let directory: URL
    let maxBytes: Int64
    private var handle: FileHandle?
    private var size: Int64 = 0

    init(directory: URL, maxBytes: Int64 = 5_000_000) {
        self.directory = directory
        self.maxBytes = maxBytes
    }

    var url: URL { directory.appendingPathComponent(Self.name) }

    /// One call per batch. A file deleted meanwhile (a cleaning app) is made again, with its folder.
    func append(_ text: String) {
        let data = Data(text.utf8)
        if handle != nil, !FileManager.default.fileExists(atPath: url.path) {
            try? handle?.close()
            handle = nil
        }
        if handle == nil { open() }
        if size > 0, size + Int64(data.count) > maxBytes { rotate() }
        guard let handle else { return }
        do {
            try handle.write(contentsOf: data)
            size += Int64(data.count)
        } catch {
            try? handle.close()
            self.handle = nil
        }
    }

    private func open() {
        let fm = FileManager.default
        try? fm.createDirectory(at: directory, withIntermediateDirectories: true)
        if !fm.fileExists(atPath: url.path) { fm.createFile(atPath: url.path, contents: nil) }
        handle = try? FileHandle(forWritingTo: url)
        size = (try? handle?.seekToEnd()).flatMap { Int64(exactly: $0) } ?? 0
    }

    /// Two files are kept: the older one goes.
    private func rotate() {
        try? handle?.close()
        handle = nil
        let previous = directory.appendingPathComponent(Self.previousName)
        try? FileManager.default.removeItem(at: previous)
        try? FileManager.default.moveItem(at: url, to: previous)
        open()
    }
}

/// Takes Cloud Activity's events from any thread and hands them on in batches, about four times a second, on its own
/// queue: appended to the log file, then to `deliver`. Recording only appends under a lock.
final class CloudActivityRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var pending: [CloudActivity.Event] = []
    private var isScheduled = false
    private let queue = DispatchQueue(label: "Loupe.CloudActivity", qos: .utility)
    private let file: CloudLogFile?
    private let interval: Double
    private let deliver: @Sendable ([CloudActivity.Event]) -> Void

    /// `directory`: where the log file goes; nil keeps none.
    init(directory: URL?, maxFileBytes: Int64 = 5_000_000, interval: Double = 0.25,
         deliver: @escaping @Sendable ([CloudActivity.Event]) -> Void) {
        file = directory.map { CloudLogFile(directory: $0, maxBytes: maxFileBytes) }
        self.interval = interval
        self.deliver = deliver
    }

    var fileURL: URL? { file?.url }

    var activity: CloudActivity { CloudActivity { [self] in record($0) } }

    func record(_ event: CloudActivity.Event) {
        let schedules = lock.withLock {
            pending.append(event)
            defer { isScheduled = true }
            return !isScheduled
        }
        if schedules { queue.asyncAfter(deadline: .now() + interval) { self.flush() } }
    }

    /// Writes and delivers what was recorded so far, before it returns (tests).
    func flushNow() { queue.sync { flush() } }

    private func flush() {
        let batch = lock.withLock {
            defer { (pending, isScheduled) = ([], false) }
            return pending
        }
        guard !batch.isEmpty else { return }
        file?.append(batch.map { Self.fileLine($0) + "\n" }.joined())
        deliver(batch)
    }

    private static let fileDates: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return formatter
    }()

    /// "2026-12-19 14:35:02  UPLOAD    Copied Trip/IMG_1.jpg (2.4 MB)", with the level for warnings and errors.
    static func fileLine(_ event: CloudActivity.Event) -> String {
        let level = event.level == .warning || event.level == .error ? event.level.rawValue.uppercased() + ": " : ""
        return fileDates.string(from: event.date) + "  " + CloudActivityLine.padded(event.category) + "  " + level + event.message
    }
}

/// One line of Cloud Activity.
struct CloudActivityLine: Identifiable, Equatable {
    let id: Int
    let event: CloudActivity.Event

    private static let times: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "HH:mm:ss"
        return formatter
    }()

    /// The category, padded so that messages line up.
    static func padded(_ category: CloudActivity.Category) -> String {
        let width = CloudActivity.Category.allCases.map(\.label.count).max() ?? 0
        return category.label.padding(toLength: width, withPad: " ", startingAt: 0)
    }

    /// "14:35:02  UPLOAD    Copied Trip/IMG_1.jpg (2.4 MB)".
    var text: String { Self.times.string(from: event.date) + "  " + Self.padded(event.category) + "  " + event.message }
}

/// What the Cloud Activity window shows: the latest lines, filtered; frozen while paused, though lines keep coming; and
/// whether it follows the newest one.
@MainActor @Observable public final class CloudActivityModel {
    nonisolated static let capacity = 5_000

    /// The latest `capacity` lines, the oldest first.
    private(set) var lines: [CloudActivityLine] = []
    /// What the window shows while it is paused.
    private(set) var frozen: [CloudActivityLine]?
    var filterText = ""
    /// Nil: all.
    var category: CloudActivity.Category?
    /// Scrolls to each new line; scrolling up stops it, Jump to Latest starts it again.
    private(set) var isFollowing = true
    @ObservationIgnored private var nextID = 0
    @ObservationIgnored let capacity: Int
    /// Nil when nothing is written to disk.
    let logFile: URL?

    init(logFile: URL?, capacity: Int = CloudActivityModel.capacity) {
        self.logFile = logFile
        self.capacity = capacity
    }

    func append(_ events: [CloudActivity.Event]) {
        for event in events {
            lines.append(CloudActivityLine(id: nextID, event: event))
            nextID += 1
        }
        if lines.count > capacity { lines.removeFirst(lines.count - capacity) }
    }

    var isPaused: Bool { frozen != nil }

    func setPaused(_ paused: Bool) { frozen = paused ? lines : nil }

    /// Empties the window; the log file keeps everything.
    func clear() {
        lines = []
        if frozen != nil { frozen = [] }
    }

    var visibleLines: [CloudActivityLine] {
        let filter = filterText.trimmingCharacters(in: .whitespaces)
        return (frozen ?? lines).filter { line in
            (category == nil || line.event.category == category)
                && (filter.isEmpty || line.event.message.localizedCaseInsensitiveContains(filter))
        }
    }

    /// The lines shown, as plain text (Copy All, Save…).
    var visibleText: String { visibleLines.map { $0.text + "\n" }.joined() }

    /// The user scrolled; at the bottom, it follows again.
    func userScrolled(toBottom isAtBottom: Bool) { isFollowing = isAtBottom }

    func jumpToLatest() { isFollowing = true }
}
