import Foundation
import KinemaAudio
import KinemaCore
import KinemaMedia

protocol AudioProvider: Sendable {
    func cachedAudio(for asset: MediaAsset) -> (any AudioSampleSource)?
    func audio(for asset: MediaAsset, sampleRate: Double, context: WorkContext) async throws -> any AudioSampleSource
}

extension MediaLibrary: AudioProvider {}

/// Owns preparation of the immutable audio program. The utility queue serializes model changes and
/// conformance completions. The lock covers only the published progress and its observers.
final class PlaybackAudio: @unchecked Sendable {
    private struct Key: Hashable, Sendable {
        let id: UUID
        let url: URL
        let rate: Double
    }

    private enum State {
        case conforming(Task<Void, Never>)
        case ready(any AudioSampleSource)
        case failed
    }

    private let media: any AudioProvider
    private let queue = DispatchQueue(label: "Kinema.PlaybackAudio", qos: .utility)
    private let lock = NSLock()
    private var observers: [UUID: @Sendable ([UUID: Double]) -> Void] = [:]
    private var published: [UUID: Double] = [:]
    private var sources: [Key: State] = [:]
    private var tokens: [Key: UUID] = [:]
    private var timeline: Timeline?
    private var project = Project()
    private var mixer: AudioMixer?
    private var onError: (@Sendable (KinemaError) -> Void)?

    init(media: any AudioProvider) { self.media = media }

    deinit {
        for state in sources.values {
            if case .conforming(let task) = state { task.cancel() }
        }
    }

    var progress: [UUID: Double] { lock.withLock { published } }

    func observe(_ handler: @escaping @Sendable ([UUID: Double]) -> Void) -> EngineObservation {
        let id = UUID()
        lock.withLock { observers[id] = handler }
        return EngineObservation { [weak self] in self?.lock.withLock { self?.observers[id] = nil } }
    }

    func setTimeline(_ timeline: Timeline?, project: Project, mixer: AudioMixer,
                     onError: @escaping @Sendable (KinemaError) -> Void) {
        queue.async { [weak self] in
            guard let self else { return }
            self.timeline = timeline
            self.project = project
            self.mixer = mixer
            self.onError = onError
            self.prepare()
        }
    }

    private func prepare() {
        let assets = timeline.map { timeline in
            AudioProgram.assetIDs(in: timeline, project: project).compactMap { id -> MediaAsset? in
                guard let asset = project.asset(id), asset.hasAudio else { return nil }
                return asset
            }
        } ?? []
        let rate = timeline?.settings.audioSampleRate ?? 48_000
        let keys = Set(assets.map { Key(id: $0.id, url: $0.url, rate: rate) })
        var progress = self.progress
        for (key, state) in sources where !keys.contains(key) {
            if case .conforming(let task) = state { task.cancel() }
            sources[key] = nil
            tokens[key] = nil
            progress[key.id] = nil
        }
        for asset in assets {
            let key = Key(id: asset.id, url: asset.url, rate: rate)
            guard sources[key] == nil else { continue }
            if let cached = media.cachedAudio(for: asset), cached.sampleRate == rate {
                sources[key] = .ready(cached)
            } else {
                progress[key.id] = 0
                start(asset, key: key)
            }
        }
        publish(progress)
        swapProgram()
    }

    private func start(_ asset: MediaAsset, key: Key) {
        let token = UUID()
        tokens[key] = token
        let media = media
        let context = WorkContext(progress: { [weak self] fraction in
            guard let self else { return }
            self.queue.async { [weak self] in
                guard let self, self.tokens[key] == token else { return }
                var progress = self.progress
                progress[key.id] = max(progress[key.id] ?? 0, min(max(fraction, 0), 1))
                self.publish(progress)
            }
        })
        sources[key] = .conforming(Task.detached(priority: .utility) { [weak self] in
            let result: Result<any AudioSampleSource, KinemaError>
            do {
                let source = try await media.audio(for: asset, sampleRate: key.rate, context: context)
                try Task.checkCancellation()
                guard source.sampleRate == key.rate else {
                    throw KinemaError("Sound for “\(asset.name)” isn't available at the sequence sample rate.")
                }
                result = .success(source)
            } catch {
                if Task.isCancelled { return }
                result = .failure(error as? KinemaError ?? KinemaError("Couldn't prepare sound for “\(asset.name)”: \(error.localizedDescription)"))
            }
            guard let self else { return }
            self.queue.async { [weak self] in self?.finish(key, token: token, result: result) }
        })
    }

    private func finish(_ key: Key, token: UUID, result: Result<any AudioSampleSource, KinemaError>) {
        guard tokens[key] == token else { return }
        tokens[key] = nil
        switch result {
        case .success(let source): sources[key] = .ready(source)
        case .failure(let error):
            sources[key] = .failed
            onError?(error)
        }
        var progress = self.progress
        progress[key.id] = nil
        publish(progress)
        swapProgram()
    }

    private func swapProgram() {
        guard let timeline else { mixer?.setProgram(AudioProgram()); return }
        var available: [UUID: any AudioSampleSource] = [:]
        for (key, state) in sources {
            if case .ready(let source) = state { available[key.id] = source }
        }
        mixer?.setProgram(AudioProgram(timeline: timeline, project: project, sources: available))
    }

    private func publish(_ progress: [UUID: Double]) {
        let callbacks = lock.withLock {
            guard progress != published else { return [] as [@Sendable ([UUID: Double]) -> Void] }
            published = progress
            return Array(observers.values)
        }
        for handler in callbacks { handler(progress) }
    }
}
