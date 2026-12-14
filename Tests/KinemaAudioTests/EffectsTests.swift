import Foundation
import Testing
import KinemaCore
@testable import KinemaAudio

private func effect(_ id: String, _ values: [String: Double] = [:]) -> EffectInstance {
    EffectInstance(typeID: "audio." + id, params: values.mapValues(AnimatedValue.number))
}

private func process(_ fx: EffectInstance, _ ch: [[Float]]) -> [[Float]] {
    let p = timelineProgram(MemoryAudioSource(sampleRate: testRate, channels: ch)) { _, c in c.effects = [fx] }
    return mixed(p, ch[0].count)
}

@Suite struct StreamingEffects {
    @Test func registryAndArbitraryBlocksWithEffects() {
        #expect(Set(AudioEffects.descriptors.map(\.id)).count == 17)
        let signal = memory((0..<2400).map { sinf(Float($0) * 0.82) })
        for desc in AudioEffects.descriptors {
            let p = timelineProgram(signal) { t, _ in t.audioTracks[0].effects = [desc.makeInstance()] }
            let m = AudioMixer()
            m.setProgram(p)
            let whole = mixed(p, 2400)[0]
            var pieces: [Float] = []
            for n in [3, 74, 240, 1, 990, 1092] { pieces += samples(m, pieces.count, n)[0] }
            #expect(zip(whole, pieces).allSatisfy { abs($0 - $1) < 2e-6 }, "Block independence: \(desc.id)")
        }
    }

    @Test func staticFilterAndDynamicsResponses() {
        let sine = (0..<4800).map { Float(sin(2 * .pi * 1000 * Double($0) / testRate)) }
        let eq = process(effect("eq", ["band5.gain": 6]), [sine, sine])[0]
        #expect(abs((eq.suffix(1000).max() ?? 0) - Float(linearGain(6))) < 0.002)
        for id in ["highpass", "lowpass"] {
            let filter = process(effect(id, ["frequency": 1000]), [sine, sine])[0]
            #expect(abs((filter.suffix(1000).max() ?? 0) - sqrt(0.5)) < 0.003)
        }
        let ones = Array(repeating: Float(1), count: 4800), low = ones.map { $0 * 0.0001 }
        let compressed = process(effect("compressor", ["threshold": -20, "ratio": 4, "knee": 0, "attack": 0]), [ones, ones])
        #expect(abs(compressed[0][512] - Float(linearGain(-15))) < 1e-5)
        let gated = process(effect("gate"), [low, low])
        #expect((gated[0].max() ?? 1) < 0.000001)
        let treble = (0..<4800).map { Float(sin(2 * .pi * 6800 * Double($0) / testRate)) }
        #expect((process(effect("deesser"), [treble, treble])[0].suffix(1000).max() ?? 1) < 0.3)
        let hum = (0..<24_000).map { Float(sin(2 * .pi * 60 * Double($0) / testRate)) }
        #expect((process(effect("dehum", ["fundamental": 1]), [hum, hum])[0].suffix(4000).max() ?? 1) < 0.02)
        let quiet = sine.map { $0 * 0.0001 }
        #expect((process(effect("noisereduction"), [quiet, quiet])[0].max() ?? 1) < 0.00002)
        let bass = (0..<4800).map { Float(sin(2 * .pi * 70 * Double($0) / testRate)) }
        let mb = process(effect("multiband", ["band1.threshold": -35, "band1.ratio": 10, "band1.attack": 0]), [bass, bass])
        #expect((mb[0].suffix(1000).max() ?? 1) < 0.3)
    }

    @Test func limiterDetectsIntersamplePeaksAndCompensatesLookahead() throws {
        let signal = (0..<12_000).map { Float(1.3 * sin((Double($0) + 0.5) * .pi / 2)) }
        let result = process(effect("limiter", ["ceiling": -6]), [signal, signal])
        let report = try AudioEffects.analyzeLoudness(memory(result[0]), frames: 128..<11_800)
        #expect(report.truePeak <= linearGain(-6) + 1e-4)
        #expect(report.truePeak > linearGain(-7))
        #expect(abs(result[0][0]) > 0.1)
    }

    @Test func delayModulationReverbAndChannelRouting() {
        var impulse = Array(repeating: Float(0), count: 4400)
        impulse[0] = 1
        let delayed = process(effect("delay", ["delay": 10, "mix": 100, "feedback": 50]), [impulse, impulse])[0]
        #expect(delayed[0] == 0 && delayed[480] == 1 && delayed[960] == 0.5)
        for id in ["chorus", "flanger", "reverb"] {
            let wave = process(effect(id), [impulse, impulse])[0]
            #expect(wave[0] > 0 && wave[0] <= 1)
            #expect(wave.dropFirst().contains { abs($0) > 0.01 })
        }
        let left: [Float] = [0.8, -0.4], right: [Float] = [0.2, 0.4]
        #expect(process(effect("channels"), [left, right]) == [right, left])
        #expect(process(effect("channels", ["mode": 2]), [left, right]) == [left, left])
        #expect(process(effect("channels", ["mode": 3]), [left, right]) == [right, right])
        #expect(process(effect("width", ["width": 0]), [left, right]) == [[0.5, 0], [0.5, 0]])
        #expect(abs(process(effect("gain", ["gain": 6]), [left, right])[0][0] - 0.8 * Float(linearGain(6))) < 1e-6)
    }

    @Test func bs1770CalibrationGateAndCancellation() throws {
        // BS.1770 Annex 1 calibration: a stereo 1 kHz sine with -23 dBFS peak measures -23 LUFS.
        let amplitude = linearGain(-23)
        let tone = (0..<48_000).map { Float(amplitude * sin(2 * .pi * Double($0) / 48)) }
        let result = try AudioEffects.analyzeLoudness(memory(tone))
        #expect(abs(result.integratedLUFS + 23) < 0.06)
        #expect(abs((result.gainAdjustment(to: -16) ?? 0) - 7) < 0.06)
        let peak = try AudioEffects.analyzeLoudness(memory((0..<2000).map { sinf((Float($0) + 0.5) * .pi / 2) }))
        #expect(peak.truePeak > 0.98)
        let padded = Array(repeating: Float(0), count: 48_000) + tone
        let gated = try AudioEffects.analyzeLoudness(memory(padded))
        #expect(gated.integratedLUFS > -24.5 && gated.integratedLUFS < -23)
        let silent = try AudioEffects.analyzeLoudness(memory([0]))
        #expect(silent.integratedLUFS == -.infinity && silent.gainAdjustment(to: -14) == nil)
        #expect(throws: CancellationError.self) {
            try AudioEffects.analyzeLoudness(memory(tone), context: WorkContext(isCancelled: { true }))
        }
    }
}
