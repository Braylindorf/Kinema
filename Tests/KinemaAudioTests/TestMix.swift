import Foundation
import Testing
import KinemaCore
@testable import KinemaAudio

let testRate = 48_000.0
func sampleTime(_ frame: Int) -> MediaTime { MediaTime(sample: Int64(frame), sampleRate: testRate) }
func memory(_ samples: [Float], mono: Bool = false) -> MemoryAudioSource {
    MemoryAudioSource(sampleRate: testRate, channels: mono ? [samples] : [samples, samples])
}
func timelineProgram(_ source: any AudioSampleSource, edit: (inout Timeline, inout Clip) -> Void = { _, _ in }) -> AudioProgram {
    let id = UUID()
    var t = Timeline(name: "Audio", videoTrackCount: 0, audioTrackCount: 1)
    var c = Clip(name: "Source", content: .media(assetID: id), start: .zero, duration: sampleTime(Int(source.frameCount)))
    edit(&t, &c)
    t.audioTracks[0].clips = [c]
    return AudioProgram(timeline: t, project: Project(), sources: [id: source])
}

func samples(_ mixer: AudioMixer, _ start: Int, _ length: Int) -> [[Float]] {
    let p = Planes(mixer.channelCount, capacity: length)
    mixer.render(from: Int64(start), frameCount: length, into: p.buffers)
    return (0..<mixer.channelCount).map { Array(UnsafeBufferPointer(start: p[$0], count: length)) }
}
func mixed(_ program: AudioProgram, _ count: Int, from: Int = 0) -> [[Float]] {
    let m = AudioMixer()
    m.setProgram(program)
    return samples(m, from, count)
}

@Suite struct TimelineSound {
    @Test func samplePlacementMonoPanFadeAndMeters() throws {
        let signal = memory(Array(repeating: 1, count: 60), mono: true)
        let p = timelineProgram(signal) { t, c in
            c.start = sampleTime(3); c.duration = sampleTime(12)
            c.fadeIn = sampleTime(4); c.fadeOut = sampleTime(4)
            t.audioTracks[0].pan = 0.5
        }
        let m = AudioMixer()
        m.setProgram(p)
        let out = samples(m, 0, 17)
        for f in 0..<17 {
            let x = min(Double(f - 3) / 4, Double(15 - f) / 4, 1)
            let expected = Float(sin(max(0, x) * .pi / 2) * sqrt(0.5))
            #expect(abs(out[1][f] - expected) < 1e-6)
            #expect(abs(out[0][f] - expected * 0.5) < 1e-6)
        }
        let meters = try #require(m.takeTrackPeakLevels().values.first)
        #expect(meters == out.map { $0.max() ?? 0 })
        #expect(m.takeTrackPeakLevels().values.first == [0, 0])
    }
    @Test func resamplingAndSourceTimeAutomation() {
        let ramp = memory((0..<600).map { Float($0) / 600 })
        for step in [0.5, 1.0, 1.25, 2.0, -1.0, -1.5] {
            let p = timelineProgram(ramp) { _, c in
                c.sourceStart = sampleTime(240); c.speed = abs(step); c.isReversed = step < 0
                c.volume = AnimatedValue(.number(-80), keyframes: [
                    Keyframe(time: sampleTime(100), value: .number(-12)), Keyframe(time: sampleTime(400), value: .number(0))])
                c.pan = .number(-1)
            }
            let out = mixed(p, 48)
            for i in 0..<48 {
                let f = 240 + Double(i) * step
                let expected = f / 600 * Decibels.toLinear(-12 + (f - 100) * 12 / 300)
                #expect(abs(Double(out[0][i]) - expected) < 0.00002)
                #expect(out[1][i] == 0)
            }
        }
    }
    @Test func transitionHandlesAndCurves() {
        for id in AudioEffects.transitionDescriptors.map(\.id) {
            let a = UUID(), b = UUID()
            var t = Timeline(name: "Transition", videoTrackCount: 0, audioTrackCount: 1)
            t.audioTracks[0].clips = [
                Clip(name: "A", content: .media(assetID: a), start: .zero, duration: sampleTime(20)),
                Clip(name: "B", content: .media(assetID: b), start: sampleTime(20), duration: sampleTime(20), sourceStart: sampleTime(10))]
            t.audioTracks[0].transitions = [ClipTransition(typeID: id, cut: sampleTime(20), range: TimeRange(start: sampleTime(16), end: sampleTime(24)))]
            let ones = Array(repeating: Float(1), count: 60), zeros = Array(repeating: Float(0), count: 60)
            let p = AudioProgram(timeline: t, project: Project(), sources: [
                a: MemoryAudioSource(sampleRate: testRate, channels: [ones, zeros]),
                b: MemoryAudioSource(sampleRate: testRate, channels: [zeros, ones])])
            let out = mixed(p, 40)
            for i in 16...24 {
                for c in 0...1 {
                    let x = Double(c == 0 ? 24 - i : i - 16) / 8
                    let expected = id == BuiltIn.constantPowerCrossfade ? sin(x * .pi / 2) :
                        (id == "audio.exponential" ? expm1(5 * x) / expm1(5) : x)
                    #expect(abs(Double(out[c][i]) - expected) < 0.00001)
                }
            }
        }
    }
    @Test func nestedTrimAndCycle() {
        let asset = UUID()
        var child = Timeline(name: "Child"), outer = Timeline(name: "Parent")
        child.audioTracks[0].clips = [Clip(name: "A", content: .media(assetID: asset), start: sampleTime(20), duration: sampleTime(90))]
        outer.audioTracks[0].clips = [Clip(name: "Child", content: .nested(timelineID: child.id), start: sampleTime(4),
                                          duration: sampleTime(30), sourceStart: sampleTime(21))]
        child.audioTracks[1].clips = [Clip(name: "Cycle", content: .nested(timelineID: outer.id), start: .zero, duration: sampleTime(30))]
        var project = Project()
        project.timelines = [outer, child]
        let p = AudioProgram(timeline: outer, project: project, sources: [asset: memory((0..<90).map(Float.init))])
        #expect(AudioProgram.assetIDs(in: outer, project: project) == [asset])
        #expect(mixed(p, 8)[0] == [0, 0, 0, 0, 1, 2, 3, 4])
    }
    @Test func repeatedEditsAndSeekAreBounded() {
        let source = Array(repeating: Float(1), count: 2048)
        let a = timelineProgram(memory(source)), b = timelineProgram(memory(source.map { -$0 }))
        let m = AudioMixer()
        m.setProgram(a)
        var stream = samples(m, 0, 256)[0]
        for (i, p) in [b, a, b, a, b].enumerated() {
            m.setProgram(p)
            stream += samples(m, 256 + i * 57, 57)[0]
        }
        stream += samples(m, stream.count, 256)[0]
        #expect(stream.last == -1)
        #expect(zip(stream.dropFirst(), stream).allSatisfy { abs($0 - $1) < 0.011 })
        let seek = samples(m, 0, 255)[0]
        #expect(seek.first == 0 && seek.last == -1)
    }

