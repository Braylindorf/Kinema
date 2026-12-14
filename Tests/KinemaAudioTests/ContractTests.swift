// OWNER: lead (contract). These pin the meaning of the Audio contract; keep them passing.
import Foundation
import Testing
import KinemaCore
import KinemaTestSupport
@testable import KinemaAudio

@Suite struct AudioContract {
    func render(_ mixer: AudioMixer, from frame: Int64, count: Int) -> [[Float]] {
        var channels = [[Float]](repeating: [Float](repeating: 9, count: count), count: mixer.channelCount)
        var pointers: [UnsafeMutablePointer<Float>] = []
        for index in channels.indices { channels[index].withUnsafeMutableBufferPointer { pointers.append($0.baseAddress!) } }
        pointers.withUnsafeBufferPointer { mixer.render(from: frame, frameCount: count, into: $0) }
        return channels
    }

    @Test func aClipPlaysWhereItSitsAtItsVolume() {
        let assetID = UUID()
        var timeline = Timeline(name: "T")
        // One second of tone, placed at 1 s, 6 dB down, skipping the source's first half second.
        var clip = Clip(name: "Tone", content: .media(assetID: assetID), start: MediaTime(seconds: 1), duration: MediaTime(seconds: 1),
                        sourceStart: MediaTime(seconds: 0.5))
        clip.volume = .number(-6)
        timeline.place([PlacedClip(clip, on: .audio(0))], mode: .overwrite)
        let source = TestMedia.toneSource(seconds: 2, frequency: 480, amplitude: 0.5)
        let mixer = AudioMixer(sampleRate: 48_000, channelCount: 2)
        mixer.setProgram(AudioProgram(timeline: timeline, project: Project(), sources: [assetID: source]))

        let before = render(mixer, from: 0, count: 4800)
        #expect(before.allSatisfy { $0.allSatisfy { $0 == 0 } })
        let during = render(mixer, from: 60_000, count: 4800)
        let peak = during[0].map(abs).max() ?? 0
        #expect(abs(peak - 0.5 * Float(Decibels.toLinear(-6))) < 0.01)
        #expect(during[0] == during[1])
        // Sample-accurate: timeline frame 60 000 plays source frame 24 000 + 12 000.
        var expected = [Float](repeating: 0, count: 1)
        expected.withUnsafeMutableBufferPointer { source.read(channel: 0, from: 36_000, count: 1, into: $0.baseAddress!) }
        #expect(abs(during[0][0] - expected[0] * Float(Decibels.toLinear(-6))) < 0.0005)
        let after = render(mixer, from: 96_000, count: 4800)
        #expect(after.allSatisfy { $0.allSatisfy { $0 == 0 } })
        #expect((mixer.takePeakLevels().max() ?? 0) > 0.2)
        #expect((mixer.takePeakLevels().max() ?? 1) == 0)
    }

    @Test func muteAndSolo() {
        let assetID = UUID()
        var timeline = Timeline(name: "T")
        let clip = Clip(name: "Tone", content: .media(assetID: assetID), start: .zero, duration: MediaTime(seconds: 1))
        var second = clip
        second.id = UUID()
        timeline.place([PlacedClip(clip, on: .audio(0)), PlacedClip(second, on: .audio(1))], mode: .overwrite)
        let sources: [UUID: any AudioSampleSource] = [assetID: TestMedia.toneSource(amplitude: 0.25)]
        let mixer = AudioMixer()
        func peak() -> Float {
            mixer.setProgram(AudioProgram(timeline: timeline, project: Project(), sources: sources))
            return render(mixer, from: 4800, count: 4800)[0].map(abs).max() ?? 0
        }
        #expect(abs(peak() - 0.5) < 0.01)
        timeline.audioTracks[0].isEnabled = false
        #expect(abs(peak() - 0.25) < 0.01)
        timeline.audioTracks[0].isEnabled = true
        timeline.audioTracks[1].isSolo = true
        #expect(abs(peak() - 0.25) < 0.01)
    }

    @Test func theSilentOutputKeepsAClock() async throws {
        let output = AudioOutput(mixer: AudioMixer(), usesDevice: false)
        #expect(output.currentTime == .zero && !output.isRunning)
        try output.start(at: MediaTime(seconds: 10))
        try await Task.sleep(for: .milliseconds(120))
        let now = output.currentTime.seconds
        #expect(now > 10.05 && now < 11)
        output.stop()
        let stopped = output.currentTime
        try await Task.sleep(for: .milliseconds(30))
        #expect(output.currentTime == stopped && !output.isRunning)
    }
}
