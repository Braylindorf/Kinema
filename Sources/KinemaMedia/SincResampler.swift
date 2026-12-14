import Accelerate
import Foundation
import KinemaCore

/// Blackman-windowed sinc interpolation (A. V. Oppenheim & R. W. Schafer, Discrete-Time Signal Processing,
/// window method of FIR design). Shrink the passband and extend the kernel for downsampling.
struct SincResampler {
    private let inputRate: Int
    private let outputRate: Int
    private let taps: Int
    private let phases: Int
    private let weights: [Float]

    init(input: Double, output: Double) {
        inputRate = Int(input.rounded())
        outputRate = Int(output.rounded())
        let cutoff = min(1, output / input) * 0.96
        taps = 2 * min(512, Int(ceil(32 / cutoff)))
        // Small rational ratios, including 160/147, get an exact phase for every output position.
        var a = inputRate, b = outputRate
        while b > 0 { (a, b) = (b, a % b) }
        phases = min(1024, outputRate / a)
        var table = [Float](repeating: 0, count: taps * phases)
        for phase in 0..<phases {
            var sum = 0.0
            for tap in 0..<taps {
                let x = Double(tap - taps / 2 + 1) - Double(phase) / Double(phases)
                let angle = .pi * x / Double(taps / 2)
                let window = 0.42 + 0.5 * cos(angle) + 0.08 * cos(2 * angle)
                let coefficient = (x == 0 ? cutoff : sin(.pi * cutoff * x) / (.pi * x)) * window
                table[phase * taps + tap] = Float(coefficient)
                sum += coefficient
            }
            for tap in 0..<taps { table[phase * taps + tap] /= Float(sum) }
        }
        weights = table
    }

    func process(input: UnsafePointer<Float>, inputCount: Int, output: UnsafeMutablePointer<Float>, count: Int,
                 context: WorkContext) throws {
        try weights.withUnsafeBufferPointer { coefficients in
            let table = coefficients.baseAddress!
            var integer = 0, remainder = 0
            for i in 0..<count {
                if i % 8192 == 0 { try context.checkCancelled() }
                let first = integer - taps / 2 + 1
                let phase = remainder * phases / outputRate
                let lo = max(0, -first), hi = min(taps, inputCount - first)
                if hi > lo {
                    vDSP_dotpr(input + (first + lo), 1, table + phase * taps + lo, 1, output + i, vDSP_Length(hi - lo))
                }
                remainder += inputRate
                integer += remainder / outputRate
                remainder %= outputRate
            }
        }
    }
}
