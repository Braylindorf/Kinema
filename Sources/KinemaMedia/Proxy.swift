import PrismColorVideo
@preconcurrency import AVFoundation
import KinemaCore

/// Proxy scale relative to the original's display dimensions.
public enum ProxyScale: Sendable { case half, quarter }

/// Guarded by a lock; proxy and original always have separate decoder/cache identities.
final class ProxyAssets: @unchecked Sendable {
    private let lock = NSLock()
    private var byOriginal: [UUID: MediaAsset] = [:]
    private var knownURLs: [UUID: URL] = [:]
    private var enabled = false
    var useProxies: Bool {
        get { lock.withLock { enabled } }
        set { lock.withLock { enabled = newValue } }
    }
    func cached(_ asset: MediaAsset) -> MediaAsset? {
        lock.withLock { byOriginal[asset.id].flatMap { $0.url == asset.proxyURL ? $0 : nil } }
    }
    func register(_ asset: MediaAsset) { lock.withLock { knownURLs[asset.id] = asset.proxyURL } }
    var diskBytes: Int64 {
        let urls = lock.withLock { Set(knownURLs.values) }
        return urls.reduce(0) { $0 + Int64((try? $1.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) }
    }
    func load(_ asset: MediaAsset, url: URL) async throws -> MediaAsset {
        register(asset)
        if let cached = lock.withLock({ byOriginal[asset.id] }), cached.url == url { return cached }
        let inspected = try await MediaInspector.inspect(url)
        return lock.withLock {
            if let cached = byOriginal[asset.id], cached.url == url { return cached }
            byOriginal[asset.id] = inspected
            return inspected
        }
    }
    func forget(_ id: UUID) -> UUID? { lock.withLock { knownURLs[id] = nil; return byOriginal.removeValue(forKey: id)?.id } }
}

extension MediaLibrary {
    /// Reads the original unless the caller explicitly requests an attached proxy.
    public func frame(for asset: MediaAsset, at time: MediaTime, access: FrameAccess, useProxy: Bool) async throws -> VideoFrame {
        if useProxy, let url = asset.proxyURL { return try await pictures.frame(proxies.load(asset, url: url), time, access) }
        return try await pictures.frame(asset, time, access)
    }

    /// Builds a square-pixel ProRes Proxy picture stream in the project package; sound always reads from the original.
    /// Commit the returned asset to the project after this succeeds.
    public func makeProxy(for asset: MediaAsset, in projectURL: URL, scale: ProxyScale = .half,
                          context: WorkContext = WorkContext()) async throws -> MediaAsset {
        try await proxyQueue.acquire()
        defer { proxyQueue.release() }
        let task = Task.detached(priority: .utility) {
            guard asset.kind == .video, let info = asset.info.video else { throw KinemaError("Only movie footage can have a proxy.") }
            try context.checkCancelled()
            let scope = FileScope(asset)
            defer { withExtendedLifetime(scope) {} }
            let av = AVURLAsset(url: scope.url)
            guard let track = try await av.loadTracks(withMediaType: .video).first else { throw KinemaError("The video track could not be opened.") }
            let (formats, range, transform) = try await track.load(.formatDescriptions, .timeRange, .preferredTransform)
            let display = info.displaySize.scaled(by: scale == .half ? 0.5 : 0.25)
            let turned = info.rotationDegrees == 90 || info.rotationDegrees == 270
            let size = turned ? PixelSize(width: display.height, height: display.width) : display
            let folder = projectURL.appending(path: "Proxies")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let url = folder.appending(path: "\(asset.id)-\(UUID().uuidString).mov")
            let reader = try AVAssetReader(asset: av)
            let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
                kCVPixelBufferWidthKey as String: size.width, kCVPixelBufferHeightKey as String: size.height,
                kCVPixelBufferPixelFormatTypeKey as String: info.bitDepth > 8 ? PixelFormats.yuv10 : PixelFormats.yuv8,
                kCVPixelBufferIOSurfacePropertiesKey as String: [:],
            ])
            output.alwaysCopiesSampleData = false
            reader.add(output)
            guard reader.startReading() else { throw KinemaError("The proxy decoder could not start.") }
            defer { if reader.status == .reading { reader.cancelReading() } }
            var signal = info.color.prismSignal
            if let format = formats.first {
                let original = MediaInspector.videoSignal(format)
                if original.primaries != .unspecified { signal.primaries = original.primaries }
                if original.transfer != .unspecified { signal.transfer = original.transfer }
                if original.matrix != .unspecified && original.matrix != .identity { signal.matrix = original.matrix }
            }
            let tags = try VideoColorBridge.colorProperties(for: signal)
            let rotation = CGAffineTransform(a: transform.a, b: transform.b, c: transform.c, d: transform.d, tx: 0, ty: 0)
            let bounds = CGRect(x: 0, y: 0, width: size.width, height: size.height).applying(rotation)
            var orientation = rotation
            orientation.tx = -bounds.minX; orientation.ty = -bounds.minY
            let writer = try MovieWriter(url: url, settings: ExportSettings(container: .mov, videoCodec: .proRes422Proxy, includeAudio: false),
                                         size: size, frameRate: info.frameRate, audioSampleRate: 48_000, audioChannelCount: 2,
                                         transform: orientation, colorProperties: tags)
            do {
                while let sample = output.copyNextSampleBuffer() {
                    try context.checkCancelled()
                    guard let buffer = sample.imageBuffer else { continue }
                    let pts = MediaTime(sample.presentationTimeStamp)
                    try await writer.append(VideoFrame(pixelBuffer: buffer, time: pts), at: pts)
                    context.progress(min(1, pts.seconds / max(0.001, asset.info.duration.seconds)))
                }
                guard reader.status == .completed else { throw KinemaError("The proxy could not be decoded completely.") }
                try await writer.finish(videoEnd: MediaTime(range.end))
                try context.checkCancelled()
            } catch { writer.cancel(); throw error }
            var updated = asset
            updated.proxyURL = url
            self.proxies.register(updated)
            context.progress(1)
            return updated
        }
        return try await withTaskCancellationHandler(operation: { try await task.value }, onCancel: { task.cancel() })
    }
}

