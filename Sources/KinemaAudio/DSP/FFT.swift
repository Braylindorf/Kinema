// Adapted from the BSuite Spectra DSP library.
import Accelerate
import Foundation

/// A real FFT of a fixed power-of-two size (vDSP). `forward` gives the true DFT (no extra scaling) for
/// bins 0…size/2; `inverse` undoes it exactly. One instance per thread: it owns scratch memory.
final class RealFFT {
    let size: Int
    /// `size / 2 + 1`: DC through Nyquist.
    let binCount: Int

    private let log2Size: vDSP_Length
    private let setup: FFTSetup
    private let packedReal: UnsafeMutablePointer<Float>
    private let packedImag: UnsafeMutablePointer<Float>

    /// - Parameter size: a power of two, at least 16.
    init(size: Int) {
        precondition(size >= 16 && size & (size - 1) == 0, "FFT size must be a power of two ≥ 16")
        self.size = size
        binCount = size / 2 + 1
        log2Size = vDSP_Length(size.trailingZeroBitCount)
        setup = vDSP_create_fftsetup(log2Size, FFTRadix(kFFTRadix2))!
        packedReal = .allocate(capacity: size / 2)
        packedImag = .allocate(capacity: size / 2)
    }

    deinit {
        vDSP_destroy_fftsetup(setup)
        packedReal.deallocate()
        packedImag.deallocate()
    }

    /// Time → frequency. `input` holds `size` samples; `real` and `imag` each receive `binCount` values.
    func forward(_ input: UnsafePointer<Float>, real: UnsafeMutablePointer<Float>, imag: UnsafeMutablePointer<Float>) {
        var split = DSPSplitComplex(realp: packedReal, imagp: packedImag)
        input.withMemoryRebound(to: DSPComplex.self, capacity: size / 2) {
            vDSP_ctoz($0, 2, &split, 1, vDSP_Length(size / 2))
        }
        vDSP_fft_zrip(setup, &split, 1, log2Size, FFTDirection(FFT_FORWARD))
        // vDSP's packed real FFT returns twice the DFT, with Nyquist's real part stored in imag[0].
        var half: Float = 0.5
        vDSP_vsmul(packedReal, 1, &half, real, 1, vDSP_Length(size / 2))
        vDSP_vsmul(packedImag, 1, &half, imag, 1, vDSP_Length(size / 2))
        real[size / 2] = imag[0]
        imag[0] = 0
        imag[size / 2] = 0
    }

    /// Frequency → time. `real` and `imag` hold `binCount` values; `output` receives `size` samples.
    func inverse(real: UnsafePointer<Float>, imag: UnsafePointer<Float>, output: UnsafeMutablePointer<Float>) {
        packedReal.update(from: real, count: size / 2)
        packedImag.update(from: imag, count: size / 2)
        packedImag[0] = real[size / 2]
        var split = DSPSplitComplex(realp: packedReal, imagp: packedImag)
        vDSP_fft_zrip(setup, &split, 1, log2Size, FFTDirection(FFT_INVERSE))
        output.withMemoryRebound(to: DSPComplex.self, capacity: size / 2) {
            vDSP_ztoc(&split, 1, $0, 2, vDSP_Length(size / 2))
        }
        var scale = 1 / Float(size)
        vDSP_vsmul(output, 1, &scale, output, 1, vDSP_Length(size))
    }
}
