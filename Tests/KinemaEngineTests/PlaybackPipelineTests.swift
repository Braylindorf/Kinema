import Foundation
import KinemaCore
import KinemaMedia
import KinemaRender
import KinemaTestSupport
import Testing
@testable import KinemaEngine

final class EngineBox<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value

    init(_ value: Value) { self.value = value }
    func withValue<T>(_ action: (inout Value) -> T) -> T { lock.withLock { action(&value) } }
    var snapshot: Value { withValue { $0 } }
}

final class ManualPlaybackClock: PlaybackClock, Sendable {
    private let state = EngineBox((time: MediaTime.zero, rate: 0.0, starts: 0, volume: 1.0))
    var currentTime: MediaTime { state.snapshot.time }
    var starts: Int { state.snapshot.starts }
    var rate: Double { state.snapshot.rate }
    var volume: Double {
        get { state.snapshot.volume }
        set { state.withValue { $0.volume = newValue } }
    }
    func start(at time: MediaTime, rate: Double) throws {
        state.withValue { $0 = (time, rate, $0.starts + 1, $0.volume) }
    }
    func stop() { state.withValue { $0.rate = 0 } }
    func move(to time: MediaTime) { state.withValue { $0.time = time } }
}

final class ManualPlaybackRefresh: PlaybackRefresh, Sendable {
    private typealias Tick = @Sendable (CFTimeInterval?) -> Void
    private let handler = EngineBox<Tick?>(nil)
    var active: Bool { handler.snapshot != nil }
    func start(_ tick: @escaping @Sendable (CFTimeInterval?) -> Void) { handler.withValue { $0 = tick } }
    func stop() { handler.withValue { $0 = nil } }
    func pulse() { handler.snapshot?(nil) }
}

struct EngineTestFrames: FrameProvider, FrameRenderer {
    struct Decode: Equatable, Sendable {
        let time: MediaTime
        let access: FrameAccess
        let proxyURL: URL?
    }

    let frame: VideoFrame
    let alternate: VideoFrame
    let preview: VideoFrame
    let calls = EngineBox<[Decode]>([])
    let prerolls = EngineBox<[MediaTime]>([])
    let composites = EngineBox<[(FrameComposition, RenderOptions)]>([])
    let blocked = EngineBox<Set<MediaTime>>([])
    let decodeErrors = EngineBox<Set<MediaTime>>([])
    let renderErrors = EngineBox<Set<MediaTime>>([])

    init(size: PixelSize) throws {
        frame = VideoFrame(pixelBuffer: try TestMedia.makeFrame(index: 7, size: size), time: .zero)
        alternate = VideoFrame(pixelBuffer: try TestMedia.makeFrame(index: 8, size: size), time: .zero)
        preview = VideoFrame(pixelBuffer: try TestMedia.makeFrame(index: 9, size: size), time: .zero)
    }

    func cachedFrame(for asset: MediaAsset, at time: MediaTime) -> VideoFrame? { nil }

    func frame(for asset: MediaAsset, at time: MediaTime, access: FrameAccess) async throws -> VideoFrame {
        calls.withValue { $0.append(Decode(time: time, access: access, proxyURL: asset.proxyURL)) }
        while blocked.snapshot.contains(time) { try await Task.sleep(for: .milliseconds(1)) }
        if decodeErrors.snapshot.contains(time) { throw KinemaError("The source frame couldn't be decoded.") }
        return frame
    }

    func preroll(_ asset: MediaAsset, at time: MediaTime, rate: Double) {
        prerolls.withValue { $0.append(time) }
    }

    func render(_ composition: FrameComposition, sources: SourceFrames, options: RenderOptions) async throws -> VideoFrame {
        composites.withValue { $0.append((composition, options)) }
        if renderErrors.snapshot.contains(composition.time) { throw KinemaError("The frame couldn't be rendered.") }
        let output = if options.scale < 1 { preview } else if sources.frames.isEmpty { alternate } else { frame }
        return VideoFrame(pixelBuffer: output.pixelBuffer, time: composition.time)
    }
}

struct EngineHarness {
    static let size = PixelSize(width: 64, height: 32)
    let timeline: Timeline
    let project: Project
    let engine: PlaybackEngine
    let frames: EngineTestFrames
    let clock = ManualPlaybackClock()
    let refresh = ManualPlaybackRefresh()
    let output = EngineBox<[VideoFrame]>([])
    let errors = EngineBox<[KinemaError]>([])
    let stats = EngineBox<[PlaybackStatistics]>([])
    let observations: [EngineObservation]

