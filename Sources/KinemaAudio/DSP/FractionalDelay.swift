// Adapted from the BSuite Spectra DSP library.
import Foundation

/// A prepared delay whose write head always points at the next free slot.
final class FractionalDelay {
    private let samples: FloatScratch
    private let mask: Int
    private var head = 0

    init(maxDelay: Int) {
        let capacity = 1 << (Int.bitWidth - (maxDelay + 3).leadingZeroBitCount)
        samples = FloatScratch(capacity)
        mask = capacity - 1
    }

    func read(_ delay: Float) -> Float {
        let whole = max(1, Int(delay))
        let fraction = max(0, delay - Float(whole))
        let a = samples[(head - whole) & mask]
        let b = samples[(head - whole - 1) & mask]
        return a + (b - a) * fraction
    }

    func push(_ value: Float) {
        samples[head] = flushTiny(value)
        head = (head + 1) & mask
    }

    func reset() { samples.clear(); head = 0 }
}

@inline(__always) func poleCoefficient(hertz: Double, sampleRate: Double) -> Float {
    Float(1 - exp(-2 * .pi * min(hertz, sampleRate * 0.49) / sampleRate))
}

@inline(__always) func percent(_ value: Double) -> Float {
    Float(bounded(value, 0...100) * 0.01)
}

@inline(__always) func sampleRateForDelay(_ rate: Double) -> Double {
    bounded(rate, 1...768_000)
}
