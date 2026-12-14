import Foundation
import KinemaCore

/// Runs movie export jobs in order and publishes snapshots suitable for an export window.
public actor ExportQueue {
    /// A job's position-independent identity, destination and latest status.
    public struct Job: Identifiable, Sendable, Equatable {
        public enum State: Sendable, Equatable {
            case queued
            case exporting(progress: Double)
            case cancelling
            case completed
            case cancelled
            case failed(KinemaError)
        }

        public let id: UUID
        public let destination: URL
        public fileprivate(set) var state: State
    }

    struct Request: Sendable {
        let timeline: Timeline
        let project: Project
        let range: TimeRange?
        let settings: ExportSettings
    }

    private let run: @Sendable (Request, URL, WorkContext) async throws -> Void
    /// Active and waiting jobs in execution order, with finished jobs retained for inspection.
    public private(set) var jobs: [Job] = []
    private var requests: [UUID: Request] = [:]
    private var active: (id: UUID, task: Task<Void, Never>)?
    private var observers: [UUID: AsyncStream<[Job]>.Continuation] = [:]

    public init(services: EngineServices) {
        run = { request, destination, context in
            try await Exporter.export(timeline: request.timeline, project: request.project, range: request.range,
                                      settings: request.settings, to: destination, services: services, context: context)
        }
    }

    init(run: @escaping @Sendable (Request, URL, WorkContext) async throws -> Void) {
        self.run = run
    }

    deinit {
        active?.task.cancel()
        for observer in observers.values { observer.finish() }
    }

    /// A stream with the current snapshot and subsequent changes. Slow consumers receive the latest snapshot.
    public func updates() -> AsyncStream<[Job]> {
        let id = UUID()
        let (stream, continuation) = AsyncStream<[Job]>.makeStream(bufferingPolicy: .bufferingNewest(1))
        continuation.onTermination = { [weak self] _ in Task { await self?.removeObserver(id) } }
        observers[id] = continuation
        continuation.yield(jobs)
        return stream
    }

    /// Queues a snapshot of the given timeline and returns the job id immediately.
    @discardableResult
    public func enqueue(timeline: Timeline, project: Project, range: TimeRange? = nil,
                        settings: ExportSettings, to destination: URL) -> UUID {
        let id = UUID()
        jobs.append(Job(id: id, destination: destination, state: .queued))
        requests[id] = Request(timeline: timeline, project: project, range: range, settings: settings)
        startNext()
        publish()
        return id
    }

    /// Moves a waiting job before another waiting job, or to the end when `before` is nil.
    public func move(_ id: UUID, before other: UUID?) {
        guard id != other, let source = jobs.firstIndex(where: { $0.id == id && $0.state == .queued }) else { return }
        if let other, !jobs.contains(where: { $0.id == other && $0.state == .queued }) { return }
        let job = jobs.remove(at: source)
        let destination = other.flatMap { id in jobs.firstIndex { $0.id == id } } ?? jobs.endIndex
        jobs.insert(job, at: destination)
        publish()
    }

    /// Cancels a waiting or running job. The next job waits for cleanup of a running cancellation.
    public func cancel(_ id: UUID) {
        guard let index = jobs.firstIndex(where: { $0.id == id }) else { return }
        switch jobs[index].state {
        case .queued:
            requests[id] = nil
            jobs[index].state = .cancelled
        case .exporting:
            jobs[index].state = .cancelling
            active?.task.cancel()
        default:
            return
        }
        publish()
    }

    private func startNext() {
        guard active == nil, let index = jobs.firstIndex(where: { $0.state == .queued }) else { return }
        let job = jobs[index]
        guard let request = requests.removeValue(forKey: job.id) else { return }
        jobs[index].state = .exporting(progress: 0)
        let run = run
        active = (job.id, Task.detached(priority: .userInitiated) { [weak self] in
            let context = WorkContext(progress: { [weak self] progress in
                Task { [weak self] in await self?.report(progress: progress, id: job.id) }
            })
            let state: Job.State
            do {
                try await run(request, job.destination, context)
                state = .completed
            } catch is CancellationError {
                state = .cancelled
            } catch {
                state = .failed(error as? KinemaError ?? KinemaError(error.localizedDescription))
            }
            await self?.finish(job.id, state: state)
        })
    }

    private func report(progress: Double, id: UUID) {
        guard let index = jobs.firstIndex(where: { $0.id == id }),
              case .exporting(let previous) = jobs[index].state, progress > previous else { return }
        jobs[index].state = .exporting(progress: progress)
        publish()
    }

    private func finish(_ id: UUID, state: Job.State) {
        guard let index = jobs.firstIndex(where: { $0.id == id }), active?.id == id else { return }
        jobs[index].state = state
        active = nil
        startNext()
        publish()
    }

    private func removeObserver(_ id: UUID) { observers[id] = nil }

    private func publish() {
        for observer in observers.values { observer.yield(jobs) }
    }
}
