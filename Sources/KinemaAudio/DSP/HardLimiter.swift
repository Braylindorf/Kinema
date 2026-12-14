// Adapted from the BSuite Spectra DSP library.
import KinemaCore
import Foundation

/// Linked lookahead limiter with a four-times oversampled detector and a dBTP ceiling.
final class HardLimiter: AudioEffect {
    static let descriptor = EffectDescriptor(
        id: "audio.limiter", name: "Hard Limiter", category: "Dynamics", kind: .audio,
        parameters: [.db("ceiling", "True-Peak Ceiling", -30...0, -1),
                     .ms("lookahead", "Lookahead", 1...20, 5),
                     .ms("release", "Release", 5...2000, 80),
                     .db("inputBoost", "Input Boost", -24...36, 0)])

    private struct Peak {
        var frame: Int = 0
        var value: Double = 0
    }

    private let delay = PlanarDelay()
    private var probes: [TruePeakProbe] = []
    private var queue: UnsafeMutablePointer<Peak>?
    private var attackHistory: UnsafeMutablePointer<Double>?
    private var capacity = 1, head = 0, length = 0, position = 0
    private var gain = 1.0, attackSum = 0.0
    private var attackIndex = 0
    private var rate = 48_000.0
    private var settings = descriptor.parameters.map(\.scalarDefault)
    private var lookahead = 240
    private var release = 0.0
    private var ceiling = 1.0
    private var boost: Float = 1
    private var attackFrames: Int { max(2 * TruePeakKernel.radius, lookahead) }
    var latencyFrames: Int { attackFrames + 2 * TruePeakKernel.radius }

    init() {}
    deinit { queue?.deallocate(); attackHistory?.deallocate() }

    func prepare(sampleRate: Double, channelCount: Int, maxFrames: Int) {
        rate = sampleRate
        probes = (0..<channelCount).map { _ in TruePeakProbe() }
        let maximumAttack = max(2 * TruePeakKernel.radius, Int(ceil(0.02 * rate)))
        capacity = maximumAttack + 2 * TruePeakKernel.radius + 2
        queue?.deallocate()
        queue = .allocate(capacity: capacity)
        attackHistory?.deallocate()
        attackHistory = .allocate(capacity: maximumAttack)
        delay.prepare(channels: channelCount, maximumDelay: capacity - 1)
        update()
        reset()
    }

    private func update() {
        // The 4× reconstruction and gain modulation each have a small error margin.
        ceiling = linearGain(settings[0] - 0.2)
        lookahead = Int((rate * settings[1] / 1000).rounded())
        release = timeCoefficient(settings[2], rate)
        boost = Float(linearGain(settings[3]))
    }

    func setParameter(_ id: String, value: Double) {
        let specs = Self.descriptor.parameters
        guard let i = specs.firstIndex(where: { $0.id == id }) else { return }
        let previous = lookahead
        settings[i] = specs[i].bounded(value)
        update()
        if previous != lookahead { reset() }
    }

    func reset() {
        delay.reset()
        for probe in probes { probe.reset() }
        position = 0
        length = 0
        head = 0
        gain = 1
        attackIndex = 0
        attackSum = Double(attackFrames)
        attackHistory?.update(repeating: 1, count: attackFrames)
    }

    func process(_ buffers: UnsafePointer<UnsafeMutablePointer<Float>>, frameCount: Int) {
        guard let queue, let attackHistory, frameCount > 0 else { return }
        let latency = latencyFrames
        let attackFrames = attackFrames
        let inverseLength = 1 / Double(attackFrames)
        for i in 0..<frameCount {
            var peak = 0.0
            for channel in probes.indices {
                let boosted = buffers[channel][i] * boost
                peak = max(peak, probes[channel].push(Double(boosted)))
                buffers[channel][i] = delay.tick(boosted, channel: channel, delay: latency)
            }
            delay.advance()
            let first = position - latency
            while length > 0 && queue[head].frame < first {
                head = (head + 1) % capacity
                length -= 1
            }
            while length > 0 && queue[(head + length - 1) % capacity].value <= peak { length -= 1 }
            queue[(head + length) % capacity] = Peak(frame: position, value: peak)
            length += 1
            let target = min(1, ceiling / max(1e-25, queue[head].value))
            gain = min(target, 1 + release * (gain - 1))
            // The peak stays in every window contributing to this average while
            // its interpolation neighborhood is being emitted. This replaces
            // abrupt gain steps with a lookahead attack before the peak arrives.
            attackSum += gain - attackHistory[attackIndex]
            attackHistory[attackIndex] = gain
            attackIndex += 1
            if attackIndex == attackFrames { attackIndex = 0 }
            let currentGain = max(0, min(1, attackSum * inverseLength))
            let scale = Float(currentGain)
            for channel in probes.indices { buffers[channel][i] *= scale }
            position += 1
        }
    }
}
