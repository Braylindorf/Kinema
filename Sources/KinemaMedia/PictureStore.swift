@preconcurrency import AVFoundation
import CoreImage
import ImageIO
import KinemaCore
import VideoToolbox

private struct CachedPicture {
    var frame: VideoFrame
    var end: MediaTime
    var cost: Int
    var stamp: UInt64
}

/// All dictionaries and accounting are guarded by lock. AVFoundation runs only on AssetDecoder actors.
final class PictureStore: @unchecked Sendable {
    private let lock = NSLock()
    private var decoders: [UUID: AssetDecoder] = [:]
    private var activity: [UUID: ContinuousClock.Instant] = [:]
    private var variants: [UUID: [Int: UUID]] = [:]
    func variant(_ asset: MediaAsset, height: Int?) -> MediaAsset {
        guard var video = asset.info.video, asset.kind == .video, let height, height > 0,
              height < video.displaySize.height, !ImageFrames.handles(video) else { return asset }
        var copy = asset
        copy.id = lock.withLock {
            if let id = variants[asset.id]?[height] { return id }
            let id = UUID()
            variants[asset.id, default: [:]][height] = id
            return id
        }
        let scale = Double(height) / Double(video.displaySize.height)
        video.encodedSize = video.encodedSize.scaled(by: scale)
        video.displaySize = video.displaySize.scaled(by: scale)
        copy.info.video = video
        return copy
    }

