// Adapted from the BSuite Spectra DSP library.
import KinemaCore
import Foundation
/// Eight configurable bands with two independent Butterworth cut filters.
final class ParametricEQ: AudioEffect {
    private static let shapes: [Biquad.Shape] = [.bell, .lowShelf, .highShelf, .notch]
    private static let centers: [Double] = [50, 100, 250, 500, 1_000, 2_500, 5_000, 12_000]
    private static let parameters: [ParameterSpec] = {
        var specs: [ParameterSpec] = []
        for (index, center) in centers.enumerated() {
            let key = "band\(index + 1)"
            let group = "Band \(index + 1)"
            specs += [
                .toggle(id: key + ".on", name: "Enabled", defaultValue: true, group: group),
                .choice(id: key + ".shape", name: "Shape", options: ["Bell", "Low Shelf", "High Shelf", "Notch"], group: group),
                .hz(key + ".frequency", "Frequency", 10...96_000, center, group: group),
                .db(key + ".gain", "Gain", -30...30, 0, group: group),
                ParameterSpec(id: key + ".q", name: "Q", range: 0.1...30, defaultValue: 0.7071067812,
                              group: group),
            ]
        }
        for (key, group, hz) in [("highPass", "High-Pass", 80.0), ("lowPass", "Low-Pass", 16_000.0)] {
            specs += [
                .toggle(id: key + ".on", name: "Enabled", group: group),
                .hz(key + ".frequency", "Frequency", 10...96_000, hz, group: group),
                .choice(id: key + ".slope", name: "Slope", options: ["12 dB/oct", "24 dB/oct", "36 dB/oct", "48 dB/oct"], group: group),
            ]
        }
        return specs
    }()

    static let descriptor = EffectDescriptor(
        id: "audio.eq", name: "Parametric Equalizer", category: "EQ", kind: .audio,
        parameters: parameters)

    private let bank = FilterBank(16)
    private var settings = parameters.map(\.scalarDefault)
    private var rate = 48_000.0

    init() {}

    private static func band(_ i: Int, _ settings: [Double], rate: Double) -> Biquad {
        let base = i * 5
        guard settings[base] >= 0.5, settings[base + 2] < rate / 2 else { return .identity }
        return .design(shapes[Int(settings[base + 1].rounded())], rate: rate,
                       hz: settings[base + 2], q: settings[base + 4], gain: settings[base + 3])
    }

    private static func cut(_ side: Int, _ stage: Int, _ settings: [Double], rate: Double) -> Biquad {
        let base = 40 + side * 3
        let stages = 1 + Int(settings[base + 2].rounded())
        guard settings[base] >= 0.5, stage < stages else { return .identity }
        let hz = settings[base + 1]
        let q = 1 / (2 * cos((2 * Double(stage) + 1) * .pi / Double(4 * stages)))
        return .design(side == 0 ? .highPass : .lowPass, rate: rate, hz: hz, q: q)
    }

    func prepare(sampleRate: Double, channelCount: Int, maxFrames: Int) {
        rate = sampleRate
        bank.prepare(channels: channelCount)
        for i in 0..<8 { bank.set(i, Self.band(i, settings, rate: rate)) }
        for side in 0..<2 { updateCut(side) }
        reset()
    }

    private func updateCut(_ side: Int) {
        for stage in 0..<4 { bank.set(8 + side * 4 + stage, Self.cut(side, stage, settings, rate: rate)) }
    }

    func setParameter(_ id: String, value: Double) {
        guard let i = Self.parameters.firstIndex(where: { $0.id == id }) else { return }
        settings[i] = Self.parameters[i].bounded(value)
        if i < 40 { bank.set(i / 5, Self.band(i / 5, settings, rate: rate)) }
        else { updateCut((i - 40) / 3) }
    }

    func process(_ buffers: UnsafePointer<UnsafeMutablePointer<Float>>, frameCount: Int) {
        bank.process(buffers, frames: frameCount)
    }

    func reset() { bank.reset() }

}
