// OWNER: lead (contract)
import Foundation

extension Timeline {
    /// The clips that put `asset` on this timeline at `time`: its picture on `videoTrack` and its sound on
    /// `audioTrack`, linked to each other. A picture whose size differs from the timeline's is scaled
    /// to fit the frame ("Set to Frame Size"); pass `fitToFrame: false` to keep its own pixel size.
    /// Tracks that don't exist are skipped; the caller places the result with `place(_:mode:)`.
    public func makeClips(for asset: MediaAsset, at time: MediaTime, videoTrack: Int? = 0, audioTrack: Int? = 0,
                          fitToFrame: Bool = true) -> [PlacedClip] {
        var result: [PlacedClip] = []
        let base = Clip(asset: asset, start: time)
        let wantsVideo = asset.hasVideo && videoTrack.map { videoTracks.indices.contains($0) } ?? false
        let wantsAudio = asset.hasAudio && audioTrack.map { audioTracks.indices.contains($0) } ?? false
        let link: UUID? = wantsVideo && wantsAudio ? UUID() : nil
        if wantsVideo, let videoTrack, let video = asset.info.video {
            var clip = base
            clip.id = UUID()
            clip.linkID = link
            if fitToFrame, !video.displaySize.isEmpty, video.displaySize != settings.size {
                let scale = min(Double(settings.size.width) / Double(video.displaySize.width),
                                Double(settings.size.height) / Double(video.displaySize.height))
                clip.transform.scale = .point(scale, scale)
            }
            result.append(PlacedClip(clip, on: .video(videoTrack)))
        }
        if wantsAudio, let audioTrack {
            var clip = base
            clip.id = UUID()
            clip.linkID = link
            result.append(PlacedClip(clip, on: .audio(audioTrack)))
        }
        return result
    }

    /// A new timeline whose size and frame rate match `asset` ("New Sequence From Clip").
    public init(matching asset: MediaAsset, name: String) {
        var settings = TimelineSettings()
        if let video = asset.info.video, !video.displaySize.isEmpty {
            settings.size = video.displaySize.scaled(by: 1)
            if asset.kind == .video { settings.frameRate = video.frameRate }
        }
        self.init(name: name, settings: settings)
    }
}