    init(count: Int = 32, rate: FrameRate = .fps30) throws {
        let asset = MediaAsset(name: "Numbered source", url: URL(filePath: "/engine-test-source"), kind: .video,
                               info: MediaInfo(duration: rate.time(ofFrame: count),
                                               video: VideoStreamInfo(encodedSize: Self.size, displaySize: Self.size, frameRate: rate)))
        var timeline = Timeline(name: "Engine test", settings: TimelineSettings(size: Self.size, frameRate: rate))
        timeline.place(timeline.makeClips(for: asset, at: .zero), mode: .overwrite)
        var project = Project()
        project.assets = [asset]
        project.timelines = [timeline]
        self.timeline = timeline
        self.project = project
        let frames = try EngineTestFrames(size: Self.size)
        self.frames = frames
        engine = PlaybackEngine(services: try EngineServices(), pipeline: FramePipeline(media: frames, renderer: frames),
                                clock: clock, refresh: refresh)
        let output = output
        let errors = errors
        let stats = stats
        observations = [
            engine.observeFrames { frame in output.withValue { $0.append(frame) } },
            engine.observeErrors { error in errors.withValue { $0.append(error) } },
            engine.observeStatistics { value in stats.withValue { $0.append(value) } }
        ]
    }

    func time(_ frame: Int) -> MediaTime { timeline.frameRate.time(ofFrame: frame) }
    var indices: [Int] { output.snapshot.map { timeline.frameRate.frameIndex(at: $0.time) } }

    func start(at frame: Int, rate: Double = 1) async throws {
        engine.setTimeline(timeline, project: project)
        engine.seek(to: time(frame))
        engine.play(rate: rate)
        try await waitForEngine {
            refresh.pulse()
            return clock.starts > 0 && indices.last == frame
        }
        output.withValue { $0 = Array($0.suffix(1)) }
    }

    func show(_ frame: Int, value: Int? = nil) async throws {
        clock.move(to: time(frame))
        try await waitForEngine {
            refresh.pulse()
            guard let picture = output.snapshot.last, picture.time == time(frame) else { return false }
            return value.map { TestMedia.frameIndex(in: picture.pixelBuffer) == $0 } ?? true
        }
    }
}

func waitForEngine(_ condition: () -> Bool) async throws {
    let deadline = ContinuousClock.now + .seconds(10)
    while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(1)) }
    try #require(condition(), "The engine didn't reach the expected state.")
}

@Suite(.serialized) struct PlaybackPipelineTests {
    @Test func fractionalForwardAndReverseRespectClockAndRange() async throws {
        for (speed, frames) in [(0.25, [2, 3, 4, 5, 6]), (2.0, [2, 4, 6]), (-2.0, [6, 4, 2]), (-1.0, [6, 5, 4, 3, 2])] {
            let h = try EngineHarness(rate: .fps29_97)
            h.engine.playRange = TimeRange(start: h.time(2), end: h.time(7))
            try await h.start(at: frames[0], rate: speed)
            for frame in frames.dropFirst() { try await h.show(frame) }
            #expect(h.indices == frames)
            #expect(h.frames.calls.snapshot.contains { $0.access == .playback(rate: speed) })
            #expect(h.frames.prerolls.snapshot.first == h.time(frames[0]))
            #expect(h.stats.snapshot.allSatisfy { $0.time == h.timeline.frameRate.floor($0.displayClockTime) })
            h.clock.move(to: h.time(speed > 0 ? 7 : 1))
            try await waitForEngine {
                h.refresh.pulse()
                return !h.engine.isPlaying && !h.refresh.active
            }
            #expect(h.engine.currentTime == h.time(speed > 0 ? 6 : 2))
        }
    }

    @Test func fallbackRefreshCanTickOffTheMainActor() async throws {
        let refresh = DisplayRefresh(useDisplayLink: false)
        let received = EngineBox(false)
        refresh.start { time in
            received.withValue { $0 = time == nil && !Thread.isMainThread }
        }
        defer { refresh.stop() }
        try await waitForEngine { received.snapshot }
    }

