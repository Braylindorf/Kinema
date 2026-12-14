import CoreVideo
import Foundation
import KinemaCore
import KinemaMedia
import KinemaRender

protocol FrameProvider: Sendable {
    func cachedFrame(for asset: MediaAsset, at time: MediaTime) -> VideoFrame?
    func frame(for asset: MediaAsset, at time: MediaTime, access: FrameAccess) async throws -> VideoFrame
    func preroll(_ asset: MediaAsset, at time: MediaTime, rate: Double)
}

extension MediaLibrary: FrameProvider {}

protocol FrameRenderer: Sendable {
    func render(_ composition: FrameComposition, sources: SourceFrames, options: RenderOptions) async throws -> VideoFrame
}

extension Compositor: FrameRenderer {}

struct FramePipeline: Sendable {
    let media: any FrameProvider
    let renderer: any FrameRenderer

    init(media: any FrameProvider, renderer: any FrameRenderer) {
        self.media = media
        self.renderer = renderer
    }

    init(_ services: EngineServices) {
        self.init(media: services.media, renderer: services.compositor)
    }

    /// Holds the indexed Core resolver and matching asset references for one project revision.
    struct ProjectFrames: Sendable {
        let resolver: FrameResolver
        private let assets: [UUID: MediaAsset]

        init(_ project: Project) {
            resolver = FrameResolver(project: project)
            assets = Dictionary(project.assets.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        }

        func request(_ timeline: Timeline, time: MediaTime, options: RenderOptions) -> Request {
            request(resolver.composition(timeline: timeline, time: time), options: options)
        }

        func request(_ composition: FrameComposition, options: RenderOptions, originalsOnly: Bool = false) -> Request {
            Request(composition, options: options, originalsOnly: originalsOnly) { assets[$0] }
        }
    }

    struct Request: Hashable, Sendable {
        // Names, bins and source marks do not change the picture.
        struct SourceIdentity: Hashable, Sendable {
            let url: URL
            let proxyURL: URL?
            let info: VideoStreamInfo?
            let fileSize: Int64
        }

        private(set) var composition: FrameComposition
        let options: RenderOptions
        let identities: [UUID: SourceIdentity]
        let assets: [UUID: MediaAsset]
        let requests: Set<MediaFrameRequest>

        init(_ composition: FrameComposition, project: Project, options: RenderOptions, originalsOnly: Bool = false) {
            self.init(composition, options: options, originalsOnly: originalsOnly, asset: project.asset)
        }

        init(_ composition: FrameComposition, options: RenderOptions, originalsOnly: Bool,
             asset: (UUID) -> MediaAsset?) {
            self.composition = composition
            self.options = options
            requests = composition.mediaRequests
            var assets: [UUID: MediaAsset] = [:]
            for request in requests where assets[request.assetID] == nil {
                guard var asset = asset(request.assetID) else { continue }
                if originalsOnly { asset.proxyURL = nil }
                assets[request.assetID] = asset
            }
            self.assets = assets
            identities = assets.mapValues {
                SourceIdentity(url: $0.url, proxyURL: $0.proxyURL, info: $0.info.video, fileSize: $0.info.fileSize)
            }
        }

        var reusablePicture: Self {
            guard let picture = composition.withoutPresentationTime else { return self }
            var key = self
            key.composition = picture
            return key
        }

        static func == (a: Self, b: Self) -> Bool {
            a.composition == b.composition && a.options == b.options && a.identities == b.identities
        }

        func hash(into hasher: inout Hasher) {
            hasher.combine(composition)
            hasher.combine(options)
            hasher.combine(identities)
        }
    }

    struct Decoded: Sendable {
        let request: Request
        let sources: SourceFrames
        let failures: [UUID: KinemaError]
        let elapsed: Duration
    }

    func preroll(_ request: Request, rate: Double) {
        for source in request.requests {
            guard let asset = request.assets[source.assetID],
                  media.cachedFrame(for: asset, at: source.time) == nil else { continue }
            media.preroll(asset, at: source.time, rate: rate)
        }
    }

