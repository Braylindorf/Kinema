// OWNER: lead (contract). These pin the meaning of the Engine contract; keep them passing.
import Foundation
import Testing
import KinemaCore
import KinemaMedia
import KinemaRender
import KinemaTestSupport
@testable import KinemaEngine

/// Collects what an engine reports, for tests.
final class Recorder: @unchecked Sendable {
    private let lock = NSLock()
    private var _frames: [VideoFrame] = []
    func add(_ frame: VideoFrame) { lock.withLock { _frames.append(frame) } }
    var frames: [VideoFrame] { lock.withLock { _frames } }

    /// Waits until `condition` holds (checked against the frames so far), or fails after `seconds`.
    func wait(seconds: Double = 10, until condition: @Sendable ([VideoFrame]) -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + .seconds(seconds)
        while ContinuousClock.now < deadline {
            if condition(frames) { return true }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return condition(frames)
    }
}

@Suite(.serialized) struct EngineContract {
    struct Fixture {
        var directory: URL
        var project: Project
        var timeline: Timeline
        var services: EngineServices
    }

    /// A project with one 60-frame movie on V1/A1 from time zero.
    func makeFixture(frameCount: Int = 60) async throws -> Fixture {
        let directory = try TestMedia.makeTemporaryDirectory()
        let services = try EngineServices()
        let asset = try await services.media.importAsset(at: try TestMedia.makeMovie(in: directory, frameCount: frameCount))
        var project = Project()
        project.assets = [asset]
        var timeline = Timeline(matching: asset, name: "Sequence")
        timeline.place(timeline.makeClips(for: asset, at: .zero), mode: .overwrite)
        project.timelines = [timeline]
        return Fixture(directory: directory, project: project, timeline: timeline, services: services)
    }

    @Test func seekingShowsTheExactFrame() async throws {
        let fixture = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let engine = PlaybackEngine(services: fixture.services, usesAudioDevice: false)
        let recorder = Recorder()
        let observation = engine.observeFrames { recorder.add($0) }
        engine.setTimeline(fixture.timeline, project: fixture.project)
        for index in [25, 4, 40] {
            let time = FrameRate.fps30.time(ofFrame: index)
            engine.seek(to: time)
            #expect(engine.currentTime == time)
            #expect(await recorder.wait { $0.contains { $0.time == time && TestMedia.frameIndex(in: (try? ContractSupport.bgra($0)) ?? $0.pixelBuffer) == index } },
                    "frame \(index) never arrived")
        }
        observation.cancel()
    }

    @Test func playbackAdvancesInOrderAndStopsAtTheEnd() async throws {
        let fixture = try await makeFixture(frameCount: 30)
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let engine = PlaybackEngine(services: fixture.services, usesAudioDevice: false)
        let recorder = Recorder()
        let observation = engine.observeFrames { recorder.add($0) }
        engine.setTimeline(fixture.timeline, project: fixture.project)
        engine.seek(to: FrameRate.fps30.time(ofFrame: 10))
        engine.play()
        #expect(engine.isPlaying && engine.rate == 1)
        let deadline = ContinuousClock.now + .seconds(10)
        while engine.isPlaying, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        #expect(!engine.isPlaying, "playback should stop by itself at the end")
        #expect(engine.currentTime == FrameRate.fps30.time(ofFrame: 29))
        let times = recorder.frames.map(\.time).filter { $0 >= FrameRate.fps30.time(ofFrame: 10) }
        #expect(times.count >= 5)
        observation.cancel()
    }

    @Test func exportWritesEveryFrameAndTheSound() async throws {
        let fixture = try await makeFixture(frameCount: 24)
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        var timeline = fixture.timeline
        // Cut the middle out, so the export has an edit in it: frames 0–7 then 16–23.
        timeline.split(at: FrameRate.fps30.time(ofFrame: 8))
        let created = timeline.split(at: FrameRate.fps30.time(ofFrame: 16))
        let middle = Set(timeline.allClips.filter { $0.start == FrameRate.fps30.time(ofFrame: 8) }.map(\.id))
        #expect(created.count == 2 && middle.count == 2)
        timeline.remove(middle, ripple: true)
        #expect(timeline.duration == FrameRate.fps30.time(ofFrame: 16))

        let url = fixture.directory.appendingPathComponent("export.mp4")
        let progress = Recorder()
        _ = progress
        try await Exporter.export(timeline: timeline, project: fixture.project, settings: ExportSettings(), to: url, services: fixture.services)

        let exported = try await fixture.services.media.importAsset(at: url)
        #expect(exported.info.video?.displaySize == timeline.settings.size)
        #expect(abs(exported.info.duration.seconds - 16.0 / 30) < 0.06)
        #expect(exported.info.audio != nil)
        for (index, expected) in [(0, 0), (7, 7), (8, 16), (15, 23)] {
            let frame = try await fixture.services.media.frame(for: exported, at: FrameRate.fps30.time(ofFrame: index), access: .exact)
            #expect(TestMedia.frameIndex(in: try ContractSupport.bgra(frame)) == expected, "exported frame \(index)")
        }
    }
}
