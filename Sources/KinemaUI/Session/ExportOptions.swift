// OWNER: App workstream (A1). The export dialog's choices and how they become `ExportSettings`: the
// Engine's presets as starting points, the codecs each container can hold, size and rate choices, range,
// and an estimated file size.
import Foundation
import KinemaCore
import KinemaEngine
import KinemaMedia

/// What the export dialog shows and edits. A value, so the dialog is a pure function of it and tests can
/// check every mapping.
nonisolated public struct ExportOptions: Hashable, Sendable {
    public enum SizeChoice: Hashable, Sendable {
        case matchSequence
        case preset(PixelSize)
        case custom(PixelSize)
    }

    public enum RangeChoice: String, Hashable, Sendable, CaseIterable {
        case entireSequence, inToOut
    }

    public var container: ContainerFormat = .mp4
    public var videoCodec: VideoCodec = .h264
    public var size: SizeChoice = .matchSequence
    /// Nil = the sequence's rate.
    public var frameRate: FrameRate?
    /// Megabits per second for H.264 and HEVC. Nil = automatic (`MovieWriter.defaultBitRate`).
    public var videoMegabits: Double?
    public var audioCodec: AudioCodec = .aac
    public var audioBitRate = 256_000
    public var includeVideo = true
    public var includeAudio = true
    public var range: RangeChoice = .entireSequence
    /// The file extension the chosen preset asks for (".wav" for audio-only PCM), when it has one.
    public var presetExtension: String?

    public init() {}

    // MARK: Rules

    /// The codecs `container` can carry. MP4 holds the delivery codecs; MOV holds those and ProRes.
    public static func codecs(for container: ContainerFormat) -> [VideoCodec] {
        container == .mp4 ? [.h264, .hevc, .hevc10] : VideoCodec.allCases
    }

    public static func audioCodecs(for container: ContainerFormat) -> [AudioCodec] {
        container == .mp4 ? [.aac] : AudioCodec.allCases
    }

    public var usesBitRate: Bool { [.h264, .hevc, .hevc10].contains(videoCodec) }

    /// Keeps the codecs legal after the container changes.
    public mutating func normalize() {
        if !Self.codecs(for: container).contains(videoCodec) { videoCodec = Self.codecs(for: container)[0] }
        if !Self.audioCodecs(for: container).contains(audioCodec) { audioCodec = .aac }
        if !includeVideo && !includeAudio { includeVideo = true }
    }

    public static let sizePresets: [PixelSize] = [
        PixelSize(width: 3840, height: 2160), .hd1080, PixelSize(width: 1280, height: 720),
        PixelSize(width: 1080, height: 1920), PixelSize(width: 1080, height: 1080),
    ]

    public static let audioBitRates = [128_000, 192_000, 256_000, 320_000]

    // MARK: Mapping

    /// The settings `Exporter` takes.
    public func settings(for timeline: Timeline) -> ExportSettings {
        var options = self
        options.normalize()
        let size: PixelSize? = switch options.size {
        case .matchSequence: nil
        case .preset(let size), .custom(let size): size.scaled(by: 1)
        }
        return ExportSettings(container: options.container, videoCodec: options.videoCodec,
                              size: size == timeline.settings.size ? nil : size, frameRate: options.frameRate,
                              videoBitRate: options.usesBitRate ? options.videoMegabits.map { Int(($0 * 1_000_000).rounded()) } : nil,
                              audioCodec: options.audioCodec, audioBitRate: options.audioBitRate,
                              includeVideo: options.includeVideo, includeAudio: options.includeAudio)
    }

    public func outputSize(for timeline: Timeline) -> PixelSize {
        settings(for: timeline).size ?? timeline.settings.size
    }

    /// The span exported, or nil when there's nothing to export. In to Out needs both marks.
    public func timeRange(for timeline: Timeline) -> TimeRange? {
        switch range {
        case .entireSequence:
            return timeline.duration > .zero ? TimeRange(start: .zero, duration: timeline.duration) : nil
        case .inToOut:
            guard let a = timeline.inPoint, let b = timeline.outPoint, b > a else { return nil }
            return TimeRange(start: a, end: b)
        }
    }

    /// The file extension: the preset's, or the container's.
    public var fileExtension: String { presetExtension ?? (container == .mp4 ? "mp4" : "mov") }

    // MARK: Estimate

    /// Bits per second of the video stream: the chosen or automatic rate for H.264/HEVC; for ProRes,
    /// Apple's published target data rates (ProRes white paper, 2022: 1920×1080 at 29.97 fps — Proxy 45,
    /// LT 102, 422 147, HQ 220, 4444 330 Mb/s) scaled by pixels per second.
    public func videoBitsPerSecond(for timeline: Timeline) -> Double {
        guard includeVideo else { return 0 }
        let settings = settings(for: timeline)
        let size = settings.size ?? timeline.settings.size
        let rate = settings.frameRate ?? timeline.frameRate
        if let bitRate = settings.videoBitRate { return Double(bitRate) }
        let reference = Double(1920 * 1080) * 29.97
        let scale = Double(size.width * size.height) * rate.fps / reference
        switch videoCodec {
        case .h264, .hevc, .hevc10: return Double(MovieWriter.defaultBitRate(size: size, frameRate: rate, codec: videoCodec))
        case .proRes422Proxy: return 45e6 * scale
        case .proRes422LT: return 102e6 * scale
        case .proRes422: return 147e6 * scale
        case .proRes422HQ: return 220e6 * scale
        case .proRes4444: return 330e6 * scale
        }
    }

    public func audioBitsPerSecond(for timeline: Timeline) -> Double {
        guard includeAudio else { return 0 }
        let channels = Double(timeline.settings.audioChannelCount)
        switch audioCodec {
        case .aac: return Double(audioBitRate)
        case .pcm16: return timeline.settings.audioSampleRate * channels * 16
        case .pcm24: return timeline.settings.audioSampleRate * channels * 24
        }
    }

    /// The expected file size in bytes (stream data plus about 0.5% container overhead).
    public func estimatedBytes(for timeline: Timeline) -> Int64 {
        guard let range = timeRange(for: timeline) else { return 0 }
        let bits = (videoBitsPerSecond(for: timeline) + audioBitsPerSecond(for: timeline)) * range.duration.seconds
        return Int64((bits / 8 * 1.005).rounded())
    }
}

