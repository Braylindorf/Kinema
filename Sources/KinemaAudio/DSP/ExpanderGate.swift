// Adapted from the BSuite Spectra DSP library.
import KinemaCore
import Foundation

/// Downward expansion with a range limit, hold and separate opening/closing thresholds.
final class ExpanderGate: AudioEffect {
    static let descriptor = EffectDescriptor(
        id: "audio.gate", name: "Expander / Gate", category: "Dynamics", kind: .audio,
        parameters: [.db("threshold", "Threshold", -100...0, -45),
                     .init(id: "ratio", name: "Ratio", unit: ":1", range: 1...100, defaultValue: 4),
                     .db("range", "Range", 0...120, 65),
                     .ms("attack", "Attack", 0...200, 2),
                     .ms("hold", "Hold", 0...1000, 40),
                     .ms("release", "Release", 0...3000, 120),
                     .db("hysteresis", "Hysteresis", 0...24, 4)])
    private var settings = descriptor.parameters.map(\.scalarDefault)
    private var rate = 48_000.0, attack = 0.0, release = 0.0
    private var channels = 0, hold = 0, remaining = 0
    private var open = false, gain = 0.0
    private var threshold = 0.0, closing = 0.0, rangeGain = 0.0

    init() {}
    func prepare(sampleRate: Double, channelCount: Int, maxFrames: Int) {
        rate = sampleRate
        channels = channelCount
        update()
        reset()
    }
    private func update() {
        attack = timeCoefficient(settings[3], rate)
        release = timeCoefficient(settings[5], rate)
        hold = Int((settings[4] * rate / 1000).rounded())
        threshold = linearGain(settings[0])
        closing = linearGain(settings[0] - settings[6])
        rangeGain = linearGain(-settings[2])
    }
    func setParameter(_ id: String, value: Double) {
        let specs = Self.descriptor.parameters
        guard let i = specs.firstIndex(where: { $0.id == id }) else { return }
        settings[i] = specs[i].bounded(value)
        update()
    }
    func reset() {
        open = false
        remaining = 0
        gain = settings[1] == 1 ? 1 : rangeGain
    }

    func process(_ buffers: UnsafePointer<UnsafeMutablePointer<Float>>, frameCount: Int) {
        guard channels > 0, frameCount > 0 else { return }
        for i in 0..<frameCount {
            var peak = 0.0
            for c in 0..<channels { peak = max(peak, Double(abs(buffers[c][i]))) }
            if peak >= (open ? closing : threshold) {
                open = true
                remaining = hold
            } else if remaining > 0 {
                remaining -= 1
            } else {
                open = false
            }
            let target = open || settings[1] == 1 ? 1 :
                max(rangeGain, linearGain((settings[1] - 1) * min(0, levelDB(peak) - settings[0])))
            gain = flushTiny(target + (target > gain ? attack : release) * (gain - target))
            for c in 0..<channels { buffers[c][i] *= Float(gain) }
        }
    }
}
