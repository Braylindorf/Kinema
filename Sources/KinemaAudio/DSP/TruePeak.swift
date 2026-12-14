// Adapted from the BSuite Spectra DSP library.
import Accelerate
import Foundation

struct TruePeakKernel {
    // 4× reconstruction as in BS.1770 Annex 2, from a Kaiser-windowed sinc.
    static let radius = 24
    static let taps = 2 * radius + 1
    static let phases = SincPhases(radius: radius, phases: 4, cutoff: 0.5, beta: 7.5)
}

/// Four-times oversampled peak detector. The reconstruction arrives `latencyFrames` after
/// the corresponding input. Include the sample peak and drain with zeros for a finite signal.
final class TruePeakProbe {
    let latencyFrames = TruePeakKernel.radius
    private let taps = TruePeakKernel.taps
    private let data: UnsafeMutablePointer<Double>
    private var index = 0

    init() {
        _ = TruePeakKernel.phases
        data = .allocate(capacity: taps * 2)
        data.initialize(repeating: 0, count: taps * 2)
    }

    deinit { data.deallocate() }

    func reset() { data.update(repeating: 0, count: taps * 2); index = 0 }

    @inline(__always) func push(_ sample: Double) -> Double {
        data[index] = sample
        data[index + taps] = sample
        index += 1
        if index == taps { index = 0 }
        let buffer = data + index
        return TruePeakKernel.phases.coefficients.withUnsafeBufferPointer { coefficients in
            var peak = abs(buffer[latencyFrames])
            guard let table = coefficients.baseAddress else { return peak }
            for phase in 1...3 {
                var interpolated = 0.0
                vDSP_dotprD(buffer, 1, table + phase * taps, 1, &interpolated, vDSP_Length(taps))
                peak = max(peak, abs(interpolated))
            }
            return peak
        }
    }
}
