import Accelerate
import KinemaCore

protocol FilterMode { static var high: Bool { get } }
enum HighCutoff: FilterMode { static let high = true }
enum LowCutoff: FilterMode { static let high = false }
typealias HighPass = CutFilter<HighCutoff>
typealias LowPass = CutFilter<LowCutoff>

final class CutFilter<Mode: FilterMode>: AudioEffect {
    static var descriptor: EffectDescriptor {
        EffectDescriptor(id: Mode.high ? "audio.highpass" : "audio.lowpass", name: Mode.high ? "High-Pass" : "Low-Pass",
                         category: "EQ", kind: .audio, parameters: [.hz("frequency", "Cutoff", 10...24_000, Mode.high ? 80 : 8000)])
    }
    private let bank = FilterBank(1)
    private var rate = 48_000.0
    func prepare(sampleRate: Double, channelCount: Int, maxFrames: Int) {
        rate = sampleRate
        bank.prepare(channels: channelCount)
    }
    func setParameter(_ id: String, value: Double) {
        bank.set(0, .design(Mode.high ? .highPass : .lowPass, rate: rate, hz: value, q: sqrt(0.5)))
    }
    func process(_ buffers: UnsafePointer<UnsafeMutablePointer<Float>>, frameCount: Int) { bank.process(buffers, frames: frameCount) }
    func reset() { bank.reset() }
}

final class GainEffect: AudioEffect {
    static let descriptor = EffectDescriptor(id: "audio.gain", name: "Gain", category: "Levels", kind: .audio,
                                             parameters: [.db("gain", "Gain", -120...36, 0)])
    var gain: Float = 1
    var channels = 0
    func prepare(sampleRate: Double, channelCount: Int, maxFrames: Int) { channels = channelCount }
    func setParameter(_ id: String, value: Double) { gain = Float(Decibels.toLinear(value)) }
    func process(_ buffers: UnsafePointer<UnsafeMutablePointer<Float>>, frameCount: Int) {
        var scale = gain
        for c in 0..<channels { vDSP_vsmul(buffers[c], 1, &scale, buffers[c], 1, vDSP_Length(frameCount)) }
    }
    func reset() {}
}

final class ChannelTools: AudioEffect {
    static let descriptor = EffectDescriptor(id: "audio.channels", name: "Channel Tools", category: "Stereo", kind: .audio,
        parameters: [.choice(id: "mode", name: "Routing", options: ["Swap", "Mono", "Fill from Left", "Fill from Right"])])
    var mode = 0
    var channels = 0
    func prepare(sampleRate: Double, channelCount: Int, maxFrames: Int) { channels = channelCount }
    func setParameter(_ id: String, value: Double) { mode = Int(value) }
    func process(_ buffers: UnsafePointer<UnsafeMutablePointer<Float>>, frameCount: Int) {
        guard channels >= 2 else { return }
        for i in 0..<frameCount {
            let l = buffers[0][i], r = buffers[1][i]
            switch mode {
            case 0: buffers[0][i] = r; buffers[1][i] = l
            case 1: let m = (l + r) * 0.5; buffers[0][i] = m; buffers[1][i] = m
            case 2: buffers[1][i] = l
            default: buffers[0][i] = r
            }
        }
    }
    func reset() {}
}

final class WidthEffect: AudioEffect {
    static let descriptor = EffectDescriptor(id: "audio.width", name: "Stereo Width", category: "Stereo", kind: .audio,
        parameters: [.init(id: "width", name: "Width", unit: "%", range: 0...200, defaultValue: 100)])
    var width: Float = 1
    var channels = 0
    func prepare(sampleRate: Double, channelCount: Int, maxFrames: Int) { channels = channelCount }
    func setParameter(_ id: String, value: Double) { width = Float(value / 100) }
    func process(_ buffers: UnsafePointer<UnsafeMutablePointer<Float>>, frameCount: Int) {
        guard channels >= 2 else { return }
        for i in 0..<frameCount {
            let mid = (buffers[0][i] + buffers[1][i]) * 0.5
            let side = (buffers[0][i] - buffers[1][i]) * (width * 0.5)
            buffers[0][i] = mid + side
            buffers[1][i] = mid - side
        }
    }
    func reset() {}
}

final class SpectralGate: AudioEffect {
    static let descriptor = EffectDescriptor(id: "audio.noisereduction", name: "Spectral Noise Gate", category: "Restoration",
        kind: .audio, parameters: [.db("threshold", "Bin Threshold", -100...0, -50), .db("reduction", "Reduction", 0...60, 18)])
    private var stft: StreamingSTFT?
    private var threshold: Float = 0
    private var floorGain: Float = 0
    let latencyFrames = 512
    func prepare(sampleRate: Double, channelCount: Int, maxFrames: Int) {
        stft = StreamingSTFT(size: latencyFrames, hop: latencyFrames / 4, channels: channelCount)
    }
    func setParameter(_ id: String, value: Double) {
        if id == "threshold" { threshold = Float(linearGain(value)) * (stft?.transform.reference ?? 1) }
        else { floorGain = Float(linearGain(-value)) }
    }
    func reset() { stft?.reset() }
    func process(_ buffers: UnsafePointer<UnsafeMutablePointer<Float>>, frameCount: Int) {
        stft?.process(buffers, count: frameCount) { spectra in
            for frame in spectra {
                for i in 0..<frame.real.count {
                    let magnitude = hypotf(frame.real[i], frame.imag[i])
                    let open = min(1, magnitude / max(1e-12, threshold))
                    let gain = floorGain + (1 - floorGain) * open * open
                    frame.real[i] *= gain
                    frame.imag[i] *= gain
                }
            }
        }
    }
}
