import Foundation
import LoupeFeatures
import LoupeIndex
import Testing
@testable import LoupeUI

/// Cloud Activity's lines: batched off the work's threads, kept in memory and on disk, and shown in its window.
@MainActor @Suite struct CloudActivityLogTests {
    private let dir = FileManager.default.temporaryDirectory.appendingPathComponent("loupe-activity-\(UUID().uuidString)")

    private func event(_ message: String, _ category: CloudActivity.Category = .upload, _ level: CloudActivity.Level = .info)
        -> CloudActivity.Event
    {
        CloudActivity.Event(date: Date(timeIntervalSince1970: 0), level: level, category: category, message: message)
    }

    private final class Batches: @unchecked Sendable {
        private let lock = NSLock()
        private var all: [[CloudActivity.Event]] = []
        func add(_ batch: [CloudActivity.Event]) { lock.withLock { all.append(batch) } }
        var batches: [[CloudActivity.Event]] { lock.withLock { all } }
    }

    @Test func eventsArriveInBatchesAndAreWrittenToTheFile() async throws {
        defer { try? FileManager.default.removeItem(at: dir) }
        let batches = Batches()
        let recorder = CloudActivityRecorder(directory: dir, interval: 0.05) { batches.add($0) }
        #expect(recorder.fileURL == dir.appendingPathComponent("cloud.log"))
        #expect(!FileManager.default.fileExists(atPath: dir.path))  // nothing until there is something to write
        let activity = recorder.activity
        for i in 1...100 { activity.info(.upload, "Copied IMG_\(i).jpg") }
        activity.error(.download, "Couldn't download IMG_1.jpg")
        for _ in 0..<200 where batches.batches.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        recorder.flushNow()
        #expect(batches.batches.count == 1 && batches.batches[0].count == 101)
        let lines = try String(contentsOf: dir.appendingPathComponent("cloud.log"), encoding: .utf8)
            .split(separator: "\n").map(String.init)
        #expect(lines.count == 101)
        #expect(lines[0].dropFirst("yyyy-MM-dd HH:mm:ss".count) == "  UPLOAD    Copied IMG_1.jpg")
        #expect(lines[100].hasSuffix("  DOWNLOAD  ERROR: Couldn't download IMG_1.jpg"))
    }

    @Test func theFileTurnsOverAtItsSizeAndTwoAreKept() throws {
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = CloudLogFile(directory: dir, maxBytes: 1000)
        let line = String(repeating: "x", count: 99) + "\n"
        for i in 0..<25 { file.append(String(i % 10) + line.dropFirst()) }
        let names = try FileManager.default.contentsOfDirectory(atPath: dir.path).sorted()
        #expect(names == ["cloud.1.log", "cloud.log"])
        let current = try Data(contentsOf: dir.appendingPathComponent("cloud.log"))
        let previous = try Data(contentsOf: dir.appendingPathComponent("cloud.1.log"))
        #expect(current.count == 500 && previous.count == 1000)
        #expect(String(decoding: current, as: UTF8.self).hasSuffix("4" + line.dropFirst()))
        // A new file (a relaunch) goes on where the old one stopped.
        let again = CloudLogFile(directory: dir, maxBytes: 1000)
        again.append(line)
        #expect(try Data(contentsOf: dir.appendingPathComponent("cloud.log")).count == 600)
    }

    @Test func aFileDeletedMeanwhileIsMadeAgain() throws {
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = CloudLogFile(directory: dir)
        file.append("one\n")
        try FileManager.default.removeItem(at: dir)  // a cleaning app
        file.append("two\n")
        #expect(try String(contentsOf: file.url, encoding: .utf8) == "two\n")
        try FileManager.default.removeItem(at: file.url)
        file.append("three\n")
        file.append("four\n")
        #expect(try String(contentsOf: file.url, encoding: .utf8) == "three\nfour\n")
    }

    @Test func onlyTheLatestLinesAreKept() {
        let log = CloudActivityModel(logFile: nil)
        log.append((1...4_990).map { event("\($0)") })
        log.append((4_991...5_010).map { event("\($0)") })
        #expect(log.lines.count == 5_000)
        #expect(log.lines.first?.event.message == "11" && log.lines.last?.event.message == "5010")
        #expect(Set(log.lines.map(\.id)).count == 5_000)
    }

    @Test func filteringByTextAndCategory() {
        let log = CloudActivityModel(logFile: nil)
        log.append([event("Copied Trip/IMG_1.jpg"), event("Confirmed Trip/IMG_1.jpg", .confirm, .success),
                    event("Downloaded Sea/IMG_2.jpg", .download, .success), event("Offline", .network, .warning)])
        #expect(log.visibleLines.count == 4)
        log.filterText = "img_1"
        #expect(log.visibleLines.map(\.event.message) == ["Copied Trip/IMG_1.jpg", "Confirmed Trip/IMG_1.jpg"])
        log.category = .confirm
        #expect(log.visibleLines.map(\.event.message) == ["Confirmed Trip/IMG_1.jpg"])
        log.filterText = ""
        log.category = .network
        #expect(log.visibleText == timeOfDay(0) + "  NETWORK   Offline\n")
    }

    private func timeOfDay(_ seconds: Double) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        return formatter.string(from: Date(timeIntervalSince1970: seconds))
    }

    @Test func pauseHoldsTheViewWhileLinesKeepComing() {
        let log = CloudActivityModel(logFile: nil)
        log.append([event("1")])
        log.setPaused(true)
        log.append([event("2"), event("3")])
        #expect(log.isPaused && log.visibleLines.map(\.event.message) == ["1"])
        #expect(log.lines.count == 3)
        log.setPaused(false)
        #expect(log.visibleLines.map(\.event.message) == ["1", "2", "3"])
        log.clear()
        #expect(log.visibleLines.isEmpty && log.lines.isEmpty)
    }

    @Test func scrollingUpStopsFollowingUntilJumpToLatest() {
        let log = CloudActivityModel(logFile: nil)
        #expect(log.isFollowing)
        log.userScrolled(toBottom: false)
        log.append([event("new")])
        #expect(!log.isFollowing)
        log.jumpToLatest()
        #expect(log.isFollowing)
        log.userScrolled(toBottom: false)
        log.userScrolled(toBottom: true)  // back at the bottom by hand
        #expect(log.isFollowing)
    }

    @Test func theModelKeepsNoFileUnlessGivenADirectory() {
        let model = AppModel(preferences: MemoryStore(), rootOverride: nil, supportDirectory: dir, cacheDirectory: dir)
        #expect(model.cloudActivityLog.logFile == nil && model.cloudActivityRecorder.fileURL == nil)
        let logs = dir.appendingPathComponent("Logs")
        let withFile = AppModel(
            preferences: MemoryStore(), rootOverride: nil, supportDirectory: dir, cacheDirectory: dir, cloudLogDirectory: logs)
        #expect(withFile.cloudActivityLog.logFile == logs.appendingPathComponent("cloud.log"))
    }
}

private final class MemoryStore: PreferenceStore, @unchecked Sendable {
    private var values: [String: Any] = [:]
    func string(forKey key: String) -> String? { values[key] as? String }
    func bool(forKey key: String) -> Bool? { values[key] as? Bool }
    func set(_ value: String?, forKey key: String) { values[key] = value }
    func set(_ value: Bool, forKey key: String) { values[key] = value }
}
