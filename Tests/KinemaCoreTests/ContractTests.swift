// OWNER: lead (contract). These pin the meaning of the Core contract; keep them passing.
import Foundation
import Testing
@testable import KinemaCore

@Suite struct TimeContract {
    @Test func frameBoundariesAreExactForEveryCommonRate() {
        for rate in FrameRate.common {
            for index in [0, 1, 2, 29, 30, 1799, 1800, 107_892, 1_000_000] {
                #expect(rate.frameIndex(at: rate.time(ofFrame: index)) == index, "\(rate) frame \(index)")
            }
            // One second of frames lands exactly on a whole number of ticks.
            #expect(rate.time(ofFrame: rate.numerator).ticks == MediaTime.ticksPerSecond * Int64(rate.denominator))
        }
    }

    @Test func sampleAndCMTimeRoundTrips() {
        #expect(MediaTime(sample: 48_000, sampleRate: 48_000).ticks == MediaTime.ticksPerSecond)
        #expect(MediaTime(seconds: 1.5).sampleIndex(at: 44_100) == 66_150)
        let frame = FrameRate.fps29_97.time(ofFrame: 12_345)
        #expect(MediaTime(frame.cmTime) == frame)
    }

    @Test func timecode() {
        #expect(Timecode.string(forFrame: 0, rate: .fps30) == "00:00:00:00")
        #expect(Timecode.string(forFrame: 30 * 3661 + 7, rate: .fps30) == "01:01:01:07")
        // Drop-frame: the first frame of minute one is ;02, and ten minutes of real time reads 00:10:00;00.
        #expect(Timecode.string(forFrame: 1800, rate: .fps29_97) == "00:01:00;02")
        #expect(Timecode.string(forFrame: 17_982, rate: .fps29_97) == "00:10:00;00")
        #expect(Timecode.frameIndex(from: "00:10:00;00", rate: .fps29_97) == 17_982)
        #expect(Timecode.frameIndex(from: "01:01:01:07", rate: .fps30) == 30 * 3661 + 7)
    }
}

@Suite struct ModelContract {
    func clip(_ name: String, start: Double, duration: Double, sourceStart: Double = 0, limit: Double? = 10) -> Clip {
        Clip(name: name, content: .solid(.white), start: MediaTime(seconds: start), duration: MediaTime(seconds: duration),
             sourceStart: MediaTime(seconds: sourceStart), sourceLimit: limit.map { TimeRange(start: .zero, duration: MediaTime(seconds: $0)) })
    }

    func isValid(_ timeline: Timeline) -> Bool {
        for track in timeline.videoTracks + timeline.audioTracks {
            var end = MediaTime.zero
            for clip in track.clips {
                if clip.start < end || clip.duration.ticks <= 0 { return false }
                end = clip.end
            }
        }
        return true
    }

    @Test func keyframesInterpolateAndHold() {
        var value = AnimatedValue(.number(5))
        #expect(value.value(at: MediaTime(seconds: 3)).number == 5)
        value.setKeyframe(Keyframe(time: MediaTime(seconds: 1), value: .number(0)))
        value.setKeyframe(Keyframe(time: MediaTime(seconds: 3), value: .number(10), interpolation: .hold))
        value.setKeyframe(Keyframe(time: MediaTime(seconds: 4), value: .number(20)))
        #expect(value.value(at: .zero).number == 0)
        #expect(value.value(at: MediaTime(seconds: 2)).number == 5)
        #expect(value.value(at: MediaTime(seconds: 3.5)).number == 10)
        #expect(value.value(at: MediaTime(seconds: 9)).number == 20)
    }

    @Test func overwriteTrimsWhatItCovers() {
        var timeline = Timeline(name: "T")
        timeline.place([PlacedClip(clip("A", start: 0, duration: 4), on: .video(0))], mode: .overwrite)
        timeline.place([PlacedClip(clip("B", start: 1, duration: 1), on: .video(0))], mode: .overwrite)
        let clips = timeline.videoTracks[0].clips
        #expect(clips.map(\.name) == ["A", "B", "A"])
        #expect(clips[2].start == MediaTime(seconds: 2))
        #expect(clips[2].sourceStart == MediaTime(seconds: 2))
        #expect(isValid(timeline))
    }

    @Test func insertPushesLaterClips() {
        var timeline = Timeline(name: "T")
        timeline.place([PlacedClip(clip("A", start: 0, duration: 4), on: .video(0))], mode: .overwrite)
        timeline.place([PlacedClip(clip("B", start: 2, duration: 1), on: .video(0))], mode: .insert)
        let clips = timeline.videoTracks[0].clips
        #expect(clips.map(\.name) == ["A", "B", "A"])
        #expect(clips[2].start == MediaTime(seconds: 3))
        #expect(timeline.duration == MediaTime(seconds: 5))
        #expect(isValid(timeline))
    }