    @Test(arguments: [1, 2])
    func longGOPPrerollWaitsForContiguousPictures(blocked: Int) async throws {
        let h = try EngineHarness()
        h.frames.blocked.withValue { _ = $0.insert(h.time(blocked)) }
        defer { h.frames.blocked.withValue { $0.removeAll() } }
        h.engine.setTimeline(h.timeline, project: h.project)
        h.engine.play()
        try await waitForEngine {
            h.refresh.active && h.frames.composites.snapshot.contains { $0.0.time == h.time(7) }
        }

        // Hold the gap past the former 55 ms deadline. A volume update on the
        // same worker lets us observe completion of a manual display tick.
        try await Task.sleep(for: .milliseconds(60))
        h.refresh.pulse()
        h.engine.volume = 0.5
        try await waitForEngine { h.clock.volume == 0.5 }
        var changed = h.timeline
        changed.settings.audioSampleRate = 44_100
        h.engine.setTimeline(changed, project: h.project)
        h.refresh.pulse()
        h.engine.volume = 0.75
        try await waitForEngine { h.clock.volume == 0.75 }
        #expect(h.clock.starts == 0)

        h.frames.blocked.withValue { $0.removeAll() }
        try await h.show(0)
        try await h.show(1)
        try await h.show(2)
        #expect(h.clock.starts == 1)
        #expect(h.engine.droppedFrameCount == 0)
    }

    @Test func prerollStopsAtTheRangeBoundaryInEitherDirection() async throws {
        for speed in [1.0, -1.0] {
            let h = try EngineHarness()
            h.engine.playRange = TimeRange(start: h.time(5), end: h.time(6))
            try await h.start(at: 5, rate: speed)
            #expect(h.clock.starts == 1)
            #expect(h.engine.droppedFrameCount == 0)
        }
    }

    @Test func slowFramesAreSkippedWithoutEverPresentingLate() async throws {
        let h = try EngineHarness()
        h.frames.blocked.withValue { $0.formUnion([h.time(3), h.time(4)]) }
        try await h.start(at: 0)
        try await h.show(1)
        try await h.show(2)
        h.clock.move(to: h.time(3))
        try await waitForEngine {
            h.refresh.pulse()
            return h.engine.currentTime == h.time(3)
        }
        #expect(h.indices == [0, 1, 2])
        try await h.show(5)
        h.frames.blocked.withValue { $0.removeAll() }
        try await h.show(6)
        #expect(h.indices == [0, 1, 2, 5, 6])
        #expect(h.engine.droppedFrameCount == 2)
    }

    @Test func playbackEditReplacesAlreadyQueuedPicturesAndKeepsTheClockRunning() async throws {
        let h = try EngineHarness()
        try await h.start(at: 0)
        try await h.show(1)
        try await waitForEngine { h.frames.composites.snapshot.contains { $0.0.time == h.time(3) && !$0.0.items.isEmpty } }
        var edit = h.timeline
        edit.videoTracks[0].clips[0].content = .solid(.white)
        h.engine.setTimeline(edit, project: h.project)
        // Keep the manual clock stationary while the edited composition is published.
        try await h.show(1, value: 8)
        try await h.show(2, value: 8)
        try await h.show(3, value: 8)
        #expect(h.output.snapshot.suffix(3).map { TestMedia.frameIndex(in: $0.pixelBuffer) } == [8, 8, 8])
        #expect(h.clock.starts == 1)
        #expect(h.indices == [0, 1, 1, 2, 3])
    }

    @Test func scrubsCoalesceAndSettleAtFullQualityThenReseekFromCache() async throws {
        let h = try EngineHarness()
        h.engine.setTimeline(h.timeline, project: h.project)
        h.engine.quality = .quarter
        h.frames.blocked.withValue { _ = $0.insert(h.time(4)) }
        h.engine.seek(to: h.time(4), access: .scrub)
        try await waitForEngine { h.frames.calls.snapshot.contains { $0.time == h.time(4) && $0.access == .scrub } }
        for frame in 5...10 { h.engine.seek(to: h.time(frame), access: .scrub) }
        h.frames.blocked.withValue { $0.removeAll() }
        try await waitForEngine {
            guard let picture = h.output.snapshot.last, picture.time == h.time(10) else { return false }
            return TestMedia.frameIndex(in: picture.pixelBuffer) == 7
        }
        #expect(!h.indices.contains(where: { (4..<10).contains($0) }))
        #expect(!h.frames.calls.snapshot.contains(where: { (h.time(5)..<h.time(10)).contains($0.time) }))
        h.engine.seek(to: h.time(12))
        try await waitForEngine { h.indices.last == 12 }
        let decodeCount = h.frames.calls.snapshot.count
        h.engine.seek(to: h.time(10))
        try await waitForEngine { h.indices.last == 10 }
        #expect(h.frames.calls.snapshot.count == decodeCount)

        // A metadata-only edit changes no resolved layers. An exact seek at the same time is also a no-op.
        let delivered = h.indices.count
        var edit = h.timeline
        edit.name = "Renamed"
        h.engine.setTimeline(edit, project: h.project)
        h.engine.seek(to: h.time(10))
        h.engine.seek(to: h.time(12))
        try await waitForEngine { h.indices.last == 12 }
        #expect(h.indices.count == delivered + 1)
        #expect(!h.refresh.active)
    }

