import Darwin
import Dispatch
import Foundation
import Synchronization
import Testing
import KinemaCore
@testable import KinemaAudio

private func referenceTimeline() -> (Timeline, [UUID: any AudioSampleSource]) {
    let signal = memory((0..<96_000).map { 0.18 * sinf(Float($0) * 0.063) })
    let id = UUID()
    var t = Timeline(name: "R1 sound", videoTrackCount: 0, audioTrackCount: 8)
    for i in t.audioTracks.indices {
        t.audioTracks[i].clips = [Clip(name: "Tone", content: .media(assetID: id), start: .zero, duration: sampleTime(96_000))]
        t.audioTracks[i].effects = [
            EffectInstance(typeID: "audio.eq", params: ["band4.gain": .number(-3), "band5.gain": .number(5)]),
            EffectInstance(typeID: "audio.compressor", params: ["threshold": .number(-24)])]
    }
    return (t, [id: signal])
}

// Based on SpectraEngineTests' opt-in, thread-filtered macOS malloc_logger probe.
private typealias MallocLogger = @convention(c) (UInt32, UInt, UInt, UInt, UInt, UInt32) -> Void
private let observedThread = Atomic<UInt64>(0), heapEvents = Atomic<Int>(0)
private let countHeap: MallocLogger = { _, _, _, _, _, _ in
    let target = observedThread.load(ordering: .relaxed)
    guard target != 0 else { return }
    var id: UInt64 = 0
    pthread_threadid_np(nil, &id)
    if id == target { heapEvents.wrappingAdd(1, ordering: .relaxed) }
}

@Suite(.serialized) struct AudioMeasurements {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["KINEMA_AUDIO_BENCH"] == "1"))
    func releaseMeasurements() throws {
        var (t, sources) = referenceTimeline()
        let m = AudioMixer(), block = Planes(2, capacity: 2048)
        let p = AudioProgram(timeline: t, project: Project(), sources: sources)
        m.setProgram(p)
        m.render(from: 0, frameCount: 128, into: block.buffers)
        func ns() -> UInt64 { DispatchTime.now().uptimeNanoseconds }
        var costs: [Double] = []
        for i in 1..<750 {
            let start = ns()
            m.render(from: Int64(i * 128), frameCount: 128, into: block.buffers)
            costs.append(Double(ns() - start) * 0.001)
        }
        let mean = costs.reduce(0, +) / Double(costs.count)
        print("R1 128 frames mean \(mean) us, p99 \(costs.sorted()[costs.count * 99 / 100]) us, max \(costs.max() ?? 0) us, \(mean * 0.0375)% of period")
        let start = ns()
        for f in stride(from: 0, to: 96_000, by: 2048) {
            m.render(from: Int64(f), frameCount: min(2048, 96_000 - f), into: block.buffers)
        }
        print("R1 offline mix \(2e9 / Double(ns() - start))x realtime")
        for i in t.audioTracks.indices {
            let template = t.audioTracks[i].clips[0]
            t.audioTracks[i].clips = (0..<250).map { n in
                Clip(name: "Cut", content: template.content, start: sampleTime(n * 1000), duration: sampleTime(1000))
            }
        }
        let before = ns()
        let large = AudioProgram(timeline: t, project: Project(), sources: sources)
        let parsed = ns()
        m.setProgram(large)
        print("2000 clips snapshot \(Double(parsed - before) / 1e6) ms, graph preparation + handoff \(Double(ns() - parsed) / 1e6) ms")
        #expect(large.frameCount == 250_000)
        let output = AudioOutput(mixer: m, usesDevice: false)
        try output.start(at: .zero)
        var residuals: [Double] = []
        for _ in 0..<200 {
            let a = ns(), actual = output.currentTime.seconds, b = ns()
            residuals.append(actual * 1e9 - (Double(a) + Double(b)) * 0.5)
            usleep(200)
        }
        output.stop()
        let average = residuals.reduce(0, +) / Double(residuals.count)
        print("Silent clock residual standard deviation \(sqrt(residuals.reduce(0) { $0 + pow($1 - average, 2) } / Double(residuals.count)) / 1000) us")
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["KINEMA_AUDIO_MALLOC"] == "1"))
    func renderHeapEvents() throws {
        let (t, sources) = referenceTimeline()
        let p = AudioProgram(timeline: t, project: Project(), sources: sources)
        let m = AudioMixer(), block = Planes(2)
        let handle = try #require(dlopen("/usr/lib/libSystem.B.dylib", RTLD_LAZY))
        defer { dlclose(handle) }
        let raw = try #require(dlsym(handle, "malloc_logger"))
        let hook = raw.assumingMemoryBound(to: Optional<MallocLogger>.self)
        let old = hook.pointee
        hook.pointee = countHeap
        defer { hook.pointee = old }
        let allocate = unsafeBitCast(try #require(dlsym(handle, "malloc")), to: (@convention(c) (Int) -> UnsafeMutableRawPointer?).self)
        let release = unsafeBitCast(try #require(dlsym(handle, "free")), to: (@convention(c) (UnsafeMutableRawPointer?) -> Void).self)
        var id: UInt64 = 0
        pthread_threadid_np(nil, &id)
        observedThread.store(id, ordering: .relaxed)
        release(allocate(1024))
        observedThread.store(0, ordering: .relaxed)
        try #require(heapEvents.exchange(0, ordering: .relaxed) >= 2)
        m.setProgram(p)
        m.render(from: 0, frameCount: 128, into: block.buffers)
        m.setProgram(p)
        observedThread.store(id, ordering: .relaxed)
        for i in 1...8 { m.render(from: Int64(128 * i), frameCount: 128, into: block.buffers) }
        m.render(from: 10_000, frameCount: 128, into: block.buffers)
        observedThread.store(0, ordering: .relaxed)
        let events = heapEvents.load(ordering: .relaxed)
        print("Warmed R1 render, graph swap, seek: \(events) heap events")
        #expect(events == 0)

        var full = t
        full.audioTracks = [t.audioTracks[0]]
        full.audioTracks[0].clips[0].speed = 1.25
        full.audioTracks[0].effects = AudioEffects.descriptors.map { $0.makeInstance() }
        let everyEffect = AudioProgram(timeline: full, project: Project(), sources: sources)
        m.setProgram(everyEffect)
        m.render(from: 0, frameCount: 256, into: block.buffers)
        heapEvents.store(0, ordering: .relaxed)
        observedThread.store(id, ordering: .relaxed)
        for i in 1...8 { m.render(from: Int64(256 * i), frameCount: 256, into: block.buffers) }
        m.render(from: 12_000, frameCount: 128, into: block.buffers)
        observedThread.store(0, ordering: .relaxed)
        let effectEvents = heapEvents.load(ordering: .relaxed)
        print("All 17 effects plus SRC, continuous and seek: \(effectEvents) heap events")
        #expect(effectEvents == 0)

    }
}
