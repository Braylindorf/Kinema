// Adapted from the BSuite Spectra DSP library.
import KinemaCore
import Foundation

/// Compresses only a tunable sibilant band and can audition that band in isolation.
final class DeEsser: AudioEffect {
    static let descriptor = EffectDescriptor(
        id: "audio.deesser", name: "De-Esser", category: "Dynamics", kind: .audio,
        parameters: [.hz("frequency", "Frequency", 1000...18_000, 6800),
                     .hz("bandwidth", "Bandwidth", 200...9000, 3300),
                     .db("threshold", "Threshold", -80...0, -24),
                     .toggle(id: "listen", name: "Listen to Band")])

    private var settings = descriptor.parameters.map(\.scalarDefault)
    private var state: UnsafeMutablePointer<BiquadMemory>?
    private var band: UnsafeMutablePointer<Double>?
    private var channels = 0
    private var rate = 48_000.0
    private var filter = Biquad.identity
    private var curve = CompressionCurve()
    private var reduction = 0.0
    private var listen = false

    init() {}
    deinit { state?.deallocate(); band?.deallocate() }

    func prepare(sampleRate: Double, channelCount: Int, maxFrames: Int) {
        rate = sampleRate
        channels = channelCount
        state?.deallocate()
        band?.deallocate()
        state = .allocate(capacity: max(channels, 1))
        band = .allocate(capacity: max(channels, 1))
        update()
        reset()
    }

    private func update() {
        let hz = min(settings[0], rate * 0.42)
        filter = .design(.bandPass, rate: rate, hz: hz, q: max(0.2, hz / settings[1]))
        curve = CompressionCurve(threshold: settings[2], slope: 0.85, knee: 4,
                                 attack: timeCoefficient(0.6, rate), release: timeCoefficient(45, rate))
        listen = settings[3] >= 0.5
    }

    func setParameter(_ id: String, value: Double) {
        let specs = Self.descriptor.parameters
        guard let i = specs.firstIndex(where: { $0.id == id }) else { return }
        settings[i] = specs[i].bounded(value)
        update()
    }

    func reset() {
        state?.update(repeating: BiquadMemory(), count: channels)
        reduction = 0
    }

    func process(_ buffers: UnsafePointer<UnsafeMutablePointer<Float>>, frameCount: Int) {
        guard let state, let band, frameCount > 0 else { return }
        for i in 0..<frameCount {
            var peak = 0.0
            for c in 0..<channels {
                let x = state[c].tick(Double(buffers[c][i]), filter)
                peak = max(peak, abs(x))
                band[c] = x
            }
            reduction = curve.smooth(reduction, toward: curve.reduction(levelDB(peak)))
            let change = linearGain(-reduction) - 1
            for c in 0..<channels {
                buffers[c][i] = listen ? Float(band[c]) : buffers[c][i] + Float(change * band[c])
            }
        }
    }
}
