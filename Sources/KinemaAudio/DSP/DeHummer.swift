// Adapted from the BSuite Spectra DSP library.
import KinemaCore
import Foundation
/// Cascaded mains-frequency notch filters with adjustable rejection.
final class DeHummer: AudioEffect {
    static let descriptor = EffectDescriptor(
        id: "audio.dehum", name: "DeHummer", category: "Restoration", kind: .audio,
        parameters: [.choice(id: "fundamental", name: "Mains Frequency", options: ["50 Hz", "60 Hz"]),
                     .init(id: "harmonics", name: "Harmonics", range: 1...16, defaultValue: 6),
                     .hz("width", "Width", 1...60, 5),
                     .db("depth", "Rejection", 0...96, 48)])

    private let bank = FilterBank(16)
    private var rate = 48_000.0
    private var settings = descriptor.parameters.map(\.scalarDefault)

    init() {}

    private static func filter(_ i: Int, settings: [Double], rate: Double) -> Biquad {
        let hz = Double(i + 1) * (settings[0] < 0.5 ? 50 : 60)
        guard i < Int(settings[1].rounded()), hz < rate * 0.499, settings[3] > 0 else { return .identity }
        return Biquad.design(.notch, rate: rate, hz: hz, q: hz / settings[2]).mixed(dry: linearGain(-settings[3]))
    }

    private func update() {
        for i in 0..<16 { bank.set(i, Self.filter(i, settings: settings, rate: rate)) }
    }

    func prepare(sampleRate: Double, channelCount: Int, maxFrames: Int) {
        rate = sampleRate
        bank.prepare(channels: channelCount)
        update()
        reset()
    }

    func setParameter(_ id: String, value: Double) {
        let specs = Self.descriptor.parameters
        guard let i = specs.firstIndex(where: { $0.id == id }) else { return }
        settings[i] = specs[i].bounded(value)
        update()
    }

    func process(_ buffers: UnsafePointer<UnsafeMutablePointer<Float>>, frameCount: Int) {
        bank.process(buffers, frames: frameCount)
    }

    func reset() { bank.reset() }

}
