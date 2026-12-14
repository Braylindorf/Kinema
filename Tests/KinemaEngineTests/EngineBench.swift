import Darwin
import Foundation
import KinemaCore
import Testing
@testable import KinemaEngine

struct EngineBench {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["KINEMA_ENGINE_BENCH"] == "1"))
    func realtimeClockAndPipelineOverhead() async throws {
        let h = try EngineHarness(count: 1_800)
        let engine = PlaybackEngine(services: h.engine.services, pipeline: FramePipeline(media: h.frames, renderer: h.frames),
                                    clock: nil, refresh: DisplayRefresh())
        let samples = EngineBox<[PlaybackStatistics]>([])
        let first = EngineBox<ContinuousClock.Instant?>(nil)
        let display = engine.observeFrames { _ in
            first.withValue { if $0 == nil { $0 = .now } }
        }
        let metrics = engine.observeStatistics { stat in samples.withValue { $0.append(stat) } }
        defer { display.cancel(); metrics.cancel() }
        engine.setTimeline(h.timeline, project: h.project)
        try await waitForEngine { first.snapshot != nil }
        // Measure playback separately from the initial, paused image.
        display.cancel()
        first.withValue { $0 = nil }
        let began = ContinuousClock.now
        let playback = engine.observeFrames { _ in
            first.withValue { if $0 == nil { $0 = .now } }
        }
        defer { playback.cancel() }
        engine.play()
        let deadline = ContinuousClock.now + .seconds(90)
        while engine.isPlaying, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(50)) }
        try #require(!engine.isPlaying)
        try #require(engine.currentTime == h.time(1_799))
        let launch = began.duration(to: try #require(first.snapshot))
        let data = samples.snapshot
        let scheduling = data.map { $0.schedulingTime }.sorted()
        try #require(!scheduling.isEmpty)
        let p50 = scheduling[scheduling.count / 2]
        let p95 = scheduling[scheduling.count * 95 / 100]
        let interval = h.timeline.frameRate.frameDuration
        let centered = data.map { abs(($0.displayClockTime - $0.time).ticks - interval.ticks / 2) }.max() ?? 0
        let outside = data.filter { $0.displayClockTime < $0.time || $0.displayClockTime >= $0.time + interval }.count
        #expect(outside == 0)
        print("W6 real 60s host clock: first frame \(milliseconds(launch)) ms, refresh scheduling p50 \(milliseconds(p50)) ms, p95 \(milliseconds(p95)) ms, max clock-to-frame-center \(MediaTime(ticks: centered).seconds * 1_000) ms, outside due interval \(outside), dropped \(engine.droppedFrameCount), frame selections \(data.count)")

        // Use an explicit exact seek to flush the paused render before measuring process CPU.
        let paused = EngineBox(false)
        let pausedFrame = engine.observeFrames { frame in
            if frame.time == h.time(350) { paused.withValue { $0 = true } }
        }
        engine.seek(to: h.time(350))
        try await waitForEngine { paused.snapshot }
        pausedFrame.cancel()
        let frameSelections = samples.snapshot.count
        let renders = h.frames.composites.snapshot.count
        let cpuStart = clock_gettime_nsec_np(CLOCK_PROCESS_CPUTIME_ID)
        let idleStart = ContinuousClock.now
        try await Task.sleep(for: .seconds(2))
        let cpuEnd = clock_gettime_nsec_np(CLOCK_PROCESS_CPUTIME_ID)
        let idleWall = milliseconds(idleStart.duration(to: .now))
        #expect(samples.snapshot.count == frameSelections)
        #expect(h.frames.composites.snapshot.count == renders)
        print("W6 paused: \(Double(cpuEnd - cpuStart) / 1_000_000) ms process CPU over \(idleWall) ms, zero refresh selections and renders")

        let plan = try ExportPlan(timeline: h.timeline, project: h.project, range: nil,
                                  settings: ExportSettings(includeAudio: false))
        let sink = CollectingExportSink()
        let exportStart = ContinuousClock.now
        try await Exporter.run(plan, pipeline: FramePipeline(media: h.frames, renderer: h.frames),
                               sink: sink, media: h.engine.services.media, context: WorkContext())
        let elapsed = milliseconds(exportStart.duration(to: .now))
        #expect(sink.times.snapshot.count == 1_800 && sink.finished.snapshot)
        print("W6 instant decode/composite/sink: \(Double(plan.frameCount) * 1_000 / elapsed) fps over \(elapsed) ms")
    }

    private func milliseconds(_ duration: Duration) -> Double {
        Double(duration.components.seconds) * 1_000 + Double(duration.components.attoseconds) / 1_000_000_000_000_000
    }
}
