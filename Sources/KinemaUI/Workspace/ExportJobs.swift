// OWNER: App workstream (A1). What the status bar and the Export Queue window show of the Engine's
// `ExportQueue` (which runs the exports, one after another, each cancellable): a main-actor, observable
// mirror of its job snapshots, with each job's display name and estimated size, and the status-bar news
// when a job ends. Nothing here runs or orders exports itself.
import Foundation
import KinemaCore
import KinemaEngine
import Observation

@MainActor @Observable
public final class ExportJobs {
    public enum State: Equatable, Sendable {
        case waiting, running, cancelling, finished, failed(String), cancelled

        init(_ state: ExportQueue.Job.State) {
            switch state {
            case .queued: self = .waiting
            case .exporting: self = .running
            case .cancelling: self = .cancelling
            case .completed: self = .finished
            case .cancelled: self = .cancelled
            case .failed(let error): self = .failed(error.description)
            }
        }

        /// Still to run or running.
        public var isUnfinished: Bool { self == .waiting || self == .running || self == .cancelling }
    }

    public struct Job: Identifiable, Sendable {
        public let id: UUID
        public var name: String { url.lastPathComponent }
        public var url: URL
        public var progress: Double
        public var state: State
        public var estimatedBytes: Int64
    }

    /// The Engine's queue that runs the exports.
    @ObservationIgnored public let queue: ExportQueue
    public private(set) var jobs: [Job] = []
    @ObservationIgnored private var estimates: [UUID: Int64] = [:]
    @ObservationIgnored private var hidden: Set<UUID> = []
    @ObservationIgnored private var following: Task<Void, Never>?
    /// Messages for the status bar.
    @ObservationIgnored public var report: (String) -> Void = { _ in }

    public convenience init(services: EngineServices) {
        self.init(queue: ExportQueue(services: services))
    }

    /// Mirrors `queue` (tests give one with a runner they control).
    init(queue: ExportQueue) {
        self.queue = queue
        following = Task { [weak self] in
            for await snapshot in await queue.updates() {
                guard let self else { return }
                self.apply(snapshot)
            }
        }
    }

    isolated deinit { following?.cancel() }

    public var activeJob: Job? { jobs.first { $0.state == .running || $0.state == .cancelling } }
    public var hasUnfinished: Bool { jobs.contains { $0.state.isUnfinished } }

    /// Queues an export of `timeline` (`range` nil = the whole sequence). Returns its id.
    @discardableResult
    public func add(timeline: Timeline, project: Project, range: TimeRange?, settings: ExportSettings, to url: URL,
                    estimatedBytes: Int64 = 0) async -> UUID {
        let id = await queue.enqueue(timeline: timeline, project: project, range: range, settings: settings, to: url)
        estimates[id] = estimatedBytes
        if let index = jobs.firstIndex(where: { $0.id == id }) { jobs[index].estimatedBytes = estimatedBytes }
        return id
    }

    public func cancel(_ id: UUID) {
        Task { await queue.cancel(id) }
    }

    /// Hides finished, failed and cancelled jobs from the list.
    public func clearFinished() {
        hidden.formUnion(jobs.filter { !$0.state.isUnfinished }.map(\.id))
        jobs.removeAll { !$0.state.isUnfinished }
    }

    /// Waits until every queued job has ended (tests, diagnostics).
    public func waitUntilIdle() async {
        for await snapshot in await queue.updates() where !snapshot.contains(where: { State($0.state).isUnfinished }) {
            apply(snapshot)
            return
        }
    }

    private func apply(_ snapshot: [ExportQueue.Job]) {
        let previous = Dictionary(jobs.map { ($0.id, $0.state) }, uniquingKeysWith: { a, _ in a })
        jobs = snapshot.filter { !hidden.contains($0.id) }.map { job in
            var progress = 0.0
            if case .exporting(let value) = job.state { progress = min(max(value, 0), 1) }
            if case .completed = job.state { progress = 1 }
            return Job(id: job.id, url: job.destination, progress: progress, state: State(job.state), estimatedBytes: estimates[job.id] ?? 0)
        }
        for job in jobs where previous[job.id]?.isUnfinished ?? true {
            switch job.state {
            case .finished: report("Exported \(job.name)")
            case .cancelled where previous[job.id] == .running || previous[job.id] == .cancelling:
                report("Export of \(job.name) cancelled")
            case .failed(let message): report(message)
            default: break
            }
        }
    }
}
