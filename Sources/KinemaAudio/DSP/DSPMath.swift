// Adapted from the BSuite Spectra DSP library.
import Foundation
/// Clears tiny feedback values before they enter the denormal range.
@inline(__always) func flushTiny<T: BinaryFloatingPoint>(_ value: T) -> T {
    abs(value) < T(1e-25) ? 0 : value
}
@inline(__always) func linearGain(_ db: Double) -> Double { exp(db * 0.11512925464970229) }
@inline(__always) func levelDB(_ amplitude: Double) -> Double { 8.685889638065037 * log(max(amplitude, 1e-15)) }
@inline(__always) func timeCoefficient(_ milliseconds: Double, _ rate: Double) -> Double {
    milliseconds <= 0 ? 0 : exp(-1000 / (milliseconds * rate))
}

func sinc(_ x: Double) -> Double { x == 0 ? 1 : sin(.pi * x) / (.pi * x) }

/// Modified Bessel I₀ evaluated by its convergent power series.
func besselI0(_ x: Double) -> Double {
    var sum = 1.0
    var term = 1.0
    let square = x * x / 4
    for k in 1...48 {
        term *= square / Double(k * k)
        sum += term
        if term < sum * 1e-17 { break }
    }
    return sum
}
