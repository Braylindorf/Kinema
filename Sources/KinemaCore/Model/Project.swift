// OWNER: lead (contract)
import Foundation

public enum MediaKind: String, Codable, Sendable {
    case video, audio, image
}

public enum ColorPrimaries: String, Codable, Sendable {
    case rec709, rec601, p3, rec2020, unknown
}

public enum TransferFunction: String, Codable, Sendable {
    case rec709, srgb, pq, hlg, linear, unknown
}

public enum YCbCrMatrix: String, Codable, Sendable {
    case rec709, rec601, rec2020, unknown
}

/// How a picture's numbers map to light. Carried from the file to the compositor, which converts
/// everything to the working space (see AGENTS.md "Picture conventions").
public struct ColorInfo: Hashable, Codable, Sendable {
    public var primaries: ColorPrimaries
    public var transfer: TransferFunction
    public var matrix: YCbCrMatrix
    /// True when luma uses the full 0…255 range rather than video range 16…235.
    public var isFullRange: Bool

    public init(primaries: ColorPrimaries = .rec709, transfer: TransferFunction = .rec709, matrix: YCbCrMatrix = .rec709,
                isFullRange: Bool = false) {
        self.primaries = primaries
        self.transfer = transfer
        self.matrix = matrix
        self.isFullRange = isFullRange
    }

    public static let rec709 = ColorInfo()
    public static let sRGB = ColorInfo(primaries: .rec709, transfer: .srgb, matrix: .rec709, isFullRange: true)

    public var isHDR: Bool { transfer == .pq || transfer == .hlg }
}

public struct VideoStreamInfo: Hashable, Codable, Sendable {
    /// The encoded frame size.
    public var encodedSize: PixelSize
    /// The size it shows at: after rotation, pixel aspect ratio and clean aperture.
    public var displaySize: PixelSize
    public var frameRate: FrameRate
    /// Clockwise quarter turns to apply to decoded frames for display: 0, 90, 180 or 270.
    public var rotationDegrees: Int
    /// Four-character code of the codec ("avc1", "hvc1", "apcn").
    public var codec: String
    public var bitDepth: Int
    public var hasAlpha: Bool
    public var color: ColorInfo
    /// True when every frame is a key frame (ProRes, MJPEG): scrubbing needs no decode-ahead.
    public var isIntraOnly: Bool

    public init(encodedSize: PixelSize, displaySize: PixelSize, frameRate: FrameRate, rotationDegrees: Int = 0,
                codec: String = "", bitDepth: Int = 8, hasAlpha: Bool = false, color: ColorInfo = .rec709, isIntraOnly: Bool = false) {
        self.encodedSize = encodedSize
        self.displaySize = displaySize
        self.frameRate = frameRate
        self.rotationDegrees = rotationDegrees
        self.codec = codec
        self.bitDepth = bitDepth
        self.hasAlpha = hasAlpha
        self.color = color
        self.isIntraOnly = isIntraOnly
    }
}

public struct AudioStreamInfo: Hashable, Codable, Sendable {
    public var sampleRate: Double
    public var channelCount: Int
    public var codec: String

    public init(sampleRate: Double, channelCount: Int, codec: String = "") {
        self.sampleRate = sampleRate
        self.channelCount = channelCount
        self.codec = codec
    }
}

/// What a file contains, read once on import.
public struct MediaInfo: Hashable, Codable, Sendable {
    /// Still images report zero: they last as long as their clip.
    public var duration: MediaTime
    public var video: VideoStreamInfo?
    public var audio: AudioStreamInfo?
    /// The timecode of the first frame, when the file carries one.
    public var startTimecode: MediaTime?
    public var fileSize: Int64

    public init(duration: MediaTime, video: VideoStreamInfo? = nil, audio: AudioStreamInfo? = nil,
                startTimecode: MediaTime? = nil, fileSize: Int64 = 0) {
        self.duration = duration
        self.video = video
        self.audio = audio
        self.startTimecode = startTimecode
        self.fileSize = fileSize
    }
}