    @Test func splitRippleDeleteAndTrim() {
        var timeline = Timeline(name: "T")
        let a = clip("A", start: 0, duration: 4)
        timeline.place([PlacedClip(a, on: .video(0)), PlacedClip(clip("B", start: 4, duration: 2), on: .video(0))], mode: .overwrite)
        let created = timeline.split(at: MediaTime(seconds: 1))
        #expect(created.count == 1)
        #expect(timeline.videoTracks[0].clips.count == 3)
        timeline.remove([a.id], ripple: true)
        #expect(timeline.videoTracks[0].clips.first?.start == .zero)
        #expect(timeline.duration == MediaTime(seconds: 5))

        // A tail can't be trimmed past the end of its source or into the next clip.
        var single = Timeline(name: "S")
        let c = clip("C", start: 0, duration: 4, limit: 6)
        single.place([PlacedClip(c, on: .video(0))], mode: .overwrite)
        #expect(single.trim(c.id, edge: .tail, to: MediaTime(seconds: 30), mode: .normal) == MediaTime(seconds: 6))
        #expect(single.trim(c.id, edge: .head, to: MediaTime(seconds: 1), mode: .normal) == MediaTime(seconds: 1))
        #expect(single.clip(c.id)?.sourceStart == MediaTime(seconds: 1))
        #expect(isValid(single))
    }

    @Test func compositionResolvesLayersBottomUpAndTransitions() {
        var project = Project()
        var timeline = Timeline(name: "T")
        let lower = clip("Lower", start: 0, duration: 4)
        var upper = clip("Upper", start: 1, duration: 2)
        upper.transform.opacity = .number(0.5)
        timeline.place([PlacedClip(lower, on: .video(0)), PlacedClip(upper, on: .video(1))], mode: .overwrite)
        project.timelines = [timeline]

        let frame = FrameComposition(timeline: timeline, project: project, time: MediaTime(seconds: 1.5))
        #expect(frame.items.count == 2)
        guard case .layer(let top) = frame.items[1] else { Issue.record("expected a layer"); return }
        #expect(top.clipID == upper.id && top.opacity == 0.5)
        #expect(FrameComposition(timeline: timeline, project: project, time: MediaTime(seconds: 3.5)).items.count == 1)

        let next = clip("Next", start: 4, duration: 4, sourceStart: 2)
        timeline.place([PlacedClip(next, on: .video(0))], mode: .overwrite)
        #expect(timeline.addTransition(typeID: BuiltIn.crossDissolve, at: MediaTime(seconds: 4), on: .video(0), duration: MediaTime(seconds: 1)) != nil)
        let mid = FrameComposition(timeline: timeline, project: project, time: MediaTime(seconds: 4))
        guard case .transition(let transition) = mid.items[0] else { Issue.record("expected a transition"); return }
        #expect(abs(transition.progress - 0.5) < 0.001)
        #expect(transition.from?.clipID == lower.id && transition.to?.clipID == next.id)
    }

    @Test func projectsSurviveSavingAndUndo() throws {
        var project = Project(name: "P")
        var timeline = Timeline(name: "T")
        timeline.place([PlacedClip(clip("A", start: 0, duration: 4), on: .video(0))], mode: .overwrite)
        project.timelines = [timeline]
        let decoded = try JSONDecoder().decode(Project.self, from: JSONEncoder().encode(project))
        #expect(decoded == project)

        var history = History(project)
        var changed = project
        changed.name = "Renamed"
        history.commit("Rename", changed)
        #expect(history.undoName == "Rename")
        history.undo()
        #expect(history.current == project && history.canRedo)
        history.redo()
        #expect(history.current.name == "Renamed")
    }
}

@Suite struct InterchangeContract {
    @Test func anEDLKeepsAClipWhoseReelIsNamedM2() throws {
        // The reel comes from the asset's name, and "M2" is also how a motion-effect line begins.
        let video = VideoStreamInfo(encodedSize: .hd1080, displaySize: .hd1080, frameRate: .fps30)
        let asset = MediaAsset(name: "M2", url: URL(fileURLWithPath: "/tmp/M2.mov"), kind: .video,
                               info: MediaInfo(duration: MediaTime(seconds: 10), video: video))
        let other = MediaAsset(name: "Beach", url: URL(fileURLWithPath: "/tmp/Beach.mov"), kind: .video,
                               info: MediaInfo(duration: MediaTime(seconds: 10), video: video))
        var project = Project()
        project.assets = [asset, other]
        var timeline = Timeline(name: "T")
        var second = Clip(asset: other, start: MediaTime(seconds: 2))
        second.duration = MediaTime(seconds: 2)
        var first = Clip(asset: asset, start: .zero)
        first.duration = MediaTime(seconds: 2)
        timeline.place([PlacedClip(first, on: .video(0)), PlacedClip(second, on: .video(0))], mode: .overwrite)
        let text = timeline.cmx3600EDL(project: project)
        let lines = text.split(separator: "\n").map { $0.split(separator: " ") }
        let events = lines.filter { $0.count >= 8 }
        #expect(events.contains { $0[1] == "M2" }, "the reel should be M2:\n\(text)")
        // Every event line starts with its three-digit number, whatever the reel is called.
        #expect(events.count == 2 && events.allSatisfy { $0[0].count == 3 && $0[0].allSatisfy(\.isNumber) }, "\(text)")
        let imported = try Timeline.importCMX3600EDL(text, assets: project.assets)
        #expect(imported.timeline.videoTracks[0].clips.count == 2)
    }
}
