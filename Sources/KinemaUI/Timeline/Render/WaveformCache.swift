// OWNER: Timeline workstream. Waveform columns for audio clips, computed for the visible part only at the
// backing scale and cached per zoom level. A level L holds 2^L columns per source second, so any zoom
// draws from the level whose columns are 1–2 device pixels wide; columns come in blocks of 256 from
// `MediaLibrary.waveform`, fetched at utility QoS, kept least-recently-used under a byte budget.
import Foundation
import KinemaCore
import KinemaMedia

@MainActor
final class WaveformCache {
    struct Key: Hashable, Sendable {
        var assetID: UUID
        var level: Int
        var block: Int
    }

    nonisolated static let blockColumns = 256
    /// Two at a time: media reads may block a cooperative thread, and playback must always find one free.
    static let maxInFlight = 2
    /// A block is 2 KB (256 min/max pairs); the budget is a quarter of a percent of physical memory,
    /// between 4 and 32 MB.
    let budgetBytes: Int
    private var blocks: [Key: (columns: [SIMD2<Float>], used: UInt64)] = [:]
    private var inFlight: [Key: Task<Void, Never>] = [:]
    private var wanted: [Key] = []
    private var wantedSet: Set<Key> = []
    private var wantedAssets: [Key: MediaAsset] = [:]
    private var conforming: Set<UUID> = []
    /// Assets whose sound can't be had (no audio, or conforming failed).
    private var unavailable: Set<UUID> = []
    private var stamp: UInt64 = 0

    var media: MediaLibrary?
    var sampleRate: Double = 48_000
    var onLoad: (() -> Void)?

    var residentBytes: Int { blocks.count * Self.blockColumns * MemoryLayout<SIMD2<Float>>.stride }
    var inFlightCount: Int { inFlight.count + conforming.count }

    init(physicalMemory: UInt64 = ProcessInfo.processInfo.physicalMemory) {
        budgetBytes = min(max(Int(physicalMemory / 400), 4 << 20), 32 << 20)
    }

    /// The level for drawing at `pixelsPerSourceSecond`: columns between 1 and 2 device pixels wide.
    static func level(forPixelsPerSecond pixelsPerSecond: Double) -> Int {
        Int(floor(log2(max(pixelsPerSecond, 1e-6))))
    }

    static func columnsPerSecond(level: Int) -> Double { pow(2, Double(level)) }

    func beginFrame() {
        stamp += 1
        wanted.removeAll(keepingCapacity: true)
        wantedSet.removeAll(keepingCapacity: true)
        wantedAssets.removeAll(keepingCapacity: true)
    }

    /// Appends columns `first ..< first + count` of `asset` at `level` to `out` (zeros for blocks still
    /// loading, which are requested). Returns false when something was missing.
    @discardableResult
    func append(_ asset: MediaAsset, level: Int, first: Int, count: Int, into out: inout [SIMD2<Float>]) -> Bool {
        var complete = true
        var column = first
        let end = first + count
        while column < end {
            let block = column >= 0 ? column / Self.blockColumns : (column - Self.blockColumns + 1) / Self.blockColumns
            let blockStart = block * Self.blockColumns
            let upto = min(end, blockStart + Self.blockColumns)
            let key = Key(assetID: asset.id, level: level, block: block)
            if column < 0 || unavailable.contains(asset.id) {
                out.append(contentsOf: repeatElement(.zero, count: upto - column))
            } else if let entry = blocks[key] {
                blocks[key]?.used = stamp
                out.append(contentsOf: entry.columns[(column - blockStart)..<(upto - blockStart)])
            } else {
                complete = false
                out.append(contentsOf: repeatElement(.zero, count: upto - column))
                if wantedSet.insert(key).inserted {
                    wanted.append(key)
                    wantedAssets[key] = asset
                }
            }
            column = upto
        }
        return complete
    }

    func endFrame() {
        for (key, task) in inFlight where !wantedSet.contains(key) {
            task.cancel()
            inFlight[key] = nil
        }
        guard let media else { return }
        for key in wanted where inFlight.count < Self.maxInFlight && inFlight[key] == nil {
            guard let asset = wantedAssets[key] else { continue }
            if media.cachedAudio(for: asset) == nil {
                conform(asset, media: media)
                continue
            }
            start(key, asset: asset, media: media)
        }
    }

    private func conform(_ asset: MediaAsset, media: MediaLibrary) {
        guard asset.hasAudio else { unavailable.insert(asset.id); return }
        guard conforming.insert(asset.id).inserted else { return }
        let rate = sampleRate
        let id = asset.id
        Task.detached(priority: .utility) { [weak self] in
            let ok = (try? await media.audio(for: asset, sampleRate: rate)) != nil
            await MainActor.run { [weak self] in
                guard let self else { return }
                conforming.remove(id)
                if !ok { unavailable.insert(id) }
                onLoad?()
            }
        }
    }

    private func start(_ key: Key, asset: MediaAsset, media: MediaLibrary) {
        let perSecond = Self.columnsPerSecond(level: key.level)
        let start = MediaTime(seconds: Double(key.block * Self.blockColumns) / perSecond)
        let range = TimeRange(start: start, duration: MediaTime(seconds: Double(Self.blockColumns) / perSecond))
        inFlight[key] = Task.detached(priority: .utility) { [weak self] in
            let channels = await media.waveform(for: asset, range: range, columns: Self.blockColumns)
            guard !Task.isCancelled else { return }
            // One lane: the envelope of every channel.
            var combined = [SIMD2<Float>](repeating: .zero, count: Self.blockColumns)
            for channel in channels {
                for (index, column) in channel.prefix(Self.blockColumns).enumerated() {
                    combined[index].x = min(combined[index].x, column.min)
                    combined[index].y = max(combined[index].y, column.max)
                }
            }
            let result = channels.isEmpty ? nil : combined
            await MainActor.run { [weak self] in self?.finish(key, columns: result) }
        }
    }

    private func finish(_ key: Key, columns: [SIMD2<Float>]?) {
        guard inFlight.removeValue(forKey: key) != nil else { return }
        guard let columns else { return }
        blocks[key] = (columns, stamp)
        evictIfNeeded()
        onLoad?()
    }

    private func evictIfNeeded() {
        let blockBytes = Self.blockColumns * MemoryLayout<SIMD2<Float>>.stride
        let limit = budgetBytes / blockBytes
        guard blocks.count > limit else { return }
        let victims = blocks.filter { $0.value.used != stamp }.sorted { $0.value.used < $1.value.used }.prefix(blocks.count - limit + limit / 8)
        for victim in victims { blocks[victim.key] = nil }
    }

    func purge() {
        for task in inFlight.values { task.cancel() }
        inFlight.removeAll()
        blocks.removeAll()
    }
}
