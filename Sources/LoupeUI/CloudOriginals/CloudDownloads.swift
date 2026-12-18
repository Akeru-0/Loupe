import Foundation
import LoupeIndex
import Observation

/// The originals being brought back from the cloud: a queue, two at a time, and each photo's state for its progress bar.
/// States are published at most ten times a second, however fast the downloads report.
@MainActor @Observable final class CloudDownloads {
    enum State: Equatable {
        case waiting
        /// The part that is here; nil as long as the cloud doesn't say.
        case downloading(Double?)

        var fraction: Double? { if case .downloading(let fraction) = self { fraction } else { nil } }

        /// For VoiceOver.
        var text: String {
            fraction.map { "Downloading, \(Int(($0 * 100).rounded(.down))) percent" } ?? "Downloading"
        }
    }

    typealias Work = @MainActor (Int64, @escaping @Sendable (Double?) -> Void) async throws -> Void

    /// Photos waiting or downloading; one that is done or failed isn't in here.
    private(set) var states: [Int64: State] = [:]
    /// Why a photo's last download failed, until the next try.
    private(set) var errors: [Int64: any Error] = [:]
    /// Of the downloads since the queue was last empty.
    private(set) var done = 0
    private(set) var total = 0
    /// The photos whose published state changed.
    @ObservationIgnored var onChange: (Set<Int64>) -> Void = { _ in }
    /// The queue is empty.
    @ObservationIgnored var onFinish: () -> Void = {}

    static let publishInterval = Duration.milliseconds(100)
    private static let atOnce = 2
    /// After this many in a row that failed for want of the cloud or of space, the rest fail the same way.
    private static let mostFailuresInARow = 3

    @ObservationIgnored private let work: Work
    @ObservationIgnored private var queue: [Int64] = []
    @ObservationIgnored private var running: [Int64: Task<Void, Never>] = [:]
    @ObservationIgnored private var waiters: [Int64: [CheckedContinuation<Void, any Error>]] = [:]
    /// What isn't published yet; `.some(nil)`: gone.
    @ObservationIgnored private var unpublished: [Int64: State?] = [:]
    @ObservationIgnored private var publishing: Task<Void, Never>?
    @ObservationIgnored private var failuresInARow = 0

    init(work: @escaping Work) { self.work = work }

    func isActive(_ id: Int64) -> Bool { running[id] != nil || queue.contains(id) }

    /// Adds photos to the queue; `first`: ahead of the others (it is being looked at).
    func download(_ ids: [Int64], first: Bool = false) {
        let queued = Set(queue)
        var seen = Set<Int64>()
        let new = ids.filter { running[$0] == nil && (first || !queued.contains($0)) && seen.insert($0).inserted }
        guard !new.isEmpty else { return }
        queue.removeAll(where: seen.contains)
        for id in new where !queued.contains(id) {
            errors[id] = nil
            total += 1
            set(id, .waiting)
        }
        if first { queue.insert(contentsOf: new, at: 0) } else { queue += new }
        startNext()
    }

    /// Returns once all of them are here; throws the first error.
    func fetch(_ ids: [Int64]) async throws {
        download(ids, first: true)
        for id in ids {
            if isActive(id) {
                try await withCheckedThrowingContinuation { waiters[id, default: []].append($0) }
            } else if let error = errors[id] {
                throw error
            }
        }
    }

    func cancelAll() {
        let waiting = queue
        queue = []
        for id in waiting { finish(id, .failure(CancellationError())) }
        for task in running.values { task.cancel() }
    }

    func cancel(_ id: Int64) {
        if let task = running[id] { task.cancel() } else if let i = queue.firstIndex(of: id) {
            queue.remove(at: i)
            finish(id, .failure(CancellationError()))
            startNext()  // which notices that nothing is left
        }
    }

    private func startNext() {
        while running.count < Self.atOnce, !queue.isEmpty {
            let id = queue.removeFirst()
            set(id, .downloading(nil))
            running[id] = Task { [weak self, work] in
                let result: Result<Void, any Error>
                do {
                    try await work(id) { fraction in
                        Task { @MainActor in self?.report(id, fraction) }
                    }
                    result = .success(())
                } catch { result = .failure(error) }
                self?.running[id] = nil
                self?.finish(id, result)
                self?.startNext()
            }
        }
        if running.isEmpty, queue.isEmpty, total > 0 {
            (done, total, failuresInARow) = (0, 0, 0)
            onFinish()
        }
    }

    private func report(_ id: Int64, _ fraction: Double?) {
        guard running[id] != nil else { return }  // a late one
        set(id, .downloading(fraction))
    }

    private func finish(_ id: Int64, _ result: Result<Void, any Error>) {
        done += 1
        set(id, nil)
        var dropped: [Int64] = []
        switch result {
        case .success: failuresInARow = 0
        case .failure(let error):
            if !(error is CancellationError) { errors[id] = error }
            switch error as? CloudOriginalError {
            case .unavailable, .noSpace:
                failuresInARow += 1
                if failuresInARow >= Self.mostFailuresInARow { (dropped, queue) = (queue, []) }
            default: break
            }
        }
        for waiter in waiters.removeValue(forKey: id) ?? [] { waiter.resume(with: result) }
        for other in dropped { finish(other, result) }
    }

    /// Published at once if nothing was for a while, otherwise with the next batch.
    private func set(_ id: Int64, _ state: State?) {
        unpublished[id] = .some(state)
        guard publishing == nil else { return }
        publishing = Task { [weak self] in
            await Task.yield()  // with what else changes now
            while let self, self.publish() { try? await Task.sleep(for: Self.publishInterval) }
            self?.publishing = nil
        }
    }

    private func publish() -> Bool {
        let changes = unpublished
        unpublished = [:]
        var changed: Set<Int64> = []
        for (id, state) in changes where states[id] != state {
            states[id] = state
            changed.insert(id)
        }
        if !changed.isEmpty { onChange(changed) }
        return !changes.isEmpty
    }
}
