import CoreAudio
import Foundation
import Testing
import KinemaCore
@testable import KinemaAudio

@Suite struct RoundTwoAudio {
    @Test func outputsMatchHALAndMissingPreferenceFallsBack() {
        let devices = AudioDevices.outputs()
        #expect(Set(devices.map(\.id)).count == devices.count)
        #expect(devices.allSatisfy { !$0.name.isEmpty && !$0.id.isEmpty })
        let system = OutputDevice.read(OutputDevice.system, kAudioHardwarePropertyDefaultOutputDevice, AudioDeviceID(0))
        let original = AudioDevices.preferredOutputUID
        defer { AudioDevices.preferredOutputUID = original }
        if let system, system != 0 {
            #expect(devices.filter(\.isSystemDefault).count == 1)
        }
        for (id, entry) in AudioDevices.deviceList() {
            AudioDevices.preferredOutputUID = entry.id
            #expect(AudioDevices.selected() == id)
        }
        AudioDevices.preferredOutputUID = UUID().uuidString
        #expect(AudioDevices.selected() == system)
    }

    @Test func holdsGroupsAndTransitionAlignment() {
        let source = memory(Array(repeating: 1, count: 50))
        let held = timelineProgram(source) { _, clip in clip.frameHold = .zero }
        #expect(mixed(held, 50)[0].allSatisfy { $0 == 0 })
        let grouped = timelineProgram(source) { _, clip in clip.groupID = UUID() }
        #expect(mixed(grouped, 50)[0].allSatisfy { $0 == 1 })
        for first in [16, 20, 24] {
            let id = UUID()
            var timeline = Timeline(name: "Handles", videoTrackCount: 0, audioTrackCount: 1)
            timeline.audioTracks[0].clips = [Clip(name: "A", content: .media(assetID: id), start: .zero, duration: sampleTime(24)),
                Clip(name: "B", content: .media(assetID: id), start: sampleTime(24), duration: sampleTime(24))]
            timeline.audioTracks[0].transitions = [ClipTransition(typeID: "audio.constantGain", cut: sampleTime(24),
                range: TimeRange(start: sampleTime(first), end: sampleTime(first + 8)))]
            let program = AudioProgram(timeline: timeline, project: Project(), sources: [id: memory(Array(repeating: 1, count: 24))])
            let out = mixed(program, 48)[0]
            for i in first..<(first + 8) {
                let fraction = Float(i - first) / 8
                #expect(out[i] == (i < 24 ? 1 - fraction : fraction))
            }
        }
    }

    @Test func presetsMatchDescriptors() throws {
        for descriptor in AudioEffects.descriptors {
            let presets = AudioEffects.presets(for: descriptor.id)
            #expect(!presets.isEmpty)
            for preset in presets {
                for (key, value) in preset.parameters {
                    let param = try #require(descriptor.parameters.first { $0.id == key })
                    let v = try #require(value.scalar)
                    #expect(param.bounded(v) == v)
                }
            }
        }
    }

    @Test func liveLoudnessAndTrackMeter() throws {
        let tone = (0..<144000).map { Float(0.1 * sin(2 * Double.pi * 1000 * Double($0) / testRate)) }
        let mixer = AudioMixer()
        mixer.setProgram(timelineProgram(memory(tone)))
        _ = samples(mixer, 0, tone.count)
        let meter = try #require(mixer.takeTrackLevels().values.first?.first)
        #expect(abs(meter.rms - 0.07071) < 0.002)
        #expect(abs(meter.truePeak - 0.1) < 0.001)
        #expect(mixer.takeTrackLevels().values.first?.first?.truePeak == 0)
        let levels = mixer.loudnessLevels()
        #expect(abs(levels.momentary + 20) < 0.1)
        #expect(abs(levels.shortTerm + 20) < 0.1)
    }

    @Test func varispeedRejectsAliasesAndImages() {
        for speed in [0.25, 0.5, 1, 2, 4] {
            let frequency = speed > 1 ? 20000.0 : 7000.0
            let tone = (0..<18000).map { Float(sin(2 * Double.pi * frequency * Double($0) / testRate)) }
            let program = timelineProgram(memory(tone)) { _, clip in clip.speed = speed }
            let buffer = mixed(program, 4096)[0]
            var energy = 0.0
            for i in 256..<4096 {
                let expected = speed > 1 ? 0 : sin(2 * Double.pi * frequency * Double(i) * speed / testRate)
                energy += pow(Double(buffer[i]) - expected, 2)
            }
            let db = 10 * log10(max(1e-20, 2 * energy / 3840))
            print("A3 varispeed", speed, db, "dB residual")
            #expect(db < -64)
        }
    }
}

extension RoundTwoAudio {
    @Test func nestedMixIncludesChildFadesInsertsAndFader() {
        let id = UUID()
        var child = Timeline(name: "Child"), parent = Timeline(name: "Parent")
        var clip = Clip(name: "Tone", content: .media(assetID: id), start: .zero, duration: sampleTime(240))
        clip.fadeIn = sampleTime(120)
        clip.effects = [EffectInstance(typeID: "audio.gain", params: ["gain": .number(-6)])]
        child.audioTracks[0].clips = [clip]
        child.audioTracks[0].volume = -3
        parent.audioTracks[0].clips = [Clip(name: "Nested", content: .nested(timelineID: child.id), start: .zero, duration: clip.duration)]
        var project = Project()
        project.timelines = [child, parent]
        let program = AudioProgram(timeline: parent, project: project, sources: [id: memory(Array(repeating: 1, count: 240))])
        let out = mixed(program, 240)[0]
        for i in out.indices {
            let expected = sin(min(1, Double(i) / 120) * .pi / 2) * Decibels.toLinear(-9)
            #expect(abs(Double(out[i]) - expected) < 1e-6)
        }
    }

    @Test func trackMetersHoldIntersamplePeakAcrossCallbacks() throws {
        let signal = (0..<2048).map { Float(0.8 * sin(.pi / 2 * Double($0) + .pi / 4)) }
        let mixer = AudioMixer()
        mixer.setProgram(timelineProgram(memory(signal)))
        _ = samples(mixer, 0, 1024)
        _ = mixer.takeTrackLevels()
        _ = samples(mixer, 1024, 1024)
        let meter = try #require(mixer.takeTrackLevels().values.first?.first)
        #expect(abs(meter.truePeak - 0.8) < 0.003)
        #expect(abs(meter.rms - Float(0.8 / sqrt(2.0))) < 0.003)
    }
}
