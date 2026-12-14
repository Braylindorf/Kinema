// Adapted from the BSuite Spectra DSP library.
import Accelerate

/// Causal weighted overlap-add, with an exact fixed delay of one window.
final class StreamingSTFT {
    let transform: WindowedFFT
    let spectra: [FrequencyFrame]
    let hop: Int
    let size: Int
    private let input: [FloatScratch]
    private let output: [FloatScratch]
    private let normalization: FloatScratch
    private var position = 0
    private var untilTransform: Int

    init(size: Int, hop: Int, channels: Int) {
        precondition(size.isMultiple(of: hop))
        self.size = size
        self.hop = hop
        untilTransform = hop
        transform = WindowedFFT(size: size)
        input = (0..<channels).map { _ in FloatScratch(size * 2) }
        output = (0..<channels).map { _ in FloatScratch(size) }
        spectra = (0..<channels).map { _ in FrequencyFrame(size / 2 + 1) }
        normalization = FloatScratch(size)
        for offset in 0..<hop {
            var sum: Float = 0
            for index in stride(from: offset, to: size, by: hop) {
                let w = transform.window[index]
                sum += w * w
            }
            for index in stride(from: offset, to: size, by: hop) { normalization[index] = 1 / sum }
        }
    }

    func reset() {
        for data in input { data.clear() }
        for data in output { data.clear() }
        position = 0
        untilTransform = hop
    }

    func process(_ buffers: UnsafePointer<UnsafeMutablePointer<Float>>, count: Int,
                 modify: ([FrequencyFrame]) -> Void) {
        for sample in 0..<count {
            for channel in input.indices {
                let value = buffers[channel][sample]
                let history = input[channel]
                let pending = output[channel]
                history[position] = value
                history[position + size] = value
                buffers[channel][sample] = flushTiny(pending[position] * normalization[position])
                pending[position] = 0
            }
            position = (position + 1) & (size - 1)
            untilTransform -= 1
            if untilTransform == 0 {
                for channel in input.indices {
                    transform.analyze(input[channel].pointer + position, into: spectra[channel])
                }
                modify(spectra)
                for channel in output.indices {
                    transform.synthesize(spectra[channel])
                    let count = size - position
                    let first = output[channel].pointer + position
                    let second = output[channel].pointer
                    let samples = transform.time.pointer
                    vDSP_vadd(first, 1, samples, 1, first, 1, vDSP_Length(count))
                    if position > 0 { vDSP_vadd(second, 1, samples + count, 1, second, 1, vDSP_Length(position)) }
                }
                untilTransform = hop
            }
        }
    }
}