/// A file in the project.
public struct MediaAsset: Identifiable, Hashable, Codable, Sendable {
    public var id: UUID
    public var name: String
    public var url: URL
    /// A security-scoped or plain bookmark, so the file is found again after it moves.
    public var bookmark: Data?
    public var kind: MediaKind
    public var info: MediaInfo
    /// The bin it sits in; nil = the project's top level.
    public var binID: UUID?
    public var label: LabelColor?
    /// A lighter stand-in file for editing, when one has been made. Export always uses `url`.
    public var proxyURL: URL?
    /// The In and Out marks set in the source monitor.
    public var markIn: MediaTime?
    public var markOut: MediaTime?

    public init(id: UUID = UUID(), name: String, url: URL, kind: MediaKind, info: MediaInfo) {
        self.id = id
        self.name = name
        self.url = url
        self.bookmark = nil
        self.kind = kind
        self.info = info
        self.binID = nil
        self.label = nil
        self.proxyURL = nil
        self.markIn = nil
        self.markOut = nil
    }

    public var hasVideo: Bool { info.video != nil }
    public var hasAudio: Bool { info.audio != nil }

    /// The source range a clip of this asset may use: nil (unlimited) for stills.
    public var sourceLimit: TimeRange? {
        kind == .image ? nil : TimeRange(start: .zero, duration: info.duration)
    }
}

/// A folder in the project panel.
public struct Bin: Identifiable, Hashable, Codable, Sendable {
    public var id: UUID
    public var name: String
    public var parentID: UUID?

    public init(id: UUID = UUID(), name: String, parentID: UUID? = nil) {
        self.id = id
        self.name = name
        self.parentID = parentID
    }
}

/// Everything a project file holds. A value: copy it freely, snapshot it for undo.
public struct Project: Hashable, Codable, Sendable {
    public static let currentFormatVersion = 1

    public var formatVersion: Int
    public var id: UUID
    public var name: String
    public var assets: [MediaAsset]
    public var bins: [Bin]
    public var timelines: [Timeline]

    public init(id: UUID = UUID(), name: String = "Untitled") {
        formatVersion = Self.currentFormatVersion
        self.id = id
        self.name = name
        assets = []
        bins = []
        timelines = []
    }

    public func asset(_ id: UUID) -> MediaAsset? { assets.first { $0.id == id } }
    public func timeline(_ id: UUID) -> Timeline? { timelines.first { $0.id == id } }

    public mutating func updateTimeline(_ id: UUID, _ body: (inout Timeline) -> Void) {
        guard let index = timelines.firstIndex(where: { $0.id == id }) else { return }
        body(&timelines[index])
    }
}

extension Clip {
    /// A clip of `asset` starting at `start`, using the asset's In/Out marks when set, else all of it.
    /// Still images get `stillDuration`.
    public init(asset: MediaAsset, start: MediaTime, stillDuration: MediaTime = MediaTime(seconds: 5)) {
        let markIn = asset.markIn ?? .zero
        let available = asset.kind == .image ? stillDuration : (asset.markOut ?? asset.info.duration) - markIn
        self.init(name: asset.name, content: .media(assetID: asset.id), start: start,
                  duration: max(available, MediaTime(ticks: 1)), sourceStart: asset.kind == .image ? .zero : markIn,
                  sourceLimit: asset.sourceLimit)
    }
}

// MARK: - Export

public enum VideoCodec: String, Codable, CaseIterable, Sendable {
    case h264, hevc, hevc10, proRes422, proRes422HQ, proRes422LT, proRes422Proxy, proRes4444
}

public enum AudioCodec: String, Codable, CaseIterable, Sendable {
    case aac, pcm16, pcm24
}

public enum ContainerFormat: String, Codable, CaseIterable, Sendable {
    case mov, mp4
}

public struct ExportSettings: Hashable, Codable, Sendable {
    public var container: ContainerFormat
    public var videoCodec: VideoCodec
    /// Nil = the timeline's size.
    public var size: PixelSize?
    /// Nil = the timeline's frame rate.
    public var frameRate: FrameRate?
    /// Target bit rate in bits per second for H.264 and HEVC. Nil = chosen from size and frame rate.
    public var videoBitRate: Int?
    public var audioCodec: AudioCodec
    public var audioBitRate: Int
    public var includeVideo: Bool
    public var includeAudio: Bool

