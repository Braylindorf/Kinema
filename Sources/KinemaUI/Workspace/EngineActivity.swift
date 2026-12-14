// OWNER: App workstream (A1). What the playback engines report that people should know, for the status
// bar (the one place for messages and progress): sound being conformed (with its progress) and decode or
// compositing errors (as the status message). Updates are coalesced to one main-thread hop at a time, so a
// busy conform never floods the main thread.
import Foundation
import KinemaCore
import KinemaEngine
import Observation

@MainActor @Observable
public final class EngineActivity {
    /// Sound being conformed: a title and 0…1 progress, or nil when nothing is.
    public private(set) var conforming: (title: String, progress: Double)?

    @ObservationIgnored private let session: EditorSession
    @ObservationIgnored private var observations: [EngineObservation] = []
    @ObservationIgnored private let flag = CoalescingFlag()
    @ObservationIgnored private let latest = LatestValue<[UUID: Double]>()

    public init(session: EditorSession) {
        self.session = session
        for engine in [session.program, session.source] {
            let (flag, latest) = (flag, latest)
            observations.append(engine.observeAudioConform { [weak self] progress in
                latest.set(progress)
                guard flag.raise() else { return }
                DispatchQueue.main.async {
                    flag.lower()
                    MainActor.assumeIsolated { self?.conformChanged(latest.get() ?? [:]) }
                }
            })
            observations.append(engine.observeErrors { [weak self] error in
                DispatchQueue.main.async { MainActor.assumeIsolated { self?.session.statusMessage = error.description } }
            })
        }
    }

    private func conformChanged(_ progress: [UUID: Double]) {
        let running = progress.filter { $0.value < 1 }
        guard !running.isEmpty else {
            if conforming != nil { conforming = nil }
            return
        }
        let names = running.keys.compactMap { session.project.asset($0)?.name }
        let title = running.count == 1 ? "Conforming audio for \(names.first ?? "a clip")" : "Conforming audio for \(running.count) clips"
        conforming = (title, running.values.reduce(0, +) / Double(running.count))
    }
}

/// The newest value from another thread.
nonisolated final class LatestValue<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value?
    func set(_ new: Value) { lock.withLock { value = new } }
    func get() -> Value? { lock.withLock { value } }
}
