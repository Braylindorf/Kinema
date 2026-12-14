// Adapted from the BSuite Spectra DSP library.
import KinemaCore
import Foundation

private struct CrossoverMemory {
    var lowA = BiquadMemory(), lowB = BiquadMemory()
    var highA = BiquadMemory(), highB = BiquadMemory()

    @inline(__always) mutating func split(_ x: Double, _ filter: Crossover) -> (Double, Double) {
        (lowB.tick(lowA.tick(x, filter.low), filter.low),
         highB.tick(highA.tick(x, filter.high), filter.high))
    }
}

private struct Crossover {
    var low = Biquad.identity, high = Biquad.identity, allPass = Biquad.identity

    init() {}
    init(_ hz: Double, rate: Double) {
        let q = 1 / sqrt(2.0)
        low = .design(.lowPass, rate: rate, hz: hz, q: q)
        high = .design(.highPass, rate: rate, hz: hz, q: q)
        allPass = .design(.allPass, rate: rate, hz: hz, q: q)
    }
}

/// A four-band linked compressor with fourth-order Linkwitz–Riley crossovers.
final class MultibandCompressor: AudioEffect {
    private static let parameters: [ParameterSpec] = {
        var specs: [ParameterSpec] = [.hz("lowCrossover", "Low Crossover", 35...16_000, 140),
                                      .hz("midCrossover", "Middle Crossover", 60...18_000, 1200),
                                      .hz("highCrossover", "High Crossover", 120...24_000, 5000),
                                      .toggle(id: "limiter", name: "Output Limiter")]
        for (i, group) in ["Low", "Low Mid", "High Mid", "High"].enumerated() {
            let prefix = "band\(i + 1)."
            specs += [.db(prefix + "threshold", "Threshold", -80...0, -18, group: group),
                      .init(id: prefix + "ratio", name: "Ratio", unit: ":1", range: 1...30, defaultValue: 2,
                            group: group),
                      .ms(prefix + "attack", "Attack", 0...200, 15, group: group),
                      .ms(prefix + "release", "Release", 1...3000, 130, group: group),
                      .db(prefix + "gain", "Gain", -24...24, 0, group: group),
                      .toggle(id: prefix + "solo", name: "Solo", group: group),
                      .toggle(id: prefix + "bypass", name: "Bypass Compression", group: group)]
        }
        return specs
    }()
    static let descriptor = EffectDescriptor(
        id: "audio.multiband", name: "Multiband Compressor", category: "Dynamics", kind: .audio,
        parameters: parameters)

    private struct Channel {
        var lower = CrossoverMemory(), middle = CrossoverMemory(), upper = CrossoverMemory()
        var lowerCompensation = BiquadMemory(), upperCompensation = BiquadMemory()
        var band1 = 0.0, band2 = 0.0, band3 = 0.0, band4 = 0.0
    }

    private struct Band {
        var curve = CompressionCurve()
        var gain = 1.0
        var reduction = 0.0
        var bypass = false

        mutating func scale(_ peak: Double) -> Double {
            reduction = curve.smooth(reduction, toward: bypass ? 0 : curve.reduction(levelDB(peak)))
            return gain * (bypass ? 1 : linearGain(-reduction))
        }
    }

    private let limiter = HardLimiter()
    private var enabled = false
    private var settings = parameters.map(\.scalarDefault)
    private var state: UnsafeMutablePointer<Channel>?
    private var channelCount = 0
    private var rate = 48_000.0
    private var lower = Crossover(), middle = Crossover(), upper = Crossover()
    private var b1 = Band(), b2 = Band(), b3 = Band(), b4 = Band()
    var latencyFrames: Int { enabled ? limiter.latencyFrames : 0 }

    init() {}
    deinit { state?.deallocate() }

    func prepare(sampleRate: Double, channelCount: Int, maxFrames: Int) {
        rate = sampleRate
        self.channelCount = channelCount
        state?.deallocate()
        state = .allocate(capacity: max(1, channelCount))
        limiter.prepare(sampleRate: sampleRate, channelCount: channelCount, maxFrames: maxFrames)
        update()
        reset()
    }

    private func update() {
        let high = min(settings[2], rate * 0.46)
        let mid = min(settings[1], high * 0.9)
        let low = min(settings[0], mid * 0.9)
        lower = Crossover(low, rate: rate)
        middle = Crossover(mid, rate: rate)
        upper = Crossover(high, rate: rate)
        let solo = settings[9] >= 0.5 || settings[16] >= 0.5 || settings[23] >= 0.5 || settings[30] >= 0.5
        func band(_ i: Int, current: Band) -> Band {
            let p = 4 + i * 7
            let curve = CompressionCurve(threshold: settings[p], slope: 1 - 1 / settings[p + 1], knee: 6,
                                         attack: timeCoefficient(settings[p + 2], rate),
                                         release: timeCoefficient(settings[p + 3], rate))
            return Band(curve: curve, gain: solo && settings[p + 5] < 0.5 ? 0 : linearGain(settings[p + 4]),
                        reduction: current.reduction, bypass: settings[p + 6] >= 0.5)
        }
        b1 = band(0, current: b1)
        b2 = band(1, current: b2)
        b3 = band(2, current: b3)
        b4 = band(3, current: b4)
        let limit = settings[3] >= 0.5
        if enabled != limit { limiter.reset(); enabled = limit }
    }

    func setParameter(_ id: String, value: Double) {
        guard let i = Self.parameters.firstIndex(where: { $0.id == id }) else { return }
        settings[i] = Self.parameters[i].bounded(value)
        update()
    }

    func reset() {
        state?.update(repeating: Channel(), count: channelCount)
        b1.reduction = 0; b2.reduction = 0; b3.reduction = 0; b4.reduction = 0
        limiter.reset()
    }

    func process(_ buffers: UnsafePointer<UnsafeMutablePointer<Float>>, frameCount: Int) {
        guard let state, frameCount > 0 else { return }
        for i in 0..<frameCount {
            var p1 = 0.0, p2 = 0.0, p3 = 0.0, p4 = 0.0
            for c in 0..<channelCount {
                var channel = state[c]
                let (low, high) = channel.middle.split(Double(buffers[c][i]), middle)
                (channel.band1, channel.band2) = channel.lower.split(low, lower)
                (channel.band3, channel.band4) = channel.upper.split(high, upper)
                p1 = max(p1, abs(channel.band1)); p2 = max(p2, abs(channel.band2))
                p3 = max(p3, abs(channel.band3)); p4 = max(p4, abs(channel.band4))
                state[c] = channel
            }
            let g1 = b1.scale(p1), g2 = b2.scale(p2), g3 = b3.scale(p3), g4 = b4.scale(p4)
            for c in 0..<channelCount {
                // Each pair gets the other split's phase so both paths sum flat.
                let low = state[c].band1 * g1 + state[c].band2 * g2
                let high = state[c].band3 * g3 + state[c].band4 * g4
                let a = state[c].lowerCompensation.tick(low, upper.allPass)
                let b = state[c].upperCompensation.tick(high, lower.allPass)
                buffers[c][i] = Float(a + b)
            }
        }
        if enabled { limiter.process(buffers, frameCount: frameCount) }
    }
}
