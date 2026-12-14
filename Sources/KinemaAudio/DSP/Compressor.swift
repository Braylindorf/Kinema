// Adapted from the BSuite Spectra DSP library.
import KinemaCore
import Foundation

struct CompressionCurve {
    var threshold: Double = -18
    var slope: Double = 0.75
    var knee: Double = 6
    var attack: Double = 0
    var release: Double = 0

    @inline(__always) func reduction(_ level: Double) -> Double {
        let over = level - threshold
        let halfKnee = knee * 0.5
        if over <= -halfKnee { return 0 }
        if over >= halfKnee { return slope * over }
        let offset = over + halfKnee
        return slope * offset * offset / (2 * knee)
    }

    @inline(__always) func smooth(_ old: Double, toward target: Double) -> Double {
        let coefficient = target > old ? attack : release
        return flushTiny(target + coefficient * (old - target))
    }
}

final class PlanarDelay {
    private var storage: UnsafeMutablePointer<Float>?
    private var channels = 0
    private var capacity = 1
    private var position = 0

    deinit { storage?.deallocate() }

    func prepare(channels: Int, maximumDelay: Int) {
        storage?.deallocate()
        self.channels = channels
        capacity = maximumDelay + 1
        storage = .allocate(capacity: max(1, channels * capacity))
        reset()
    }

    func reset() {
        storage?.update(repeating: 0, count: channels * capacity)
        position = 0
    }

    @inline(__always) func tick(_ sample: Float, channel: Int, delay: Int) -> Float {
        guard let storage, delay > 0 else { return sample }
        let plane = storage + channel * capacity
        plane[position] = sample
        let read = position - delay
        return plane[read < 0 ? read + capacity : read]
    }

    @inline(__always) func advance() {
        position += 1
        if position == capacity { position = 0 }
    }
}

/// Feed-forward compressor with a quadratic soft knee and an optional high-pass detector.
final class Compressor: AudioEffect {
    static let descriptor = EffectDescriptor(
        id: "audio.compressor", name: "Compressor", category: "Dynamics", kind: .audio,
        parameters: [.db("threshold", "Threshold", -80...0, -18),
                     .init(id: "ratio", name: "Ratio", unit: ":1", range: 1...40, defaultValue: 4),
                     .db("knee", "Knee", 0...30, 6),
                     .ms("attack", "Attack", 0...250, 10),
                     .ms("release", "Release", 1...3000, 120),
                     .db("makeup", "Makeup", -24...36, 0),
                     .toggle(id: "autoMakeup", name: "Auto Makeup"),
                     .choice(id: "detection", name: "Detector", options: ["Peak", "RMS"]),
                     .ms("lookahead", "Lookahead", 0...20, 0),
                     .hz("sidechainHighPass", "Detector High-Pass", 0...1000, 0),
                     .init(id: "link", name: "Stereo Link", unit: "%", range: 0...100, defaultValue: 100)])

    private struct Channel {
        var detector = BiquadMemory()
        var power: Double = 0
        var amplitude: Double = 0
        var reduction: Double = 0
    }

    private let delay = PlanarDelay()
    private var state: UnsafeMutablePointer<Channel>?
    private var settings = descriptor.parameters.map(\.scalarDefault)
    private var rate = 48_000.0
    private var channels = 0
    private var curve = CompressionCurve()
    private var cutoff = Biquad.identity
    private var makeup = 1.0
    private var powerCoefficient = 0.0
    private var detectorFloor = 0.0
    private var rms = false
    private var link = 1.0
    private var lookahead = 0
    var latencyFrames: Int { lookahead }

    init() {}
    deinit { state?.deallocate() }

    func prepare(sampleRate: Double, channelCount: Int, maxFrames: Int) {
        rate = sampleRate
        channels = channelCount
        state?.deallocate()
        state = .allocate(capacity: max(1, channels))
        delay.prepare(channels: channels, maximumDelay: Int(ceil(rate * 0.02)))
        powerCoefficient = timeCoefficient(10, rate)
        update()
        reset()
    }

    private func update() {
        curve = CompressionCurve(threshold: settings[0], slope: 1 - 1 / settings[1], knee: settings[2],
                                 attack: timeCoefficient(settings[3], rate), release: timeCoefficient(settings[4], rate))
        detectorFloor = linearGain(curve.threshold - curve.knee / 2)
        makeup = linearGain(settings[5] + (settings[6] >= 0.5 ? -curve.threshold * curve.slope / 2 : 0))
        rms = settings[7] >= 0.5
        lookahead = Int((settings[8] * rate / 1000).rounded())
        let hz = settings[9]
        cutoff = hz > 0 ? .design(.highPass, rate: rate, hz: hz, q: 0.7071067812) : .identity
        link = settings[10] / 100
    }

    func setParameter(_ id: String, value: Double) {
        let specs = Self.descriptor.parameters
        guard let i = specs.firstIndex(where: { $0.id == id }) else { return }
        let previousLookahead = lookahead
        settings[i] = specs[i].bounded(value)
        update()
        if lookahead != previousLookahead { delay.reset() }
    }

    func reset() {
        state?.update(repeating: Channel(), count: channels)
        delay.reset()
    }

    func process(_ buffers: UnsafePointer<UnsafeMutablePointer<Float>>, frameCount: Int) {
        guard let state, frameCount > 0 else { return }
        let curve = curve, cutoff = cutoff, link = link, rms = rms, makeup = makeup
        let powerCoefficient = powerCoefficient, detectorFloor = detectorFloor, lookahead = lookahead
        let filter = cutoff != .identity
        if !filter && !rms && lookahead == 0 && (channels == 1 || (channels == 2 && link == 1)) {
            var reduction = state[0].reduction
            let left = buffers[0], right = channels == 2 ? buffers[1] : nil
            for i in 0..<frameCount {
                let a = left[i], b = right?[i] ?? 0
                let amplitude = Double(max(abs(a), abs(b)))
                let target = amplitude > detectorFloor ? curve.reduction(levelDB(amplitude)) : 0
                reduction = curve.smooth(reduction, toward: target)
                let gain = Float((reduction == 0 ? 1 : linearGain(-reduction)) * makeup)
                left[i] = a * gain
                right?[i] = b * gain
            }
            state[0].reduction = reduction
            if channels == 2 { state[1].reduction = reduction }
        } else {
            for i in 0..<frameCount {
                var peak = 0.0
                for channel in 0..<channels {
                    var c = state[channel]
                    let sample = Double(buffers[channel][i])
                    let detected = filter ? c.detector.tick(sample, cutoff) : sample
                    c.power = flushTiny(detected * detected + powerCoefficient * (c.power - detected * detected))
                    c.amplitude = rms ? sqrt(max(0, c.power)) : abs(detected)
                    peak = max(peak, c.amplitude)
                    state[channel] = c
                }
                for channel in 0..<channels {
                    var c = state[channel]
                    let amplitude = c.amplitude + link * (peak - c.amplitude)
                    let target = amplitude > detectorFloor ? curve.reduction(levelDB(amplitude)) : 0
                    c.reduction = curve.smooth(c.reduction, toward: target)
                    let sample = delay.tick(buffers[channel][i], channel: channel, delay: lookahead)
                    buffers[channel][i] = Float(Double(sample) * linearGain(-c.reduction) * makeup)
                    state[channel] = c
                }
                if lookahead > 0 { delay.advance() }
            }
        }
    }
}
