@preconcurrency import AVFoundation
import Accelerate
import Synchronization
import KinemaCore

/// Bookkeeping is locked; finished mappings are immutable, including after eviction from the library.
final class SoundStore: @unchecked Sendable {
    private struct Key: Hashable { let id: UUID; let rate: Double }
    private struct Waiter {
        let context: WorkContext
        let progressive: Bool
        var continuation: CheckedContinuation<MappedSound, Error>?
    }
    private struct Job {
        let token: UUID
        let task: Task<Void, Never>
        var partial: MappedSound?
        var waiters: [UUID: Waiter]
    }
    private let lock = NSLock()
    private var latest: [UUID: MappedSound] = [:]
    private var jobs: [Key: Job] = [:]
    private let pressure = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .global(qos: .utility))
    init() {
        pressure.setEventHandler { [weak self] in
            guard let self else { return }
            lock.withLock { latest.removeAll() }
        }
        pressure.resume()
    }
    deinit { pressure.cancel() }

    func purge() { lock.withLock { latest.removeAll() } }
    func cached(_ id: UUID) -> MappedSound? { lock.withLock { latest[id] } }
    func forget(_ id: UUID) {
        let removed = lock.withLock {
            latest[id] = nil
            return jobs.keys.filter { $0.id == id }.compactMap { jobs.removeValue(forKey: $0) }
        }
        for job in removed {
            job.task.cancel()
            for subscriber in job.waiters.values { subscriber.continuation?.resume(throwing: CancellationError()) }
        }
    }

    func audio(_ asset: MediaAsset, _ rate: Double, directory: URL, context: WorkContext, progressive: Bool = false, completed: @escaping @Sendable () -> Void = {}) async throws -> MappedSound {
        try context.checkCancelled()
        guard asset.hasAudio else { throw KinemaError("“\(asset.name)” has no sound.") }
        guard rate.isFinite, (1...768_000).contains(rate), rate == rate.rounded() else { throw KinemaError("The audio sample rate is invalid.") }
        if let present = cached(asset.id), present.sampleRate == rate { DiskBudget.touch(present.cacheFile); return present }
        let key = Key(id: asset.id, rate: rate)
        let id = UUID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                var waiter = Waiter(context: context, progressive: progressive, continuation: continuation)
                lock.withLock {
                    if Task.isCancelled { continuation.resume(throwing: CancellationError()); return }
                    if let present = latest[key.id], present.sampleRate == rate { continuation.resume(returning: present); return }
                    if jobs[key] != nil {
                        if progressive, let partial = jobs[key]?.partial {
                            continuation.resume(returning: partial)
                            waiter.continuation = nil
                        }
                        jobs[key]?.waiters[id] = waiter
                        return
                    }
                    let token = UUID()
                    let task = Task.detached(priority: .utility) {
                        let shared = WorkContext(progress: { self.progress($0, for: key, token: token) }, isCancelled: {
                            let waiters = self.lock.withLock { self.jobs[key]?.token == token ? self.jobs[key]?.waiters : nil }
                            return waiters?.values.allSatisfy { $0.context.isCancelled() } ?? true
                        })
                        let result: Result<MappedSound, Error>
                        do { result = .success(try await MappedSound.conform(asset, rate: rate, directory: directory, context: shared) { partial in
                            self.publish(partial, key: key, token: token)
                        }) }
                        catch { result = .failure(error) }
                        completed()
                        self.finish(result, for: key, token: token)
                    }
                    jobs[key] = Job(token: token, task: task, waiters: [id: waiter])
                }
            }
        } onCancel: { self.cancel(id, for: key) }
    }

    func waveform(_ id: UUID) -> MappedSound? {
        lock.withLock { latest[id] ?? jobs.first { $0.key.id == id }?.value.partial }
    }

    private func publish(_ source: MappedSound, key: Key, token: UUID) {
        lock.withLock {
            guard var job = jobs[key], job.token == token, job.partial == nil else { return }
            job.partial = source
            for (id, waiter) in job.waiters where waiter.progressive {
                waiter.continuation?.resume(returning: source)
                job.waiters[id]?.continuation = nil
            }
            jobs[key] = job
        }
    }

    private func cancel(_ id: UUID, for key: Key) {
        let waiter = lock.withLock {
            let waiter = jobs[key]?.waiters.removeValue(forKey: id)
            if jobs[key]?.waiters.isEmpty == true { jobs.removeValue(forKey: key)?.task.cancel() }
            return waiter
        }
        waiter?.continuation?.resume(throwing: CancellationError())
    }

    private func progress(_ value: Double, for key: Key, token: UUID) {
        let waiters = lock.withLock { jobs[key]?.token == token ? jobs[key]?.waiters : nil }
        for (id, waiter) in waiters ?? [:] {
            if waiter.context.isCancelled() { cancel(id, for: key) }
            else { waiter.context.progress(value) }
        }
    }

    private func finish(_ result: Result<MappedSound, Error>, for key: Key, token: UUID) {
        let job: Job? = lock.withLock {
            guard jobs[key]?.token == token else { return nil }
            if case .success(let sound) = result { latest[key.id] = sound }
            return jobs.removeValue(forKey: key)
        }
        guard let job else { return }
        for waiter in job.waiters.values {
            if waiter.context.isCancelled() { waiter.continuation?.resume(throwing: CancellationError()) }
            else { waiter.continuation?.resume(with: result) }
        }
    }
}

