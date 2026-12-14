import Foundation
import Testing
@testable import KinemaCore

/// Builders shared by the Core tests. Times are in whole frames at 30 fps unless a test says otherwise.
enum F {
    static let rate = FrameRate.fps30
    static func t(_ frames: Int) -> MediaTime { rate.time(ofFrame: frames) }

    /// A solid clip `start ..< start + length` frames, showing source from `source`, with `limit` frames
    /// of source (nil = unlimited).
    static func clip(_ name: String, _ start: Int, _ length: Int, source: Int = 0, limit: Int? = 300) -> Clip {
        Clip(name: name, content: .solid(.white), start: t(start), duration: t(length), sourceStart: t(source),
             sourceLimit: limit.map { TimeRange(start: .zero, duration: t($0)) })
    }

    /// A media asset of `frames` frames with picture and sound.
    static func asset(_ name: String, frames: Int = 300, rate: FrameRate = .fps30, size: PixelSize = .hd1080) -> MediaAsset {
        MediaAsset(name: name, url: URL(fileURLWithPath: "/media/\(name).mov"), kind: .video,
                   info: MediaInfo(duration: rate.time(ofFrame: frames),
                                   video: VideoStreamInfo(encodedSize: size, displaySize: size, frameRate: rate),
                                   audio: AudioStreamInfo(sampleRate: 48_000, channelCount: 2)))
    }

    /// A media clip of `asset`.
    static func media(_ asset: MediaAsset, _ start: Int, _ length: Int, source: Int = 0) -> Clip {
        var clip = Clip(asset: asset, start: t(start))
        clip.duration = t(length)
        clip.sourceStart = t(source)
        return clip
    }

    static func timeline(video: Int = 3, audio: Int = 3) -> Timeline {
        Timeline(name: "T", settings: TimelineSettings(frameRate: rate), videoTrackCount: video, audioTrackCount: audio)
    }

    /// A video clip and its linked sound on V`track+1` / A`track+1`.
    static func linkedPair(_ name: String, _ start: Int, _ length: Int, source: Int = 0, limit: Int? = 300,
                           track: Int = 0) -> [PlacedClip] {
        let link = UUID()
        var video = clip(name, start, length, source: source, limit: limit)
        video.linkID = link
        var audio = clip(name + "-a", start, length, source: source, limit: limit)
        audio.linkID = link
        return [PlacedClip(video, on: .video(track)), PlacedClip(audio, on: .audio(track))]
    }

    static func names(_ timeline: Timeline, _ address: TrackAddress) -> [String] { timeline[address]?.clips.map(\.name) ?? [] }
    static func starts(_ timeline: Timeline, _ address: TrackAddress) -> [Int] {
        timeline[address]?.clips.map { rate.frameIndex(at: $0.start) } ?? []
    }
    static func ends(_ timeline: Timeline, _ address: TrackAddress) -> [Int] {
        timeline[address]?.clips.map { rate.frameIndex(at: $0.end) } ?? []
    }
}

/// Fails the test with every broken invariant.
func expectValid(_ timeline: Timeline, _ context: String = "", sourceLocation: SourceLocation = #_sourceLocation) {
    let issues = timeline.validate()
    #expect(issues.isEmpty, "\(context): \(issues.map(\.description).joined(separator: "; "))", sourceLocation: sourceLocation)
}