    @Test func arbitraryBlocksAreIdentical() {
        let signal = memory((0..<3600).map { Float(sin(Double($0) * 0.17)) })
        let p = timelineProgram(signal) { _, c in c.speed = 0.75; c.fadeIn = sampleTime(123); c.volume = .number(-3) }
        let whole = mixed(p, 3000)
        let m = AudioMixer()
        m.setProgram(p)
        var result: [Float] = []
        for n in [1, 3, 93, 512, 125, 1000, 1266] { result += samples(m, result.count, n)[0] }
        #expect(result == whole[0])
    }
}

extension TimelineSound {
    @Test func surroundDownmixAndDiscreteOutput() {
        for (input, stereo) in [
            ([Float(1), 2, 3, 4], [1 + 3 * sqrtf(0.5), 2 + 4 * sqrtf(0.5)]),
            ([Float(1), 2, 3, 99, 4, 5], [1 + 7 * sqrtf(0.5), 2 + 8 * sqrtf(0.5)])] {
            let p = timelineProgram(MemoryAudioSource(sampleRate: testRate, channels: input.map { [$0] }))
            let result = mixed(p, 1)
            #expect(zip(result, stereo).allSatisfy { abs($0[0] - $1) < 1e-5 })
            let mono = AudioMixer(channelCount: 1)
            mono.setProgram(p)
            #expect(abs(samples(mono, 0, 1)[0][0] - (stereo[0] + stereo[1]) * 0.5) < 1e-5)
            let surround = AudioMixer(channelCount: input.count)
            surround.setProgram(p)
            #expect(samples(surround, 0, 1) == input.map { [$0] })
        }
    }

    @Test func adjacentClipInsertHistoryIsIndependent() {
        let id = UUID()
        var t = Timeline(name: "Delay line reuse", videoTrackCount: 0, audioTrackCount: 1)
        let delay = EffectInstance(typeID: "audio.delay", params: ["delay": .number(1), "mix": .number(100), "feedback": .number(0)])
        t.audioTracks[0].clips = (0..<16).map { i in
            var c = Clip(name: "Cut", content: .media(assetID: id), start: sampleTime(i * 80), duration: sampleTime(80),
                         sourceStart: sampleTime(i == 0 ? 0 : 100))
            c.effects = [delay]
            return c
        }
        var signal = Array(repeating: Float(0), count: 180)
        signal[0] = 1; signal[64] = 1
        let p = AudioProgram(timeline: t, project: Project(), sources: [id: memory(signal)])
        let graph = MixGraph(p, channels: 2)
        #expect(graph.tracks[0].voices[0].chain === graph.tracks[0].voices[15].chain)
        let out = mixed(p, 1200)[0]
        #expect(out[48] == 1)
        #expect(out.dropFirst(80).allSatisfy { $0 == 0 })
    }
}
