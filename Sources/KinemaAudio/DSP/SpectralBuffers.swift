// Adapted from the BSuite Spectra DSP library.
import Accelerate
import Foundation

/// Fixed-size storage shared by the offline transforms and prepared render state.
final class FloatScratch {
    let pointer: UnsafeMutablePointer<Float>
    let count: Int

    init(_ count: Int, repeating value: Float = 0) {
        self.count = count
        pointer = .allocate(capacity: count)
        pointer.initialize(repeating: value, count: count)
    }

    convenience init(_ values: [Float]) {
        self.init(values.count)
        values.withUnsafeBufferPointer { values in
            if let base = values.baseAddress { pointer.update(from: base, count: count) }
        }
    }

    deinit { pointer.deallocate() }

    func clear() { vDSP_vclr(pointer, 1, vDSP_Length(count)) }
    subscript(index: Int) -> Float {
        get { pointer[index] }
        set { pointer[index] = newValue }
    }
}

final class FrequencyFrame {
    let real: FloatScratch
    let imag: FloatScratch

    init(_ bins: Int) {
        real = FloatScratch(bins)
        imag = FloatScratch(bins)
    }

}

final class WindowedFFT {
    let fft: RealFFT
    let window: FloatScratch
    let reference: Float
    let time: FloatScratch

    init(size: Int) {
        fft = RealFFT(size: size)
        let samples = (0..<size).map { Float(0.5 - 0.5 * cos(2 * .pi * Double($0) / Double(size))) }
        self.window = FloatScratch(samples)
        reference = samples.reduce(0, +) / 2
        time = FloatScratch(size)
    }

    func analyze(_ input: UnsafePointer<Float>, into frame: FrequencyFrame) {
        vDSP_vmul(input, 1, window.pointer, 1, time.pointer, 1, vDSP_Length(fft.size))
        fft.forward(time.pointer, real: frame.real.pointer, imag: frame.imag.pointer)
    }

    func synthesize(_ frame: FrequencyFrame) {
        fft.inverse(real: frame.real.pointer, imag: frame.imag.pointer, output: time.pointer)
        vDSP_vmul(time.pointer, 1, window.pointer, 1, time.pointer, 1, vDSP_Length(fft.size))
    }
}

@inline(__always) func bounded(_ value: Double, _ range: ClosedRange<Double>) -> Double {
    value.isNaN ? range.lowerBound : min(max(value, range.lowerBound), range.upperBound)
}
