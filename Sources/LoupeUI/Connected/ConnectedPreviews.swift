import Foundation
import LoupeIndex

/// The previews asked for by tiles of photos in connected folders: a few at a time, the tile asked for last first, and only
/// while it is on screen. After a failure the photo waits, longer each time; a folder where everything fails pauses.
@MainActor final class ConnectedPreviews {
    struct Request: Equatable {
        var id: Int64
        var folder: String
        /// The file's extension.
        var kind: String
    }

    typealias Make = @MainActor (Int64) async -> Library.PreviewRepair

    static let atOnce = 3
    /// More than this many waiting tiles aren't on one screen.
    private static let mostWaiting = 500
    private static let failuresToPause = 5
    /// How long to wait after the first, second and any further failure.
    var delays: [Duration] = [.seconds(60), .seconds(300), .seconds(1800)]
    /// Whether the photo's tile is still on screen (set by the grid).
    var isVisible: (Int64) -> Bool = { _ in true }

    private let make: Make
    /// The next one last.
    private var waiting: [Request] = []
    private var running: [Int64: (request: Request, task: Task<Library.PreviewRepair, Never>)] = [:]
    private var failures: [Int64: (count: Int, until: ContinuousClock.Instant)] = [:]
    private var folders: [String: (inARow: Int, pauses: Int, until: ContinuousClock.Instant?)] = [:]
    /// The kinds of file known to give pictures without being downloaded. Another kind is tried one file at a time: if the
    /// cloud downloads it, that is one file and not three.
    private var proven: Set<String> = ["jpg", "jpeg", "png"]

    init(make: @escaping Make) { self.make = make }

    /// A tile has no preview to show.
    func request(_ request: Request) {
        guard running[request.id] == nil else { return }
        if let failed = failures[request.id], failed.until > .now { return }
        waiting.removeAll { $0.id == request.id }
        waiting.append(request)
        if waiting.count > Self.mostWaiting { waiting.removeFirst(waiting.count - Self.mostWaiting) }
        startNext()
    }

    /// For the photo being looked at: at once, whatever failed before. True if there is a new preview.
    func fetch(_ request: Request) async -> Bool {
        waiting.removeAll { $0.id == request.id }
        let task = running[request.id]?.task ?? start(request)
        let result = await task.value
        return result == .repaired || result == .repairedByDownloading
    }

    func cancelAll() {
        waiting = []
        for one in running.values { one.task.cancel() }
        (failures, folders) = ([:], [:])
    }

    private func startNext() {
        var later: [Request] = []
        while running.count < Self.atOnce, let next = waiting.popLast() {
            guard isVisible(next.id) else { continue }
            let isPaused = folders[next.folder]?.until.map { $0 > .now } ?? false
            let isTried = !proven.contains(next.kind) && running.values.contains { $0.request.kind == next.kind }
            if isPaused || isTried { later.append(next) } else { start(next) }
        }
        waiting += later.reversed()
    }

    @discardableResult private func start(_ request: Request) -> Task<Library.PreviewRepair, Never> {
        let task = Task { [weak self, make] in
            let result = await make(request.id)
            self?.finish(request, result)
            return result
        }
        running[request.id] = (request, task)
        return task
    }

    private func finish(_ request: Request, _ result: Library.PreviewRepair) {
        running[request.id] = nil
        guard !Task.isCancelled else { return startNext() }  // the library was closed
        switch result {
        case .repaired:
            proven.insert(request.kind)
            (failures[request.id], folders[request.folder]) = (nil, nil)
        case .repairedByDownloading, .notNeeded: failures[request.id] = nil
        case .failed:
            let count = (failures[request.id]?.count ?? 0) + 1
            let delay = delays[min(count, delays.count) - 1]
            failures[request.id] = (count, .now + delay)
            retry(after: delay) { $0.request(request) }
            var folder = folders[request.folder] ?? (0, 0, nil)
            folder.inARow += 1
            if folder.inARow >= Self.failuresToPause {
                let pause = delays[min(folder.pauses, delays.count - 1)]
                folder = (0, folder.pauses + 1, .now + pause)
                retry(after: pause) { $0.startNext() }
            }
            folders[request.folder] = folder
        }
        startNext()
    }

    private func retry(after delay: Duration, _ action: @escaping @MainActor (ConnectedPreviews) -> Void) {
        Task { [weak self] in
            try? await Task.sleep(for: delay + .milliseconds(10))
            if let self { action(self) }
        }
    }
}
