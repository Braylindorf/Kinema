// OWNER: App workstream (W7). Thumbnails for the project panel, loaded lazily at utility QoS (efficiency
// cores) from `MediaLibrary.thumbnail`, deduplicated while in flight, kept under a byte budget with
// least-recently-used eviction, and dropped on memory pressure. Hover scrub fills its positions with one
// `MediaLibrary.filmstrip` pass.
import AppKit
import KinemaCore
import KinemaMedia

@MainActor
final class ProjectThumbnails {
    struct Key: Hashable {
        var asset: UUID
        /// The time bucket: hover scrub asks for one of `steps` positions across the clip.
        var step: Int
    }

    static let steps = 24
    private let media: MediaLibrary
    private var images: [Key: (image: CGImage, bytes: Int, used: UInt64)] = [:]
    private var inFlight: [Key: [(CGImage?) -> Void]] = [:]
    private var clock: UInt64 = 0
    private var bytes = 0
    let budgetBytes: Int
    private var pressure: DispatchSourceMemoryPressure?

    init(media: MediaLibrary, budgetBytes: Int = 48 << 20) {
        self.media = media
        self.budgetBytes = budgetBytes
        let source = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .main)
        source.setEventHandler { [weak self] in MainActor.assumeIsolated { self?.removeAll() } }
        source.resume()
        pressure = source
    }

    var cachedBytes: Int { bytes }

    func cached(_ key: Key) -> CGImage? {
        guard var entry = images[key] else { return nil }
        clock += 1
        entry.used = clock
        images[key] = entry
        return entry.image
    }

    /// The thumbnail for `asset` at `step` of `steps`, from the cache or loaded in the background.
    func load(_ asset: MediaAsset, step: Int = 0, height: Int = 180, completion: @escaping (CGImage?) -> Void) {
        let key = Key(asset: asset.id, step: step)
        if let image = cached(key) { completion(image); return }
        if inFlight[key] != nil { inFlight[key]?.append(completion); return }
        inFlight[key] = [completion]
        guard running < Self.maxRunning else { queued.append((asset, key, height)); return }
        start(asset, key: key, height: height)
    }

    /// Two loads at a time (media reads may block a cooperative thread; playback must always find one free).
    static let maxRunning = 2
    private var running = 0
    private var queued: [(MediaAsset, Key, Int)] = []

    private func start(_ asset: MediaAsset, key: Key, height: Int) {
        running += 1
        let step = key.step
        let duration = asset.info.duration
        let time = asset.kind == .image || duration.ticks <= 0 ? .zero
            : MediaTime(ticks: duration.ticks * Int64(step) / Int64(Self.steps) + duration.ticks / Int64(Self.steps * 2))
        let media = self.media
        Task.detached(priority: .utility) {
            let image = await media.thumbnail(for: asset, at: time, maxPixelHeight: height)
            await MainActor.run { [weak self] in self?.loaded(key, image) }
        }
    }

    private var strips: Set<UUID> = []

    /// Fills every hover-scrub position of a movie in one pass with `MediaLibrary.filmstrip` (one decoder
    /// walk through the file instead of one seek per position), at utility QoS. Positions already loaded
    /// or loading are left alone; `progress` is called on the main actor as each one lands.
    func loadStrip(_ asset: MediaAsset, height: Int = 180, progress: @escaping @MainActor @Sendable (Int) -> Void = { _ in }) {
        guard asset.kind == .video, asset.info.duration.ticks > 0, !strips.contains(asset.id) else { return }
        strips.insert(asset.id)
        let media = self.media
        let duration = asset.info.duration
        let steps = Self.steps
        Task.detached(priority: .utility) { [weak self] in
            var step = 0
            for await (_, image) in media.filmstrip(for: asset, range: TimeRange(start: .zero, duration: duration), count: steps, maxPixelHeight: height) {
                let current = step
                await MainActor.run { [weak self] in
                    guard let self else { return }
                    let key = Key(asset: asset.id, step: current)
                    if self.images[key] == nil, self.inFlight[key] == nil { self.finish(key, image) }
                    progress(current)
                }
                step += 1
            }
        }
    }

    private func loaded(_ key: Key, _ image: CGImage?) {
        running -= 1
        finish(key, image)
        while running < Self.maxRunning, !queued.isEmpty {
            let (asset, next, height) = queued.removeFirst()
            start(asset, key: next, height: height)
        }
    }

    private func finish(_ key: Key, _ image: CGImage?) {
        let waiting = inFlight.removeValue(forKey: key) ?? []
        if let image {
            clock += 1
            let size = image.bytesPerRow * image.height
            images[key] = (image, size, clock)
            bytes += size
            evict()
        }
        waiting.forEach { $0(image) }
    }

    private func evict() {
        while bytes > budgetBytes, let oldest = images.min(by: { $0.value.used < $1.value.used }) {
            bytes -= oldest.value.bytes
            images.removeValue(forKey: oldest.key)
        }
    }

    func removeAll() {
        images.removeAll()
        strips.removeAll()
        bytes = 0
    }

    func forget(_ asset: UUID) {
        strips.remove(asset)
        for key in images.keys where key.asset == asset {
            bytes -= images[key]?.bytes ?? 0
            images.removeValue(forKey: key)
        }
    }
}