nonisolated extension ExportOptions {
    /// The dialog's choices for one of the Engine's `ExportPreset`s (its settings and file extension).
    public init(preset: ExportPreset) {
        self.init(settings: preset.settings)
        presetExtension = preset.filenameExtension
    }

    /// The dialog's choices for `settings`.
    public init(settings: ExportSettings) {
        self.init()
        container = settings.container
        videoCodec = settings.videoCodec
        size = settings.size.map { size in Self.sizePresets.contains(size) ? .preset(size) : .custom(size) } ?? .matchSequence
        frameRate = settings.frameRate
        videoMegabits = settings.videoBitRate.map { Double($0) / 1_000_000 }
        audioCodec = settings.audioCodec
        audioBitRate = settings.audioBitRate
        includeVideo = settings.includeVideo
        includeAudio = settings.includeAudio
        normalize()
    }
}

nonisolated extension VideoCodec {
    public var uiLabel: String {
        switch self {
        case .h264: "H.264"
        case .hevc: "HEVC (H.265)"
        case .hevc10: "HEVC 10-bit"
        case .proRes422: "Apple ProRes 422"
        case .proRes422HQ: "Apple ProRes 422 HQ"
        case .proRes422LT: "Apple ProRes 422 LT"
        case .proRes422Proxy: "Apple ProRes 422 Proxy"
        case .proRes4444: "Apple ProRes 4444"
        }
    }
}

nonisolated extension AudioCodec {
    public var uiLabel: String {
        switch self {
        case .aac: "AAC"
        case .pcm16: "Uncompressed 16-bit"
        case .pcm24: "Uncompressed 24-bit"
        }
    }
}

nonisolated extension ContainerFormat {
    public var uiLabel: String { self == .mp4 ? "MPEG-4 (.mp4)" : "QuickTime (.mov)" }
}

nonisolated extension FrameRate {
    /// "29.97 fps", "24 fps".
    public var uiLabel: String {
        var text = String(format: "%.3f", fps)
        while text.hasSuffix("0") { text.removeLast() }
        if text.hasSuffix(".") { text.removeLast() }
        return "\(text) fps"
    }
}

nonisolated extension PixelSize {
    public var uiLabel: String { "\(width) × \(height)" }
}

/// Byte counts as people read them ("1.4 GB").
nonisolated public enum ByteText {
    public static func string(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
}