/// One file per source/rate. Each plane contains PCM followed by a binary min/max tree over 128-sample blocks.
/// Construction uses a private staging inode. Only sealed mappings are published or shared.
final class MappedSound: AudioSampleSource, @unchecked Sendable {
    let cacheFile: URL
    let sampleRate: Double
    let channelCount: Int
    let frameCount: Int64
    private let available: Atomic<Int64>
    private let leaves: Int
    private let stride: Int
    private let mapped: UnsafeMutablePointer<Float>
    private let length: Int
    private static let block = 128

    private init(file: URL, rate: Double, channels: Int, frames: Int64, create: Bool, destination: URL? = nil) throws {
        guard (1...256).contains(channels), frames > 0, frames <= Int.max / (channels * 16) else {
            throw KinemaError("The sound has an unsupported channel count or duration.")
        }
        cacheFile = destination ?? file
        available = Atomic(create ? 0 : frames)
        frameCount = frames; channelCount = channels; sampleRate = rate
        let blocks = (Int(frames) + Self.block - 1) / Self.block
        leaves = blocks <= 1 ? 1 : 1 << (Int.bitWidth - (blocks - 1).leadingZeroBitCount)
        stride = Int(frames) + 4 * leaves
        length = channels * stride * 4
        let fd = open(file.path, create ? O_RDWR | O_CREAT | O_EXCL : O_RDONLY, S_IRUSR | S_IWUSR)
        guard fd >= 0 else { throw KinemaError("The audio cache file could not be opened.") }
        defer { close(fd) }
        var statInfo = stat()
        if create {
            // Reserve backing blocks before touching a writable mapping. A sparse file can otherwise
            // fault with SIGBUS when storage fills partway through a conform.
            var reservation = fstore_t(fst_flags: UInt32(F_ALLOCATEALL), fst_posmode: F_PEOFPOSMODE,
                                       fst_offset: 0, fst_length: off_t(length), fst_bytesalloc: 0)
            guard fcntl(fd, F_PREALLOCATE, &reservation) == 0 || (errno != ENOSPC && errno != EDQUOT) else {
                throw KinemaError("There is insufficient space for conformed audio.")
            }
            guard ftruncate(fd, off_t(length)) == 0 else { throw KinemaError("There is insufficient space for conformed audio.") }
        } else {
            guard fstat(fd, &statInfo) == 0, statInfo.st_size == length else { throw KinemaError("The cached audio is incomplete.") }
        }
        guard let address = mmap(nil, length, create ? PROT_READ | PROT_WRITE : PROT_READ, MAP_SHARED, fd, 0), address != MAP_FAILED else {
            throw KinemaError("The audio cache could not be mapped into memory.")
        }
        mapped = address.assumingMemoryBound(to: Float.self)
    }
    deinit { munmap(mapped, length) }

    func read(channel: Int, from frame: Int64, count: Int, into destination: UnsafeMutablePointer<Float>) {
        guard count > 0 else { return }
        let ready = available.load(ordering: .acquiring)
        guard channel >= 0, channel < channelCount, frame < ready, frame > -Int64(count) else {
            destination.update(repeating: 0, count: count); return
        }
        let first = max(0, Int(frame))
        let leading = max(0, -Int(frame))
        let n = min(count - leading, Int(ready) - first)
        if leading > 0 { destination.update(repeating: 0, count: leading) }
        (destination + leading).update(from: mapped + channel * stride + first, count: n)
        let tail = count - leading - n
        if tail > 0 { (destination + leading + n).update(repeating: 0, count: tail) }
    }