    private var frames: [UUID: [CachedPicture]] = [:]
    private var jobs: [UUID: Task<Void, Never>] = [:]
    private var windows: [UUID: TimeRange] = [:]
    private var bytes = 0
    private var clock: UInt64 = 0
    private static let defaultBudget = min(384 << 20, Int(ProcessInfo.processInfo.physicalMemory / 10))
    private var budget = defaultBudget
    var openAssetCount: Int { lock.withLock { decoders.count } }
    var memoryBytes: Int { lock.withLock { bytes } }
    func setBudget(_ value: Int64?) {
        lock.withLock {
            budget = value.map { max(0, Int(clamping: $0)) } ?? Self.defaultBudget
            evict()
        }
    }
    private let pressure = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .global(qos: .utility))
    private let expiry = DispatchQueue(label: "Kinema.decoderExpiry", qos: .utility)
    private var expiryPending = false

    init() {
        pressure.setEventHandler { [weak self] in self?.purge() }
        pressure.resume()
    }
    deinit { pressure.cancel() }

    func purge() {
        lock.withLock {
            for job in jobs.values { job.cancel() }
            jobs.removeAll(); windows.removeAll(); frames.removeAll(); decoders.removeAll(); activity.removeAll(); bytes = 0
        }
    }

    func forget(_ id: UUID) {
        lock.withLock {
            if let children = variants.removeValue(forKey: id) { for variant in children.values { remove(variant) } }
            remove(id)
        }
    }
    private func remove(_ id: UUID) {
        jobs.removeValue(forKey: id)?.cancel()
        windows[id] = nil
        decoders[id] = nil
        activity[id] = nil
        bytes -= frames.removeValue(forKey: id)?.reduce(0) { $0 + $1.cost } ?? 0
    }

    private func scheduleExpiry() {
        guard !expiryPending else { return }
        expiryPending = true
        expiry.asyncAfter(deadline: .now() + 15) { [weak self] in
            guard let self else { return }
            lock.withLock {
                expiryPending = false
                for (id, lastUse) in activity where lastUse.duration(to: .now) >= .seconds(15) {
                    activity[id] = nil; decoders[id] = nil
                    jobs.removeValue(forKey: id)?.cancel(); windows[id] = nil
                }
                if !activity.isEmpty { scheduleExpiry() }
            }
        }
    }

    private func decoder(_ asset: MediaAsset) -> AssetDecoder {
        lock.withLock {
            activity[asset.id] = .now
            if let existing = decoders[asset.id] { return existing }
            if decoders.count >= 8, let oldest = activity.filter({ $0.key != asset.id }).min(by: { $0.value < $1.value })?.key {
                decoders[oldest] = nil
                activity[oldest] = nil
                jobs.removeValue(forKey: oldest)?.cancel()
                windows[oldest] = nil
            }
            let instance = AssetDecoder(asset)
            decoders[asset.id] = instance
            scheduleExpiry()
            return instance
        }
    }

    private func save(_ frame: VideoFrame, end: MediaTime, id: UUID, owner: AssetDecoder) {
        lock.withLock {
            guard decoders[id] === owner else { return }
            var row = frames.removeValue(forKey: id) ?? []
            let i = row.firstIndex { $0.frame.time >= frame.time } ?? row.count
            if i < row.count, row[i].frame.time == frame.time { bytes -= row.remove(at: i).cost }
            let cost = CVPixelBufferGetDataSize(frame.pixelBuffer)
            clock &+= 1
            row.insert(CachedPicture(frame: frame, end: end, cost: cost, stamp: clock), at: i)
            frames[id] = row
            bytes += cost
            evict()
        }
    }

    private func evict() {
        while bytes > budget {
            var oldest = UInt64.max
            var victim: (UUID, Int)?
            for (key, items) in frames {
                for (index, item) in items.enumerated() where item.stamp < oldest {
                    oldest = item.stamp; victim = (key, index)
                }
            }
            guard let (key, index) = victim, let removed = frames[key]?.remove(at: index) else { break }
            bytes -= removed.cost
            if frames[key]?.isEmpty == true { frames[key] = nil }
        }
    }

    private func lookup(_ id: UUID, _ time: MediaTime, nearest: Bool = false, wait: Bool = true) -> VideoFrame? {
        if wait { lock.lock() } else if !lock.try() { return nil }
        defer { lock.unlock() }

        guard let count = frames[id]?.count, count > 0 else { return nil }
        var low = 0, high = count
        while low < high {
            let mid = (low + high) / 2
            if frames[id]![mid].frame.time <= time { low = mid + 1 } else { high = mid }
        }
        var index = max(0, low - 1)
        let item = frames[id]![index]
        if !nearest && !(time >= item.frame.time && time < item.end) { return nil }
        if nearest, low < count, abs(frames[id]![low].frame.time.ticks - time.ticks) < abs(item.frame.time.ticks - time.ticks) { index = low }
        clock &+= 1
        frames[id]![index].stamp = clock
        return frames[id]![index].frame
    }

    private func clamp(_ asset: MediaAsset, _ time: MediaTime) -> MediaTime {
        asset.kind == .image ? .zero : min(max(.zero, time), max(.zero, asset.info.duration - MediaTime(ticks: 1)))
    }

    func cached(_ asset: MediaAsset, _ time: MediaTime) -> VideoFrame? { lookup(asset.id, clamp(asset, time), wait: false) }

    private func exact(_ asset: MediaAsset, _ t: MediaTime, keyframe: Bool = false) async throws -> VideoFrame {
        if let hit = lookup(asset.id, t) { return hit }
        let owner = decoder(asset)
        return try await owner.read(t, keyframe: keyframe, hit: { self.lookup(asset.id, t) }, save: { frame, end in
            self.save(frame, end: end, id: asset.id, owner: owner)
        })
    }

    func frame(_ asset: MediaAsset, _ time: MediaTime, _ access: FrameAccess) async throws -> VideoFrame {
        guard asset.hasVideo else { throw KinemaError("“\(asset.name)” has no picture.") }
        let t = clamp(asset, time)
        if access == .scrub && asset.kind == .video {
            if let exactHit = cached(asset, t) { return exactHit }
            let quick: VideoFrame
            if let nearest = lookup(asset.id, t, nearest: true) { quick = nearest }
            else { quick = try await exact(asset, t, keyframe: true) }
            schedule(asset, t, 0)
            return quick
        }
        if case .playback(let rate) = access, rate < 0, cached(asset, t) == nil {
            try await fillReverse(asset, t)
        }
        let fast: Bool = if case .playback(let rate) = access { abs(rate) >= 8 } else { false }
        let picture = try await exact(asset, t, keyframe: fast)
        if case .playback(let rate) = access { schedule(asset, t, rate) }
        return picture
    }

    private func fillReverse(_ asset: MediaAsset, _ t: MediaTime) async throws {
        guard let video = asset.info.video else { return }
        let start = max(.zero, t - video.frameRate.time(ofFrame: 11))
        for i in 0..<12 {
            let p = start + video.frameRate.time(ofFrame: i)
            guard p <= t else { break }
            _ = try await exact(asset, p)
        }
    }

    func preroll(_ asset: MediaAsset, _ time: MediaTime, _ rate: Double) { schedule(asset, clamp(asset, time), rate) }

    private func schedule(_ asset: MediaAsset, _ t: MediaTime, _ rate: Double) {
        guard asset.kind == .video, let info = asset.info.video, rate.isFinite else { return }
        let stride = rate == 0 ? 0 : max(1, min(32, Int(min(32, abs(rate)).rounded())))
        let n = rate == 0 ? 1 : 12
        let delta = info.frameRate.time(ofFrame: (n - 1) * stride)
        let first = rate < 0 ? max(.zero, t - delta) : t
        let end = rate < 0 ? t : t + delta
        lock.withLock {
            if windows[asset.id]?.contains(t) == true, rate != 0 { return }
            jobs[asset.id]?.cancel()
            let margin = info.frameRate.time(ofFrame: min(4, n - 1) * stride)
            windows[asset.id] = TimeRange(start: rate < 0 ? min(t, first + margin) : first,
                                          end: (rate > 0 ? end - margin : end) + MediaTime(ticks: 1))
            jobs[asset.id] = Task.detached(priority: .utility) { [weak self] in
                for i in 0..<n {
                    guard !Task.isCancelled, let self else { return }
                    let target = first + info.frameRate.time(ofFrame: i * stride)
                    guard target < asset.info.duration, target <= end else { break }
                    do { _ = try await exact(asset, target) } catch { return }
                }
            }
        }
    }
}

