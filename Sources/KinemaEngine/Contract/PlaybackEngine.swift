// OWNER: lead (contract). The public API and its documented meaning are fixed. The body is a simple
// stand-in (one frame at a time, no read-ahead, no frame cache): the Engine workstream replaces it with
// the real scheduler behind the same signatures.
import Foundation
import KinemaAudio
import KinemaCore
import KinemaMedia
import KinemaRender

/// The shared machinery every engine and export uses: one media library (decoders, caches) and one compositor.
public final class EngineServices: Sendable {
    public let media: MediaLibrary
    public let compositor: Compositor

    public init(media: MediaLibrary = MediaLibrary(), compositor: Compositor) {
        self.media = media
        self.compositor = compositor
    }

    public convenience init() throws {
        self.init(compositor: try Compositor())
    }
}

public enum PlaybackQuality: Double, CaseIterable, Sendable {
    case full = 1
    case half = 0.5
    case quarter = 0.25
}

/// Keeps an observer registered for as long as it is alive. Cancel it (or let it go) to stop the calls.
public final class EngineObservation: @unchecked Sendable {
    private let lock = NSLock()
    private var onCancel: (@Sendable () -> Void)?

    init(_ onCancel: @escaping @Sendable () -> Void) { self.onCancel = onCancel }

    public func cancel() {
        let action = lock.withLock { () -> (@Sendable () -> Void)? in
            defer { onCancel = nil }
            return onCancel
        }
        action?()
    }

    deinit { cancel() }
}

extension Timeline {
    /// A one-clip timeline that plays `asset` from its first frame to its last, at the asset's own size
    /// and frame rate: what the source monitor's engine plays.
    public init(previewing asset: MediaAsset) {
        var settings = TimelineSettings()
        if let video = asset.info.video {
            settings.size = video.displaySize
            settings.frameRate = video.frameRate
        }
        self.init(name: asset.name, settings: settings, videoTrackCount: 1, audioTrackCount: 1)
        var clip = Clip(name: asset.name, content: .media(assetID: asset.id), start: .zero,
                        duration: asset.kind == .image ? MediaTime(seconds: 5) : max(asset.info.duration, MediaTime(ticks: 1)),
                        sourceLimit: asset.sourceLimit)
        if asset.hasVideo { videoTracks[0].clips = [clip] }
        if asset.hasAudio {
            clip.id = UUID()
            audioTracks[0].clips = [clip]
        }
    }
}