    static func conform(_ asset: MediaAsset, rate: Double, directory: URL, context: WorkContext, publish: @Sendable (MappedSound) -> Void = { _ in }) async throws -> MappedSound {
        let scope = FileScope(asset)
        defer { withExtendedLifetime(scope) {} }
        let channels = asset.info.audio?.channelCount ?? 0
        let frames = MediaTime.mulDiv(asset.info.duration.ticks, Int64(rate), MediaTime.ticksPerSecond, rounding: .toNearestOrAwayFromZero)
        let folder = directory.appending(path: "Audio")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let name = try DiskCache.key(scope.url, "planar-v2-\(rate)-\(frames)-\(channels)")
        let file = folder.appending(path: name)
        if let cached = try? MappedSound(file: file, rate: rate, channels: channels, frames: frames, create: false) {
            DiskBudget.touch(file); context.progress(1); return cached
        }
        let staging = folder.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: staging) }
        let source = try MappedSound(file: staging, rate: rate, channels: channels, frames: frames, create: true, destination: file)
        let nativeRate = asset.info.audio?.sampleRate ?? rate
        guard nativeRate.isFinite, (1...768_000).contains(nativeRate) else { throw KinemaError("The source sample rate is invalid.") }
        if nativeRate.rounded() == rate || asset.info.duration.seconds >= 30 {
            try await source.decode(scope.url, context: context, publish: publish)
        } else {
            let subcontext = WorkContext(progress: { context.progress(0.4 * $0) }, isCancelled: context.isCancelled)
            let original = try await conform(asset, rate: nativeRate.rounded(), directory: directory, context: subcontext)
            let converter = SincResampler(input: nativeRate, output: rate)
            for channel in 0..<channels {
                try converter.process(input: original.mapped + channel * original.stride, inputCount: Int(original.frameCount),
                                      output: source.mapped + channel * source.stride, count: Int(frames), context: context)
                context.progress(0.4 + 0.5 * Double(channel + 1) / Double(channels))
            }
        }
        try source.publishFrames(through: frames, context: context)
        try context.checkCancelled()
        guard rename(staging.path, file.path) == 0 else { throw KinemaError("The conformed audio could not be saved.") }
        context.progress(1)
        return source
    }

    private func decode(_ url: URL, context: WorkContext, publish: @Sendable (MappedSound) -> Void) async throws {
        let rate = sampleRate, channels = channelCount
        let av = AVURLAsset(url: url)
        guard let track = try await av.loadTracks(withMediaType: .audio).first else { throw KinemaError("The audio track could not be opened.") }
        let reader = try AVAssetReader(asset: av)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: rate,
            AVLinearPCMIsFloatKey: true, AVLinearPCMBitDepthKey: 32, AVLinearPCMIsNonInterleaved: false,
        ])
        output.alwaysCopiesSampleData = false
        reader.add(output)
        guard reader.startReading() else { throw KinemaError("The audio decoder could not start.") }
        defer { if reader.status == .reading { reader.cancelReading() } }
        while let sample = output.copyNextSampleBuffer() {
            try context.checkCancelled()
            if sample.numSamples == 0 { continue }
            let offset = CMTimeConvertScale(sample.presentationTimeStamp, timescale: Int32(rate), method: .roundHalfAwayFromZero).value
            guard let buffer = sample.dataBuffer, let format = sample.formatDescription,
                  let desc = CMAudioFormatDescriptionGetStreamBasicDescription(format)?.pointee,
                  desc.mChannelsPerFrame == channels, desc.mBytesPerFrame == 4 * channels else {
                throw KinemaError("The decoder returned an unsupported audio layout.")
            }
            // Some edit lists overlap packet timestamps. Never modify a sample already published.
            let ready = available.load(ordering: .relaxed)
            let skip = Int(max(0, ready - offset))
            let first = Int(max(ready, offset))
            let count = min(CMBlockBufferGetDataLength(buffer) / (4 * channels) - skip, Int(frameCount) - first)
            guard count > 0 else { continue }
            try buffer.withContiguousStorage { bytes in
                let samples = bytes.baseAddress!.assumingMemoryBound(to: Float.self) + skip * channels
                for c in 0..<channels {
                    var one: Float = 1
                    vDSP_vsmul(samples + c, vDSP_Stride(channels), &one, mapped + c * stride + first, 1, vDSP_Length(count))
                }
            }
            try publishFrames(through: Int64(first + count), context: context)
            if ready == 0 { publish(self) }
            context.progress(0.9 * Double(first + count) / Double(frameCount))
        }
        guard reader.status == .completed else { throw KinemaError("The sound could not be decoded completely.") }
    }

    // Complete nodes exactly once. Readers acquire the PCM and all complete subtrees
    // together, and scan at most two partial 128-frame leaves per waveform column.
    private func publishFrames(through end: Int64, context: WorkContext) throws {
        let first = Int(available.load(ordering: .relaxed)) / Self.block
        let limit = Int(end) / Self.block
        for channel in 0..<channelCount {
            let pcm = mapped + channel * stride
            let tree = pcm + Int(frameCount)
            for leaf in first..<limit {
                if leaf.isMultiple(of: 1024) { try context.checkCancelled() }
                var node = leaves + leaf
                vDSP_minv(pcm + leaf * Self.block, 1, tree + 2 * node, vDSP_Length(Self.block))
                vDSP_maxv(pcm + leaf * Self.block, 1, tree + 2 * node + 1, vDSP_Length(Self.block))
                while node > 1, !node.isMultiple(of: 2) {
                    node /= 2
                    tree[2 * node] = min(tree[4 * node], tree[4 * node + 2])
                    tree[2 * node + 1] = max(tree[4 * node + 1], tree[4 * node + 3])
                }
            }
        }
        available.store(end, ordering: .releasing)
    }

    func columns(_ range: TimeRange, _ columns: Int) -> [[WaveformColumn]] {
        guard columns > 0, range.duration > .zero else { return [] }
        let first = range.start.sampleIndex(at: sampleRate)
        let total = max(1, range.end.sampleIndex(at: sampleRate) - first)
        return (0..<channelCount).map { channel in
            (0..<columns).map { column in
                let a = first + MediaTime.mulDiv(total, Int64(column), Int64(columns), rounding: .down)
                let b = max(a + 1, first + MediaTime.mulDiv(total, Int64(column+1), Int64(columns), rounding: .down))
                return peak(channel, a, b)
            }
        }
    }

    private func peak(_ c: Int, _ first: Int64, _ last: Int64) -> WaveformColumn {
        let pcm = mapped + c * stride, tree = pcm + Int(frameCount)
        let ready = available.load(ordering: .acquiring)
        var l = Int(max(0, first)), r = Int(min(last, ready))
        guard l < r else { return WaveformColumn(min: 0, max: 0) }
        var low: Float = first < 0 || last > frameCount ? 0 : .infinity
        var high: Float = -low
        while l < r && l % Self.block != 0 { low = min(low, pcm[l]); high = max(high, pcm[l]); l += 1 }
        while l < r && r % Self.block != 0 { r -= 1; low = min(low, pcm[r]); high = max(high, pcm[r]) }
        l = leaves + l / Self.block; r = leaves + r / Self.block
        while l < r {
            if l % 2 == 1 { low = min(low, tree[2*l]); high = max(high, tree[2*l+1]); l += 1 }
            if r % 2 == 1 { r -= 1; low = min(low, tree[2*r]); high = max(high, tree[2*r+1]) }
            l /= 2; r /= 2
        }
        return WaveformColumn(min: low, max: high)
    }
}

private extension CMBlockBuffer {
    func withContiguousStorage(_ body: (UnsafeRawBufferPointer) -> Void) throws {
        let count = CMBlockBufferGetDataLength(self)
        var pointer: UnsafeMutablePointer<Int8>?
        if CMBlockBufferIsRangeContiguous(self, atOffset: 0, length: count),
           CMBlockBufferGetDataPointer(self, atOffset: 0, lengthAtOffsetOut: nil, totalLengthOut: nil, dataPointerOut: &pointer) == noErr, let pointer {
            body(UnsafeRawBufferPointer(start: pointer, count: count))
        } else {
            let scratch = UnsafeMutableRawPointer.allocate(byteCount: count, alignment: 16)
            defer { scratch.deallocate() }
            guard CMBlockBufferCopyDataBytes(self, atOffset: 0, dataLength: count, destination: scratch) == noErr else {
                throw KinemaError("The audio packet could not be read.")
            }
            body(UnsafeRawBufferPointer(start: scratch, count: count))
        }
    }
}