private actor AssetDecoder {
    let asset: MediaAsset
    private var imageFrames: ImageFrames?
    private var av: AVURLAsset?
    private var track: AVAssetTrack?
    private var segments: [AVAssetTrackSegment] = []
    private var scope: FileScope?
    private var streams: [Reader] = []
    private var gop: GOPDecoder?
    private var seekReader: Reader?
    private var lastRequest: MediaTime?
    init(_ asset: MediaAsset) { self.asset = asset }

    private final class Reader {
        let reader: AVAssetReader
        let output: AVAssetReaderTrackOutput
        var pending: VideoFrame?
        var next: MediaTime
        init(_ av: AVURLAsset, track: AVAssetTrack, info: VideoStreamInfo, start: CMTime, duration: CMTime = .positiveInfinity, random: Bool = false) throws {
            reader = try AVAssetReader(asset: av)
            let format = info.hasAlpha ? (info.bitDepth > 8 ? PixelFormats.rgba16Float : PixelFormats.bgra8)
                : info.bitDepth > 8 ? PixelFormats.yuv10 : PixelFormats.yuv8
            output = AVAssetReaderTrackOutput(track: track, outputSettings: [
                kCVPixelBufferPixelFormatTypeKey as String: format,
                kCVPixelBufferWidthKey as String: info.encodedSize.width, kCVPixelBufferHeightKey as String: info.encodedSize.height,
                kCVPixelBufferMetalCompatibilityKey as String: true,
                kCVPixelBufferIOSurfacePropertiesKey as String: [:],
            ])
            output.supportsRandomAccess = random
            output.alwaysCopiesSampleData = false
            reader.add(output)
            next = MediaTime(start)
            reader.timeRange = CMTimeRange(start: start, duration: duration)
            guard reader.startReading() else { throw KinemaError("The video decoder could not start.") }
        }
        deinit { if reader.status == .reading { reader.cancelReading() } }
    }

    func read(_ t: MediaTime, keyframe: Bool, hit: @Sendable () -> VideoFrame?, save: @Sendable (VideoFrame, MediaTime) -> Void) async throws -> VideoFrame {
        try Task.checkCancellation()
        if let picture = hit() { return picture }
        guard let info = asset.info.video else { throw KinemaError("The asset has no video track.") }
        if scope == nil { scope = FileScope(asset) }
        if ImageFrames.handles(info) {
            if imageFrames == nil { imageFrames = try ImageFrames(scope?.url ?? asset.url, info: info) }
            guard let sample = imageFrames?.sample(t) else { throw KinemaError("The sequence frame could not be found.") }
            let frame = try StillDecoder.frame(asset, info, url: sample.url, index: sample.index, time: sample.start)
            save(frame, sample.end)
            return frame
        }
        if asset.kind == .image {
            let frame = try StillDecoder.frame(asset, info, url: scope?.url ?? asset.url)
            save(frame, MediaTime(ticks: .max))
            return frame
        }
        if av == nil { av = AVURLAsset(url: scope?.url ?? asset.url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true]) }
        guard let av else { throw KinemaError("The video could not be opened.") }
        if track == nil, let found = try await av.loadTracks(withMediaType: .video).first {
            segments = try await found.load(.segments)
            track = found
        }
        guard let track else { throw KinemaError("The video track could not be opened.") }
        if let picture = hit() { return picture }
        let random = keyframe || (t > .zero && lastRequest.map { t < $0 || t - $0 > info.frameRate.time(ofFrame: 10) } ?? true)
        lastRequest = t
        let reader: Reader
        if !keyframe, let i = streams.indices.filter({ streams[$0].next <= t && t - streams[$0].next <= info.frameRate.time(ofFrame: 10) }).max(by: { streams[$0].next < streams[$1].next }) {
            reader = streams.remove(at: i)
        } else {
            let target = t.cmTime
            let mapping = segments.first { !$0.isEmpty && CMTimeRangeContainsTime($0.timeMapping.target, time: target) }?.timeMapping
            let mediaTime = mapping.map { CMTimeMapTimeFromRangeToRange(target, fromRange: $0.target, toRange: $0.source) } ?? target
            let cursor = track.makeSampleCursor(presentationTimeStamp: mediaTime)
            // AVAssetReader must drain a range before it can be reconfigured. Bound random
            // requests by presentation timestamps, so the codec stays warm between jumps.
            if random, segments.count <= 1, let cursor, !info.isIntraOnly, let copy = cursor.copy() as? AVSampleCursor {
                if keyframe {
                    while !copy.currentSampleSyncInfo.sampleIsFullSync.boolValue {
                        try Task.checkCancellation()
                        if copy.stepInDecodeOrder(byCount: -1) == 0 { break }
                    }
                }
                func mapped(_ pts: CMTime) -> CMTime {
                    mapping.map { CMTimeMapTimeFromRangeToRange(pts, fromRange: $0.source, toRange: $0.target) } ?? pts
                }
                var start = mapped(copy.presentationTimeStamp)
                if MediaTime(start) > t, copy.stepInPresentationOrder(byCount: -1) != 0 { start = mapped(copy.presentationTimeStamp) }
                let requested = copy.copy() as? AVSampleCursor
                let end = copy.stepInPresentationOrder(byCount: 1) == 0 ? asset.info.duration.cmTime : mapped(copy.presentationTimeStamp)
                if start.isNumeric, end.isNumeric, start >= .zero, end > start, keyframe || (MediaTime(start) <= t && t < MediaTime(end)) {
                    if ["avc1", "hvc1", "hev1"].contains(info.codec), let requested {
                        if gop == nil { gop = GOPDecoder(av) }
                        if let decoded = try? gop?.frame(requested, info: info) {
                            var color = info.color
                            color.isFullRange = false
                            let frame = VideoFrame(pixelBuffer: decoded, time: MediaTime(start), color: color, rotationDegrees: info.rotationDegrees)
                            save(frame, MediaTime(end))
                            return frame
                        }
                        gop = nil
                        try Task.checkCancellation()
                    }
                    let range = CMTimeRange(start: start, end: end)
                    if let warm = seekReader, warm.reader.status == .reading {
                        warm.output.reset(forReadingTimeRanges: [NSValue(timeRange: range)])
                    } else {
                        seekReader = try Reader(av, track: track, info: info, start: start, duration: range.duration, random: true)
                    }
                    if let warm = seekReader {
                        var buffer: CVPixelBuffer?
                        while let sample = warm.output.copyNextSampleBuffer() {
                            if sample.presentationTimeStamp == start { buffer = sample.imageBuffer }
                        }
                        if let buffer {
                            var color = info.color
                            if !info.hasAlpha { color.isFullRange = false }
                            let frame = VideoFrame(pixelBuffer: buffer, time: MediaTime(start), color: color, rotationDegrees: info.rotationDegrees)
                            save(frame, MediaTime(end))
                            return frame
                        }
                        seekReader = nil
                    }
                }
            }
            if let cursor {
                if keyframe {
                    while !cursor.currentSampleSyncInfo.sampleIsFullSync.boolValue {
                        try Task.checkCancellation()
                        if cursor.stepInDecodeOrder(byCount: -1) == 0 { break }
                    }
                } else {
                    // Begin one presentation sample earlier so range rounding cannot skip a held VFR frame.
                    _ = cursor.stepInPresentationOrder(byCount: -1)
                }
            }
            let sourcePTS = cursor?.presentationTimeStamp ?? .zero
            let assetPTS = mapping.map { CMTimeMapTimeFromRangeToRange(sourcePTS, fromRange: $0.source, toRange: $0.target) } ?? sourcePTS
            let start = CMTimeMaximum(.zero, CMTimeMinimum(target, assetPTS))
            reader = try Reader(av, track: track, info: info, start: start)
            if streams.count >= 3 { streams.removeFirst() }
        }
        func nextPicture() -> VideoFrame? {
            while let sample = reader.output.copyNextSampleBuffer() {
                guard let buffer = sample.imageBuffer else { continue } // An edit boundary can be a marker-only buffer.
                var color = info.color
                if !info.hasAlpha { color.isFullRange = false }
                return VideoFrame(pixelBuffer: buffer, time: MediaTime(sample.presentationTimeStamp), color: color,
                                  rotationDegrees: info.rotationDegrees)
            }
            return nil
        }
        var current = reader.pending ?? nextPicture()
        while let picture = current {
            try Task.checkCancellation()
            let following = nextPicture()
            if following == nil, reader.reader.status == .failed { break }
            // A compressed sample's decode duration can differ from its display duration with B frames.
            // The next PTS defines the half-open display interval, including a held VFR frame.
            let end = following?.time ?? asset.info.duration
            save(picture, end)
            if keyframe || end > t || following == nil {
                if let following {
                    reader.pending = following
                    reader.next = following.time
                    streams.append(reader)
                }
                return picture
            }
            current = following
        }
        throw KinemaError("Couldn’t decode a frame of “\(asset.name)”: \(reader.reader.error?.localizedDescription ?? "the track ended").")
    }
}

private enum StillDecoder {
    static let context = CIContext(options: [.cacheIntermediates: false])
    static func frame(_ asset: MediaAsset, _ info: VideoStreamInfo, url: URL, index: Int = 0, time: MediaTime = .zero) throws -> VideoFrame {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let image = CGImageSourceCreateImageAtIndex(src, index, [kCGImageSourceShouldAllowFloat: true] as CFDictionary) else {
            throw KinemaError("Couldn’t decode “\(asset.name)”.")
        }
        let metadata = CGImageSourceCopyPropertiesAtIndex(src, index, nil) as? [CFString: Any]
        let input = CIImage(cgImage: image).oriented(forExifOrientation: metadata?[kCGImagePropertyOrientation] as? Int32 ?? 1)
        let buffer = try PixelBuffers.make(size: info.displaySize, format: info.bitDepth > 8 ? PixelFormats.rgba16Float : PixelFormats.bgra8)
        let space = CGColorSpace(name: info.color.primaries == .p3 ? CGColorSpace.displayP3 : CGColorSpace.sRGB)
        context.render(input, to: buffer, bounds: input.extent, colorSpace: space)
        return VideoFrame(pixelBuffer: buffer, time: time, color: info.color)
    }
}
