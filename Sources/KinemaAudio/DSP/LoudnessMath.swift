// Adapted from the BSuite Spectra DSP library.
import Foundation
struct KWeighting {
    let shelf: Biquad
    let rlb: Biquad

    // BS.1770-4 Annex 1: bilinear equivalents of the 48 kHz reference.
    init(rate: Double) {
        let k = tan(.pi * 1681.974450955533 / rate)
        let q = 0.7071752369554196
        let high = pow(10.0, 3.999843853973347 / 20)
        let middle = pow(high, 0.4996667741545416)
        shelf = .normalized(high + middle * k / q + k * k, 2 * (k * k - high),
                            high - middle * k / q + k * k, 1 + k / q + k * k,
                            2 * (k * k - 1), 1 - k / q + k * k)
        let r = tan(.pi * 38.13547087602444 / rate)
        let damping = r / 0.5003270373238773
        let a0 = 1 + damping + r * r
        rlb = Biquad(b0: 1, b1: -2, b2: 1, a1: 2 * (r * r - 1) / a0, a2: (1 - damping + r * r) / a0)
    }

    struct State {
        var shelf = BiquadMemory()
        var rlb = BiquadMemory()

        @inline(__always) mutating func square(_ x: Double, _ filter: KWeighting) -> Double {
            let weighted = rlb.tick(shelf.tick(x, filter.shelf), filter.rlb)
            return weighted * weighted
        }
    }
}

enum LoudnessMath {
    static let absoluteGate = pow(10.0, (-70 + 0.691) / 10)

    static func lufs(_ power: Double) -> Double { power > 0 ? -0.691 + 10 * log10(power) : -.infinity }

    /// Default 5.0 order is L R C Ls Rs. Default 5.1 order is L R C LFE Ls Rs.
    static func weights(_ channels: Int, custom: [Double]?) -> [Double] {
        if let custom, custom.count == channels { return custom.map { $0.isFinite ? max(0, $0) : 0 } }
        if channels == 5 { return [1, 1, 1, 1.41, 1.41] }
        if channels == 6 { return [1, 1, 1, 0, 1.41, 1.41] }
        return [Double](repeating: 1, count: channels)
    }

    static func mean(_ powers: [Double], above gate: Double) -> Double {
        var sum = 0.0, count = 0
        for p in powers where p >= gate { sum += p; count += 1 }
        return count > 0 ? sum / Double(count) : 0
    }

    static func integrated(_ powers: [Double]) -> Double {
        let threshold = max(absoluteGate, 0.1 * mean(powers, above: absoluteGate))
        return lufs(mean(powers, above: threshold))
    }
}
