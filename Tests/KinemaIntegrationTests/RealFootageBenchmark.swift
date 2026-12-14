import CoreVideo
import Darwin
import Foundation
import KinemaAudio
import KinemaCore
import KinemaEngine
import KinemaMedia
import KinemaRender
import KinemaTestSupport
import Synchronization
import Testing

@Suite(.serialized) struct RealFootageBenchmark {
    private static let environment = ProcessInfo.processInfo.environment
    private static let rate = FrameRate.fps30
    private static let measurementDuration = 30

    @Test(.enabled(if: environment["KINEMA_REFERENCE_MODE"] != nil))
    func measureReference() async throws {
        let cache = URL(fileURLWithPath: try #require(Self.environment["KINEMA_REFERENCE_CACHE"]), isDirectory: true)
        if Self.environment["KINEMA_REFERENCE_MODE"] == "prepare" {
            try await ReferenceMedia.prepare(in: cache)
            return
        }
        let name = try #require(Self.environment["KINEMA_REFERENCE_MODE"])
        try #require(name == "R1" || name == "R4K")
        let scratch = try TestMedia.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: scratch) }
        let services = EngineServices(media: MediaLibrary(cacheDirectory: scratch), compositor: try Compositor())
        try await services.compositor.warmUp()
        let sequence = try await ReferenceSequence.load(name, cache: cache, services: services)
        let range = TimeRange(start: .zero, duration: MediaTime(seconds: Double(Self.measurementDuration)))
        // Decode and conform the opened media as an editor would before measuring steady-state playback.
        var sources: [String: [String: Double]] = [:]
        var sound: [UUID: any AudioSampleSource] = [:]
        for asset in sequence.project.assets {
            sound[asset.id] = try await services.media.audio(for: asset, sampleRate: 48_000)
            let format = try await services.media.frame(for: asset, at: .zero, access: .exact).pixelFormat
            #expect(format == (name == "R1" ? PixelFormats.yuv8 : PixelFormats.yuv10))
            sources[asset.name] = ["duration_s": asset.info.duration.seconds,
                                   "file_Mbps": Double(asset.info.fileSize) * 8 / asset.info.duration.seconds / 1_000_000]
        }
        let engine = PlaybackEngine(services: services, usesAudioDevice: false)
        engine.setTimeline(sequence.timeline, project: sequence.project)
        let playback = try await measurePlayback(engine, range: range, sequence: sequence)
        let transport = try await measureTransport(engine, sequence: sequence)
        let scrub = name == "R4K" ? try await measureScrub(engine) : [:]
        var avcScrub: [String: Double] = [:]
        if name == "R4K" {
            let avc = try await services.media.importAsset(at: ReferenceMedia.url("r4k-avc", in: cache))
            sources[avc.name] = ["duration_s": avc.info.duration.seconds,
                                 "file_Mbps": Double(avc.info.fileSize) * 8 / avc.info.duration.seconds / 1_000_000]
            let timeline = Timeline(previewing: avc)
            var project = Project()
            project.assets = [avc]
            project.timelines = [timeline]
            engine.setTimeline(timeline, project: project)
            avcScrub = try await measureScrub(engine)
            engine.setTimeline(sequence.timeline, project: sequence.project)
        }
        let scopes = try await measureScopes(engine)
        let mixing = measureAudio(sequence, sources: sound)
        engine.setTimeline(nil, project: Project())
        let primary: VideoCodec = name == "R1" ? .h264 : .hevc10
        let export = try await measureExport(sequence, codec: primary, range: range, services: services, in: scratch)
        let proRes = name == "R1"
            ? try await measureExport(sequence, codec: .proRes422, range: .init(start: .zero, duration: MediaTime(seconds: 10)),
                                      services: services, in: scratch)
            : [:]
        let result: [String: Any] = [
            "reference": name, "sources": sources, "playback": playback, "scrub": scrub, "scrub_avc": avcScrub,
            "transport": transport, "scopes": scopes, "export": export, "prores422": proRes, "mixing": mixing,
            "gpu": try RenderDevice.shared().device.name,
        ]
        let data = try JSONSerialization.data(withJSONObject: result, options: [.prettyPrinted, .sortedKeys])
        try data.write(to: URL(fileURLWithPath: try #require(Self.environment["KINEMA_REFERENCE_OUTPUT"])), options: .atomic)
    }

    private func measurePlayback(_ engine: PlaybackEngine, range: TimeRange, sequence: ReferenceSequence) async throws -> [String: Double] {
        let size = sequence.timeline.settings.size
        struct Capture {
            var times: [MediaTime] = []
            var wrongSize = 0
            var statistics: [PlaybackStatistics] = []
            var memory: [Memory] = []
            var errors: [KinemaError] = []
        }
        let capture = Mutex(Capture())
        let listener = engine.observeFrames { frame in
            capture.withLock {
                $0.times.append(frame.time)
                if frame.size != size { $0.wrongSize += 1 }
            }
        }
        let stats = engine.observeStatistics { sample in
            capture.withLock {
                $0.statistics.append(sample)
                if $0.statistics.count.isMultiple(of: 15) { $0.memory.append(Memory()) }
            }
        }
        let errors = engine.observeErrors { error in capture.withLock { $0.errors.append(error) } }
        defer { listener.cancel(); stats.cancel(); errors.cancel(); engine.pause() }
        engine.playRange = range
        let before = Memory()
        let qosBefore = Self.cpuByQoS()
        let cpu = clock_gettime_nsec_np(CLOCK_PROCESS_CPUTIME_ID)
        let start = ContinuousClock.now
        engine.play()
        try await Self.wait(seconds: 45) { !engine.isPlaying }
        let elapsed = Self.milliseconds(start.duration(to: .now))
        let endCPU = clock_gettime_nsec_np(CLOCK_PROCESS_CPUTIME_ID)
        let after = Memory()
        let qosAfter = Self.cpuByQoS()
        let result = capture.withLock { $0 }
        #expect(result.wrongSize == 0)
        #expect(result.errors.isEmpty)
        let statistics = result.statistics
        try #require(!statistics.isEmpty)
        let measured = statistics.filter { $0.compositeGPUTime != nil }
        try #require(!measured.isEmpty)
        if let path = Self.environment["KINEMA_BENCH_PROFILE_DIR"] {
            let trace = measured.map { sample -> [String: Any] in
                let composition = FrameComposition(timeline: sequence.timeline, project: sequence.project, time: sample.time)
                let layers = composition.items.map { item -> String in
                    switch item {
                    case .transition(let transition): return transition.typeID
                    case .layer(let layer):
                        let source: String
                        switch layer.source {
                        case .title: source = "title"
                        case .media: source = "media"
                        case .solid: source = "solid"
                        case .adjustment: source = "adjustment"
                        case .nested: source = "nested"
                        }
                        return ([source] + layer.effects.map { effect in
                            if let radius = effect.params["radius"]?.number { return "\(effect.typeID):\(radius)" }
                            return effect.typeID
                        }).joined(separator: ",")
                    }
                }
                return ["index": Self.rate.frameIndex(at: sample.time), "gpu_ms": (sample.compositeGPUTime ?? 0) * 1000,
                        "cpu_ms": (sample.compositeCPUTime ?? 0) * 1000,
                        "wall_ms": Self.milliseconds(sample.compositeTime), "layers": layers]
            }
            let directory = URL(fileURLWithPath: path, isDirectory: true)
            try JSONSerialization.data(withJSONObject: trace, options: [.prettyPrinted, .sortedKeys])
                .write(to: directory.appendingPathComponent("\(sequence.name)-frames.json"), options: .atomic)
        }
        let sync = measured.map {
            let center = $0.time + MediaTime(ticks: Self.rate.frameDuration.ticks / 2)
            return 1000 * abs(($0.displayClockTime - center).seconds)
        }
        var summary: [String: Double] = [
            "delivered_frames": Double(Set(result.times.filter(range.contains)).count),
            "expected_frames": Double(Self.rate.frameIndex(at: range.duration)),
            "dropped_frames": Double(engine.droppedFrameCount),
            "wall_s": elapsed / 1000,
            "cpu_percent_one_core": Double(endCPU - cpu) / (elapsed * 10_000),
            "rss_start_MB": before.resident, "rss_end_MB": after.resident,
            "rss_peak_MB": (result.memory.map(\.resident) + [before.resident, after.resident]).max() ?? 0,
            "footprint_start_MB": before.footprint, "footprint_end_MB": after.footprint,
            "footprint_peak_MB": (result.memory.map(\.footprint) + [before.footprint, after.footprint]).max() ?? 0,
            "queue_depth_min": Double(statistics.map(\.queueDepth).min() ?? 0),
            "queue_depth_max": Double(statistics.map(\.queueDepth).max() ?? 0),
            "sync_max_ms": sync.max() ?? 0,
            "measured_frames": Double(measured.count),
        ]
        var timebase = mach_timebase_info_data_t()
        if mach_timebase_info(&timebase) == KERN_SUCCESS, timebase.denom != 0 {
            // Unlike CLOCK_PROCESS_CPUTIME_ID, the per-QoS proc counters use Mach absolute ticks.
            let nanosPerTick = Double(timebase.numer) / Double(timebase.denom)
            for (key, end) in qosAfter {
                if let begin = qosBefore[key], end >= begin {
                    summary["cpu_qos_\(key)_percent_one_core"] = Double(end - begin) * nanosPerTick / (elapsed * 10_000)
                }
            }
        }
        Self.addTiming(measured.map { Self.milliseconds($0.decodeTime) }, "decode", to: &summary)
        Self.addTiming(measured.compactMap { $0.compositeCPUTime.map { $0 * 1000 } }, "composite_cpu", to: &summary)
        Self.addTiming(measured.compactMap { $0.compositeGPUTime.map { $0 * 1000 } }, "composite_gpu", to: &summary)
        Self.addTiming(measured.map { Self.milliseconds($0.compositeTime) }, "composite_wall", to: &summary)
        Self.addTiming(measured.map { Self.milliseconds($0.totalTime) }, "total", to: &summary)
        Self.addTiming(statistics.map { Self.milliseconds($0.schedulingTime) }, "scheduler", to: &summary)
        return summary
    }

    private func measureTransport(_ engine: PlaybackEngine, sequence: ReferenceSequence) async throws -> [String: Double] {
        let indices = Mutex<[Int]>([])
        let frames = engine.observeFrames { frame in
            indices.withLock { $0.append(Self.rate.frameIndex(at: frame.time)) }
        }
        defer { frames.cancel(); engine.pause() }
        engine.playRange = TimeRange(start: MediaTime(seconds: 31), end: MediaTime(seconds: 34))
        var metrics: [String: Double] = [:]
        for (speed, name, start) in [(-1.0, "reverse", 34.0), (2.0, "double", 31.0)] {
            engine.seek(to: MediaTime(seconds: start) - (speed < 0 ? Self.rate.frameDuration : .zero))
            indices.withLock { $0.removeAll() }
            engine.play(rate: speed)
            try await Self.wait(seconds: 12) { !engine.isPlaying }
            let history = indices.withLock { $0 }
            let strict = zip(history, history.dropFirst()).filter { $0 != $1 }
            #expect(strict.count > 10)
            #expect(strict.allSatisfy { speed < 0 ? $0 > $1 : $0 < $1 })
            metrics["\(name)_delivered"] = Double(Set(history).count)
            metrics["\(name)_timeline_frames_skipped"] = Double(engine.droppedFrameCount)
        }

        // A timeline edit removes the video stack while leaving the title and sound in place.
        let target = MediaTime(seconds: 37)
        engine.playRange = TimeRange(start: MediaTime(seconds: 36), end: MediaTime(seconds: 39))
        engine.seek(to: MediaTime(seconds: 36))
        engine.play()
        try await Self.wait(seconds: 8) { engine.currentTime >= target }
        var edited = sequence.timeline
        for index in edited.videoTracks.indices where edited.videoTracks[index].clips.first?.name != "Title" {
            edited.videoTracks[index].clips[0].transform.opacity = .number(0)
        }
        let editedFrame = Mutex<MediaTime?>(nil)
        let editObserver = engine.observeFrames { frame in
            guard frame.time >= target,
                  let pixel = PixelBuffers.pixel(in: frame.pixelBuffer, x: 160, y: 160),
                  pixel.r <= 2, pixel.g <= 2, pixel.b <= 2, pixel.a == 255
            else { return }
            editedFrame.withLock { if $0 == nil { $0 = frame.time } }
        }
        defer { editObserver.cancel() }
        let editTime = ContinuousClock.now
        engine.setTimeline(edited, project: sequence.project)
        try await Self.wait(seconds: 3) { editedFrame.withLock { $0 != nil } }
        metrics["edit_visible_ms"] = Self.milliseconds(editTime.duration(to: .now))
        engine.pause()
        try await Self.wait(seconds: 3) { !engine.isPlaying }
        editObserver.cancel()
        // Confirm the worker has applied the paused intent and delivered the final exact preview.
        let settledTime = engine.currentTime + Self.rate.frameDuration
        let settled = Mutex(false)
        let pauseObserver = engine.observeFrames { frame in
            if frame.time == settledTime { settled.withLock { $0 = true } }
        }
        defer { pauseObserver.cancel() }
        engine.seek(to: settledTime)
        try await Self.wait(seconds: 4) { settled.withLock { $0 } }
        pauseObserver.cancel()
        // Allow asynchronous display-link teardown and previously requested decode read-ahead to retire.
        try await Task.sleep(for: .milliseconds(250))
        let initial = indices.withLock { $0.count }
        let idleStart = ContinuousClock.now
        let cpu = clock_gettime_nsec_np(CLOCK_PROCESS_CPUTIME_ID)
        if let path = Self.environment["KINEMA_BENCH_PROFILE_DIR"] {
            let sampler = Process()
            sampler.executableURL = URL(fileURLWithPath: "/usr/bin/sample")
            let report = URL(fileURLWithPath: path, isDirectory: true).appendingPathComponent("\(sequence.name)-idle.txt")
            sampler.arguments = [String(getpid()), "10", "10", "-file", report.path]
            try await withCheckedThrowingContinuation { (finished: CheckedContinuation<Void, any Error>) in
                sampler.terminationHandler = { process in
                    if process.terminationStatus == 0 { finished.resume() }
                    else { finished.resume(throwing: KinemaError("Idle CPU sampling failed.")) }
                }
                do { try sampler.run() }
                catch { finished.resume(throwing: error) }
            }
        } else {
            try await Task.sleep(for: .seconds(10))
        }
        let idleWall = Self.milliseconds(idleStart.duration(to: .now))
        metrics["idle_cpu_percent_one_core"] = Double(clock_gettime_nsec_np(CLOCK_PROCESS_CPUTIME_ID) - cpu) / (idleWall * 10_000)
        metrics["idle_frames"] = Double(indices.withLock { $0.count } - initial)
        engine.setTimeline(sequence.timeline, project: sequence.project)
        engine.playRange = nil
        return metrics
    }

    private func measureScrub(_ engine: PlaybackEngine) async throws -> [String: Double] {
        // The preview is half size. The scheduler automatically replaces it with an exact full-size frame.
        engine.quality = .half
        defer { engine.quality = .full }
        let received = Mutex((MediaTime.zero, Optional<ContinuousClock.Instant>.none, Optional<ContinuousClock.Instant>.none))
        let listener = engine.observeFrames { frame in
            let time = ContinuousClock.now
            received.withLock {
                guard $0.0 == frame.time else { return }
                if $0.1 == nil { $0.1 = time }
                if frame.size == .uhd4K, $0.2 == nil { $0.2 = time }
            }
        }
        defer { listener.cancel() }
        var preview: [Double] = []
        var exact: [Double] = []
        var rng: UInt64 = 7021
        var visited = Set<Int>()
        while visited.count < 100 {
            rng = rng &* 6364136223846793005 &+ 1
            let index = 1 + Int((rng >> 32) % 1798)
            guard visited.insert(index).inserted else { continue }
            let target = Self.rate.time(ofFrame: index)
            received.withLock { $0 = (target, nil, nil) }
            let start = ContinuousClock.now
            engine.seek(to: target, access: .scrub)
            try await Self.wait(seconds: 4) { received.withLock { $0.2 != nil } }
            let result = received.withLock { $0 }
            preview.append(Self.milliseconds(start.duration(to: try #require(result.1))))
            exact.append(Self.milliseconds(start.duration(to: try #require(result.2))))
        }
        var timings: [String: Double] = [:]
        Self.addTiming(preview, "preview", to: &timings)
        Self.addTiming(exact, "exact", to: &timings)
        return timings
    }

    private func measureScopes(_ engine: PlaybackEngine) async throws -> [String: Double] {
        let renderer = try ScopeRenderer()
        let frame = try await engine.renderFrame(at: MediaTime(seconds: 3))
        IntegratedPicture().save(frame, frame.size == .uhd4K ? "reference-R4K" : "reference-R1")
        var result: [String: Double] = [:]
        for kind in ScopeKind.allCases {
            let size = PixelSize(width: 512, height: 256)
            _ = try await renderer.render(kind, of: frame, size: size)
            var durations: [Double] = []
            for _ in 0..<12 {
                let start = ContinuousClock.now
                let scope = try await renderer.render(kind, of: frame, size: size)
                #expect(scope.size == size)
                durations.append(Self.milliseconds(start.duration(to: .now)))
            }
            Self.addTiming(durations, kind.rawValue, to: &result)
        }
        let size = PixelSize(width: 512, height: 256)
        // Hand off a picture only when the scope worker is ready to start its next analysis.
        let (pictures, output) = AsyncStream<VideoFrame>.makeStream(bufferingPolicy: .bufferingNewest(0))
        let displayed = Mutex<Set<MediaTime>>([])
        let range = TimeRange(start: MediaTime(seconds: 40), end: MediaTime(seconds: 43))
        let observer = engine.observeFrames { frame in
            guard range.contains(frame.time) else { return }
            displayed.withLock { _ = $0.insert(frame.time) }
            output.yield(frame)
        }
        let scopes = Task(priority: .utility) {
            var latencies: [Double] = []
            for await picture in pictures {
                let start = ContinuousClock.now
                _ = try await renderer.render(.rgbParade, of: picture, size: size)
                latencies.append(Self.milliseconds(start.duration(to: .now)))
            }
            return latencies
        }
        defer { observer.cancel(); output.finish(); scopes.cancel(); engine.pause() }
        engine.playRange = range
        engine.seek(to: range.start)
        engine.play()
        try await Self.wait(seconds: 10) { !engine.isPlaying }
        observer.cancel()
        output.finish()
        let latencies = try await scopes.value
        try #require(!latencies.isEmpty, "Concurrent playback must exercise the scopes.")
        result["concurrent_delivered"] = Double(displayed.withLock { $0.count })
        result["concurrent_dropped"] = Double(engine.droppedFrameCount)
        result["concurrent_updates"] = Double(latencies.count)
        Self.addTiming(latencies, "concurrent_rgb_parade", to: &result)
        return result
    }

    private func measureAudio(_ sequence: ReferenceSequence, sources: [UUID: any AudioSampleSource]) -> [String: Double] {
        let mixer = AudioMixer()
        mixer.setProgram(AudioProgram(timeline: sequence.timeline, project: sequence.project, sources: sources))
        let count = 128
        let channels = (0..<2).map { _ in UnsafeMutablePointer<Float>.allocate(capacity: count) }
        defer { for channel in channels { channel.deallocate() } }
        var durations: [Double] = []
        let blocks = Self.measurementDuration * 48_000 / count
        durations.reserveCapacity(blocks)
        channels.withUnsafeBufferPointer { pointers in
            for block in 0..<blocks {
                let start = ContinuousClock.now
                mixer.render(from: Int64(block * count), frameCount: count, into: pointers)
                durations.append(Self.milliseconds(start.duration(to: .now)))
            }
        }
        let peak = mixer.takePeakLevels().max() ?? 0
        #expect(peak > 0.01)
        var result: [String: Double] = ["blocks": Double(blocks), "peak": Double(peak)]
        Self.addTiming(durations, "block", to: &result)
        return result
    }

    private func measureExport(_ sequence: ReferenceSequence, codec: VideoCodec, range: TimeRange,
                               services: EngineServices, in scratch: URL) async throws -> [String: Double] {
        let output = scratch.appending(path: "export-\(codec.rawValue).mov")
        defer { try? FileManager.default.removeItem(at: output) }
        let lastAppend = Mutex<ContinuousClock.Instant?>(nil)
        let start = ContinuousClock.now
        let context = WorkContext(progress: { fraction in
            if fraction >= 0.99 && fraction < 1 { lastAppend.withLock { $0 = .now } }
        })
        try await Exporter.export(timeline: sequence.timeline, project: sequence.project, range: range,
                                  settings: ExportSettings(container: .mov, videoCodec: codec), to: output, services: services,
                                  context: context)
        let finished = ContinuousClock.now
        let wall = Self.milliseconds(start.duration(to: finished)) / 1000
        let seal = lastAppend.withLock { $0.map { Self.milliseconds($0.duration(to: finished)) / 1000 } ?? 0 }
        let read = try await ExportInspection.inspect(output, format: codec == .hevc10 ? PixelFormats.yuv10 : PixelFormats.yuv8)
        #expect(read.frames == Self.rate.frameIndex(at: range.duration))
        #expect(abs(read.duration - range.duration.seconds) <= Self.rate.frameDuration.seconds)
        #expect(abs(read.firstPTS) < 0.0001)
        #expect(abs(read.lastPTS + Self.rate.frameDuration.seconds - range.duration.seconds) < 0.0001)
        #expect(read.maximumBoundaryDeltaMS < 1000 / 30)
        let asset = try await services.media.importAsset(at: output)
        let audio = try await services.media.audio(for: asset, sampleRate: 48_000)
        var burstDrift: [Double] = []
        var samples = [Float](repeating: 0, count: 3_200)
        for second in 1..<Int(range.duration.seconds) {
            let windowStart = Int64(second * 48_000 - 800)
            let peakIndex = samples.withUnsafeMutableBufferPointer { buffer in
                guard let address = buffer.baseAddress else { return 0 }
                audio.read(channel: 0, from: windowStart, count: buffer.count, into: address)
                return buffer.indices.max(by: { abs(buffer[$0]) < abs(buffer[$1]) }) ?? 0
            }
            #expect(abs(samples[peakIndex]) > 0.05)
            // The source's Hann-windowed burst peaks at the center of the first video frame of the second.
            burstDrift.append(Double(abs(peakIndex - 1600)) / 48)
        }
        let maxDrift = burstDrift.max() ?? 0
        #expect(maxDrift < 1000 / 60)
        return ["wall_s": wall, "finish_and_mux_s": seal, "speed_x": range.duration.seconds / wall, "duration_s": read.duration,
                "decoded_frames": Double(read.frames), "fps": read.frameRate,
                "track_boundary_delta_ms": read.maximumBoundaryDeltaMS, "audio_burst_offset_max_ms": maxDrift]
    }

    private static func addTiming(_ values: [Double], _ key: String, to result: inout [String: Double]) {
        let sorted = values.sorted()
        guard let maximum = sorted.last else { return }
        result[key + "_p50_ms"] = sorted[sorted.count / 2]
        result[key + "_p95_ms"] = sorted[max(0, (95 * sorted.count + 99) / 100 - 1)]
        result[key + "_max_ms"] = maximum
    }

    private static func milliseconds(_ duration: Duration) -> Double {
        Double(duration.components.seconds) * 1000 + Double(duration.components.attoseconds) / 1e15
    }

    private static func wait(seconds: Int, until condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(seconds)
        while !condition() {
            guard ContinuousClock.now < deadline else { throw KinemaError("A reference playback operation timed out.") }
            try await Task.sleep(for: .milliseconds(2))
        }
    }

    private static func cpuByQoS() -> [String: UInt64] {
        var usage = rusage_info_v4()
        let result = withUnsafeMutablePointer(to: &usage) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                proc_pid_rusage(getpid(), RUSAGE_INFO_V4, $0)
            }
        }
        guard result == 0 else { return [:] }
        return ["default": usage.ri_cpu_time_qos_default, "maintenance": usage.ri_cpu_time_qos_maintenance,
                "background": usage.ri_cpu_time_qos_background, "utility": usage.ri_cpu_time_qos_utility,
                "legacy": usage.ri_cpu_time_qos_legacy, "user_initiated": usage.ri_cpu_time_qos_user_initiated,
                "user_interactive": usage.ri_cpu_time_qos_user_interactive]
    }

    private struct Memory {
        var resident = 0.0
        var footprint = 0.0

        init() {
            var info = task_vm_info_data_t()
            var count = mach_msg_type_number_t(MemoryLayout.size(ofValue: info) / 4)
            let status = withUnsafeMutablePointer(to: &info) {
                $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                    task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
                }
            }
            if status == KERN_SUCCESS {
                resident = Double(info.resident_size) / 1e6
                footprint = Double(info.phys_footprint) / 1e6
            }
        }
    }
}