    @Test func loopReusesReadyFramesAndWrapsInsideTheRange() async throws {
        let h = try EngineHarness()
        h.engine.playRange = TimeRange(start: h.time(2), end: h.time(5))
        h.engine.loops = true
        try await h.start(at: 2)
        try await h.show(3)
        try await h.show(4)
        let count = h.frames.calls.snapshot.count
        h.clock.move(to: h.time(5))
        try await waitForEngine { h.refresh.pulse(); return h.indices.last == 2 && h.clock.starts == 2 }
        try await h.show(3)
        #expect(h.indices == [2, 3, 4, 2, 3])
        #expect(h.frames.calls.snapshot.count == count)
        #expect(h.engine.droppedFrameCount == 0)
    }

    @Test func adaptiveQualityReducesWorkAndRecoversAfterSteadyPlayback() async throws {
        let h = try EngineHarness(count: 120)
        h.engine.adaptiveQualityEnabled = true
        try await h.start(at: 0)
        for frame in [3, 6, 9] { try await h.show(frame) }
        #expect(h.engine.quality == .half)
        for frame in 10...100 { try await h.show(frame) }
        #expect(h.engine.quality == .full)
    }

    @Test func playAroundRestoresTheSeparateSelectionForSubsequentPlayback() async throws {
        let h = try EngineHarness()
        let selected = TimeRange(start: h.time(20), end: h.time(24))
        h.engine.playRange = selected
        h.engine.setTimeline(h.timeline, project: h.project)
        h.engine.seek(to: h.time(10))
        try await waitForEngine { h.indices.last == 10 }
        h.engine.playAround(before: h.time(2), after: h.time(3))
        try await waitForEngine { h.refresh.pulse(); return h.indices.last == 8 && h.clock.starts == 1 }
        try await h.show(12)
        h.clock.move(to: h.time(13))
        try await waitForEngine { h.refresh.pulse(); return !h.engine.isPlaying && !h.refresh.active }
        #expect(h.engine.currentTime == h.time(12))
        #expect(h.engine.playRange == selected)
        h.engine.play()
        try await waitForEngine { h.refresh.pulse(); return h.indices.last == 20 && h.clock.starts == 2 }
    }

    @Test func releasingAnEngineStopsItsClockAndRefreshDriver() async throws {
        let h = try EngineHarness()
        var engine: PlaybackEngine? = PlaybackEngine(services: h.engine.services,
            pipeline: FramePipeline(media: h.frames, renderer: h.frames), clock: h.clock, refresh: h.refresh)
        engine?.setTimeline(h.timeline, project: h.project)
        engine?.play()
        try await waitForEngine { h.refresh.pulse(); return h.clock.starts == 1 && h.refresh.active }
        engine = nil
        try await waitForEngine { h.clock.rate == 0 && !h.refresh.active }
    }

    @Test func decodeAndCompositorFailuresLeavePlaybackRunning() async throws {
        let h = try EngineHarness()
        h.frames.decodeErrors.withValue { $0.formUnion([h.time(1), h.time(2)]) }
        h.frames.renderErrors.withValue { _ = $0.insert(h.time(3)) }
        try await h.start(at: 0)
        try await h.show(1, value: 8)
        try await h.show(2, value: 8)
        h.clock.move(to: h.time(3))
        try await waitForEngine { h.refresh.pulse(); return h.engine.currentTime == h.time(3) }
        try await h.show(4, value: 7)
        #expect(h.indices == [0, 1, 2, 4])
        #expect(h.errors.snapshot.map(\.description).sorted() == ["The frame couldn't be rendered.", "The source frame couldn't be decoded."])
        #expect(h.engine.isPlaying)
    }
}
