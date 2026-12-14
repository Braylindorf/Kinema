import Foundation
import KinemaAudio
import KinemaCore
import KinemaEngine
import KinemaRender
import Testing

struct ReferenceSequence {
    let name: String
    let timeline: Timeline
    let project: Project

    static func load(_ name: String, cache: URL, services: EngineServices) async throws -> Self {
        let hd = name == "R1"
        let names = hd ? ["r1-a", "r1-b", "r1-c"] : ["r4k-main10"]
        var project = Project(name: name)
        for source in names {
            let asset = try await services.media.importAsset(at: ReferenceMedia.url(source, in: cache))
            try #require(asset.hasVideo && asset.hasAudio)
            #expect(abs(asset.info.duration.seconds - 60) < 0.04)
            project.assets.append(asset)
        }
        let grade = try #require(VideoEffects.descriptor(for: "color.lumetri"))
        let blur = try #require(VideoEffects.descriptor(for: "blur.gaussian"))
        let eq = try #require(AudioEffects.descriptor(for: "audio.eq"))
        let compressor = try #require(AudioEffects.descriptor(for: "audio.compressor"))
        var timeline = Timeline(name: name, settings: TimelineSettings(size: hd ? .hd1080 : .uhd4K),
                                videoTrackCount: hd ? 4 : 1, audioTrackCount: hd ? 8 : 1)
        var placements: [PlacedClip] = []
        for (index, asset) in project.assets.enumerated() {
            var clip = Clip(asset: asset, start: .zero)
            var color = grade.makeInstance()
            color.params["exposure"] = .number(0.14 + 0.12 * Double(index))
            color.params["saturation"] = .number(1.12 - Double(index) * 0.09)
            clip.effects = [color]
            if index == 1 {
                var gaussian = blur.makeInstance()
                gaussian.params["radius"] = .number(12)
                clip.effects.append(gaussian)
            }
            if index != 0 { clip.transform.opacity = .number(0.55) }
            placements.append(PlacedClip(clip, on: .video(index)))
        }
        let first = try #require(project.assets.first)
        if hd {
            var label = TitleLayer.text("Kinema")
            label.fontSize = 0.09
            label.position = .init(x: 0.5, y: 0.8)
            label.isBold = true
            let title = Clip(name: "Title", content: .title(.init(layers: [label])), start: .zero, duration: first.info.duration)
            placements.append(PlacedClip(title, on: .video(3)))
        }
        for index in timeline.audioTracks.indices {
            var clip = Clip(asset: project.assets[index % project.assets.count], start: .zero)
            if hd {
                clip.volume = .number(-16)
                var equalizer = eq.makeInstance()
                equalizer.params["band4.gain"] = .number(4)
                var dynamics = compressor.makeInstance()
                dynamics.params["threshold"] = .number(-22)
                timeline.audioTracks[index].effects = [equalizer, dynamics]
            }
            placements.append(PlacedClip(clip, on: .audio(index)))
        }
        timeline.place(placements, mode: .overwrite)
        project.timelines = [timeline]
        return Self(name: name, timeline: timeline, project: project)
    }
}