    public init(container: ContainerFormat = .mp4, videoCodec: VideoCodec = .h264, size: PixelSize? = nil,
                frameRate: FrameRate? = nil, videoBitRate: Int? = nil, audioCodec: AudioCodec = .aac,
                audioBitRate: Int = 256_000, includeVideo: Bool = true, includeAudio: Bool = true) {
        self.container = container
        self.videoCodec = videoCodec
        self.size = size
        self.frameRate = frameRate
        self.videoBitRate = videoBitRate
        self.audioCodec = audioCodec
        self.audioBitRate = audioBitRate
        self.includeVideo = includeVideo
        self.includeAudio = includeAudio
    }
}

// MARK: - Forward-compatible decoding (Core workstream; see LenientDecoding.swift)

extension ColorInfo {
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(primaries: c.lenient(.primaries, or: .unknown), transfer: c.lenient(.transfer, or: .unknown),
                  matrix: c.lenient(.matrix, or: .unknown), isFullRange: try c.value(.isFullRange, or: false))
    }
}

extension VideoStreamInfo {
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let size = try c.value(.encodedSize, or: PixelSize(width: 0, height: 0))
        self.init(encodedSize: size, displaySize: try c.value(.displaySize, or: size),
                  frameRate: try c.value(.frameRate, or: .fps30), rotationDegrees: try c.value(.rotationDegrees, or: 0),
                  codec: try c.value(.codec, or: ""), bitDepth: try c.value(.bitDepth, or: 8),
                  hasAlpha: try c.value(.hasAlpha, or: false), color: try c.value(.color, or: .rec709),
                  isIntraOnly: try c.value(.isIntraOnly, or: false))
    }
}

extension AudioStreamInfo {
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(sampleRate: try c.value(.sampleRate, or: 48_000), channelCount: try c.value(.channelCount, or: 2),
                  codec: try c.value(.codec, or: ""))
    }
}

extension MediaInfo {
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(duration: try c.value(.duration, or: .zero), video: c.lenientOptional(.video), audio: c.lenientOptional(.audio),
                  startTimecode: try c.decodeIfPresent(MediaTime.self, forKey: .startTimecode),
                  fileSize: try c.value(.fileSize, or: 0))
    }
}

extension MediaAsset {
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(id: try c.value(.id, or: UUID()), name: try c.value(.name, or: ""),
                  url: try c.decode(URL.self, forKey: .url), kind: c.lenient(.kind, or: .video),
                  info: try c.value(.info, or: MediaInfo(duration: .zero)))
        bookmark = try c.decodeIfPresent(Data.self, forKey: .bookmark)
        binID = try c.decodeIfPresent(UUID.self, forKey: .binID)
        label = c.lenientOptional(.label)
        proxyURL = try c.decodeIfPresent(URL.self, forKey: .proxyURL)
        markIn = try c.decodeIfPresent(MediaTime.self, forKey: .markIn)
        markOut = try c.decodeIfPresent(MediaTime.self, forKey: .markOut)
    }
}

extension Bin {
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(id: try c.value(.id, or: UUID()), name: try c.value(.name, or: ""),
                  parentID: try c.decodeIfPresent(UUID.self, forKey: .parentID))
    }
}

extension Project {
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(id: try c.value(.id, or: UUID()), name: try c.value(.name, or: "Untitled"))
        formatVersion = try c.value(.formatVersion, or: 1)
        assets = try c.lenientArray(.assets)
        bins = try c.lenientArray(.bins)
        timelines = try c.lenientArray(.timelines)
    }
}

extension ExportSettings {
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = ExportSettings()
        self.init(container: c.lenient(.container, or: d.container), videoCodec: c.lenient(.videoCodec, or: d.videoCodec),
                  size: try c.decodeIfPresent(PixelSize.self, forKey: .size),
                  frameRate: try c.decodeIfPresent(FrameRate.self, forKey: .frameRate),
                  videoBitRate: try c.decodeIfPresent(Int.self, forKey: .videoBitRate),
                  audioCodec: c.lenient(.audioCodec, or: d.audioCodec), audioBitRate: try c.value(.audioBitRate, or: d.audioBitRate),
                  includeVideo: try c.value(.includeVideo, or: true), includeAudio: try c.value(.includeAudio, or: true))
    }
}
