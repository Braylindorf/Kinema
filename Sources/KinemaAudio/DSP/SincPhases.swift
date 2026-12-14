// Adapted from the BSuite Spectra DSP library.
import Foundation
struct SincPhases: Sendable {
    let taps: Int
    let coefficients: [Double]

    /// Kaiser-windowed fractional delays. Cutoff is in cycles per input sample.
    init(radius: Int, phases: Int, cutoff: Double, beta: Double) {
        taps = 2 * radius + 1
        let denominator = besselI0(beta)
        var table = [Double](repeating: 0, count: taps * (phases + 1))
        for p in 0...phases {
            let offset = p * taps
            let fraction = Double(p) / Double(phases)
            var sum = 0.0
            for i in 0..<taps {
                let d = Double(i - radius) - fraction
                let t = d / Double(radius)
                guard abs(t) <= 1 else { continue }
                let window = besselI0(beta * sqrt(max(0, 1 - t * t))) / denominator
                let coefficient = 2 * cutoff * sinc(2 * cutoff * d) * window
                table[offset + i] = coefficient
                sum += coefficient
            }
            for i in 0..<taps { table[offset + i] /= sum }
        }
        coefficients = table
    }
}
