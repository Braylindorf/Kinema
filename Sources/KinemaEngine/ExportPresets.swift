import Foundation
import KinemaCore

/// Named delivery settings and the filename extension to use when saving the export.
public struct ExportPreset: Identifiable, Sendable {
    public var id: String { name }
    public let name: String
    public let settings: ExportSettings
    public let filenameExtension: String

    /// Standard delivery, mezzanine, audio-only and social formats.
    public static let builtIn: [ExportPreset] = [
        ExportPreset(name: "Match Sequence – H.264 High", settings: ExportSettings(), filenameExtension: "mp4"),
        ExportPreset(name: "YouTube 1080p", settings: ExportSettings(size: .hd1080, videoBitRate: 12_000_000), filenameExtension: "mp4"),
        ExportPreset(name: "YouTube 4K", settings: ExportSettings(size: .uhd4K, videoBitRate: 45_000_000), filenameExtension: "mp4"),
        ExportPreset(name: "ProRes 422", settings: ExportSettings(container: .mov, videoCodec: .proRes422, audioCodec: .pcm24), filenameExtension: "mov"),
        ExportPreset(name: "ProRes 4444 with Alpha", settings: ExportSettings(container: .mov, videoCodec: .proRes4444, audioCodec: .pcm24), filenameExtension: "mov"),
        ExportPreset(name: "HEVC 10-bit", settings: ExportSettings(videoCodec: .hevc10), filenameExtension: "mp4"),
        ExportPreset(name: "Audio Only – WAV", settings: ExportSettings(container: .mov, audioCodec: .pcm24, includeVideo: false), filenameExtension: "wav"),
        ExportPreset(name: "Audio Only – AAC", settings: ExportSettings(includeVideo: false), filenameExtension: "m4a"),
        ExportPreset(name: "Social Vertical 1080 × 1920",
                     settings: ExportSettings(size: PixelSize(width: 1080, height: 1920), videoBitRate: 12_000_000),
                     filenameExtension: "mp4"),
    ]
}