    func decode(_ request: Request, access: FrameAccess, strict: Bool) async throws -> Decoded {
        let started = ContinuousClock.now
        var sources = SourceFrames()
        var misses: [(MediaFrameRequest, MediaAsset)] = []
        for source in request.requests {
            guard let asset = request.assets[source.assetID] else { continue }
            if let cached = media.cachedFrame(for: asset, at: source.time) {
                sources[source] = cached
            } else {
                misses.append((source, asset))
            }
        }
        let failures = try await withThrowingTaskGroup(of: (MediaFrameRequest, Result<VideoFrame, KinemaError>).self) { group in
            for (source, asset) in misses {
                group.addTask {
                    try Task.checkCancellation()
                    do {
                        return (source, .success(try await media.frame(for: asset, at: source.time, access: access)))
                    } catch is CancellationError {
                        throw CancellationError()
                    } catch {
                        let failure = error as? KinemaError ?? KinemaError("Couldn't decode “\(asset.name)”: \(error.localizedDescription)")
                        if strict { throw failure }
                        return (source, .failure(failure))
                    }
                }
            }
            var failures: [UUID: KinemaError] = [:]
            for try await (source, result) in group {
                switch result {
                case .success(let frame): sources[source] = frame
                case .failure(let error): failures[source.assetID] = error
                }
            }
            return failures
        }
        try Task.checkCancellation()
        return Decoded(request: request, sources: sources, failures: failures, elapsed: started.duration(to: .now))
    }

    func compositeForExport(_ decoded: Decoded, codec: VideoCodec) async throws -> VideoFrame {
        try Task.checkCancellation()
        if let compositor = renderer as? Compositor, [.h264, .hevc, .hevc10].contains(codec) {
            return try await compositor.renderForEncoding(decoded.request.composition, sources: decoded.sources,
                                                          options: decoded.request.options, tenBit: codec == .hevc10)
        }
        return try await composite(decoded)
    }

    func composite(_ decoded: Decoded, measure: (@Sendable (Double, Double) -> Void)? = nil) async throws -> VideoFrame {
        try Task.checkCancellation()
        if let measure, let compositor = renderer as? Compositor {
            return try await compositor.renderMeasured(decoded.request.composition, sources: decoded.sources,
                                                       options: decoded.request.options, measure: measure)
        }
        return try await renderer.render(decoded.request.composition, sources: decoded.sources, options: decoded.request.options)
    }
}

/// Used on the engine's worker queue. Pixel buffers are shared with whoever presents them.
struct RenderedFrameCache {
    private struct Entry {
        let frame: VideoFrame
        let bytes: Int
        var age: UInt64
    }

    static var defaultBudget: Int { Int(min(192 << 20, ProcessInfo.processInfo.physicalMemory / 100)) }
    let budget: Int
    private var age: UInt64 = 0
    private var bytes = 0
    private var entries: [FramePipeline.Request: Entry] = [:]

    init(budget: Int = Self.defaultBudget) { self.budget = budget }

    mutating func frame(for request: FramePipeline.Request) -> VideoFrame? {
        let key = request.reusablePicture
        guard var entry = entries[key] else { return nil }
        age &+= 1
        entry.age = age
        entries[key] = entry
        let frame = entry.frame
        if frame.time == request.composition.time { return frame }
        return VideoFrame(pixelBuffer: frame.pixelBuffer, time: request.composition.time,
                          color: frame.color, rotationDegrees: frame.rotationDegrees)
    }

    mutating func insert(_ frame: VideoFrame, for request: FramePipeline.Request) {
        let key = request.reusablePicture
        let size = max(CVPixelBufferGetDataSize(frame.pixelBuffer),
                       CVPixelBufferGetBytesPerRow(frame.pixelBuffer) * frame.size.height)
        guard size > 0, size <= budget else { return }
        if let old = entries.removeValue(forKey: key) { bytes -= old.bytes }
        while bytes + size > budget,
              let oldest = entries.min(by: { $0.value.age < $1.value.age }) {
            bytes -= oldest.value.bytes
            entries[oldest.key] = nil
        }
        age &+= 1
        entries[key] = Entry(frame: frame, bytes: size, age: age)
        bytes += size
    }

    mutating func removeAll() {
        entries.removeAll()
        bytes = 0
    }
}


private extension FrameComposition {
    var withoutPresentationTime: FrameComposition? {
        var picture = self
        picture.time = .zero
        for index in items.indices {
            guard case .layer(var layer) = items[index], layer.effects.isEmpty else { return nil }
            if case .nested(let nested) = layer.source {
                guard let normalized = nested.withoutPresentationTime else { return nil }
                layer.source = .nested(normalized)
                picture.items[index] = .layer(layer)
            }
        }
        return picture
    }
}