extension MediaLibrary {
    /// Enables attached proxies for editing. Export requests carry an asset with no proxy URL.
    public var useProxies: Bool {
        get { proxies.useProxies }
        set { proxies.useProxies = newValue }
    }

    /// Uses a scaled decoder surface when the requested display height is below native resolution.
    public func frame(for asset: MediaAsset, at time: MediaTime, access: FrameAccess, maxPixelHeight: Int?) async throws -> VideoFrame {
        if proxies.useProxies, let url = asset.proxyURL {
            do {
                let proxy = try await proxies.load(asset, url: url)
                return try await pictures.frame(pictures.variant(proxy, height: maxPixelHeight), time, access)
            } catch { try Task.checkCancellation() }
        }
        return try await pictures.frame(pictures.variant(asset, height: maxPixelHeight), time, access)
    }

    /// Validates a proxy before returning the project value to persist.
    public func attachProxy(at url: URL, to asset: MediaAsset) async throws -> MediaAsset {
        var updated = asset
        updated.proxyURL = url
        let proxy = try await proxies.load(updated, url: url)
        guard proxy.hasVideo, asset.hasVideo, let video = asset.info.video,
              abs((proxy.info.duration - asset.info.duration).ticks) <= video.frameRate.frameDuration.ticks else {
            throw KinemaError("The proxy must have a picture track with the original duration.")
        }
        return updated
    }

    /// Detaching leaves the requested proxy on disk.
    public func detachProxy(from asset: MediaAsset) -> MediaAsset {
        if let id = proxies.forget(asset.id) { pictures.forget(id) }
        var updated = asset
        updated.proxyURL = nil
        return updated
    }
}

/// One transcode at a time. Waiting tasks can be cancelled without opening a reader.
final class ProxyQueue: @unchecked Sendable {
    private let lock = NSLock()
    private var busy = false
    private var waiters: [(UUID, CheckedContinuation<Void, Error>)] = []
    func acquire() async throws {
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                lock.withLock {
                    if Task.isCancelled { continuation.resume(throwing: CancellationError()) }
                    else if busy { waiters.append((id, continuation)) }
                    else { busy = true; continuation.resume() }
                }
            }
        } onCancel: {
            self.lock.withLock {
                if let index = self.waiters.firstIndex(where: { $0.0 == id }) {
                    self.waiters.remove(at: index).1.resume(throwing: CancellationError())
                }
            }
        }
    }
    func release() {
        lock.withLock {
            if waiters.isEmpty { busy = false } else { waiters.removeFirst().1.resume() }
        }
    }
}
