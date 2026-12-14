import Accelerate
import Foundation
import Synchronization

/// Linear post-fader amplitudes. RMS is the most recent render block, true peak holds until read.
public struct AudioChannelLevel: Sendable {
    public let rms: Float
    public let truePeak: Float
}

/// BS.1770 K-weighted output in LUFS. An incomplete measurement window reads as negative infinity.
public struct MasterLoudnessLevels: Sendable {
    public let momentary: Double
    public let shortTerm: Double
}

/// A handle to one revision of a track meter. Keep it while the program is active.
public final class AudioTrackMeter: @unchecked Sendable {
    // Only MixGraph writes the channel histories. Consumers access the published atomics.
    let levels: [ChannelMeter]
    init(channels: Int) { levels = (0..<channels).map { _ in ChannelMeter() } }

    /// Reads the per-channel RMS and resets each held true peak without taking a lock.
    public func takeLevels() -> [AudioChannelLevel] { levels.map { $0.take() } }
}

/// Callback owns FIR history. Control readers see only atomics.
final class ChannelMeter {
    private let rms = Atomic<Float>(0), held = Atomic<UInt32>(0)
    private let history = FloatScratch(Planes.quantum + TruePeakKernel.taps)
    private let interpolated = FloatScratch(Planes.quantum)
    private static let coefficients = TruePeakKernel.phases.coefficients.map(Float.init)
    init() { _ = Self.coefficients }
    func reset() { history.clear() }
    func observe(_ samples: UnsafePointer<Float>, _ count: Int) {
        let taps = TruePeakKernel.taps, length = vDSP_Length(count)
        var value: Float = 0
        vDSP_rmsqv(samples, 1, &value, length)
        rms.store(value, ordering: .relaxed)
        vDSP_maxmgv(samples, 1, &value, length)
        (history.pointer + taps - 1).update(from: samples, count: count)
        Self.coefficients.withUnsafeBufferPointer { coefficients in
            for phase in 1...3 {
                vDSP_conv(history.pointer, 1, coefficients.baseAddress! + phase * taps, 1, interpolated.pointer, 1, length, vDSP_Length(taps))
                var peak: Float = 0
                vDSP_maxmgv(interpolated.pointer, 1, &peak, length)
                value = max(value, peak)
            }
        }
        memmove(history.pointer, history.pointer + count, (taps - 1) * MemoryLayout<Float>.stride)
        held.max(value.bitPattern, ordering: .relaxed)
    }
    func take() -> AudioChannelLevel {
        AudioChannelLevel(rms: rms.load(ordering: .relaxed), truePeak: Float(bitPattern: held.exchange(0, ordering: .relaxed)))
    }
}

/// 100 ms energies feed the 400 ms and 3 s windows specified by EBU Tech 3341.
final class LiveLoudness {
    private let momentary = Atomic<Double>(-.infinity), shortTerm = Atomic<Double>(-.infinity)
    private let filter: KWeighting, weights: [Double], blockSize: Int
    private var states: [KWeighting.State], blocks = [Double](repeating: 0, count: 30)
    private var cursor = 0, filled = 0, used = 0, power = 0.0
    init(_ rate: Double, _ channels: Int) {
        filter = KWeighting(rate: max(4000, rate))
        weights = LoudnessMath.weights(channels, custom: nil)
        states = Array(repeating: KWeighting.State(), count: channels)
        blockSize = max(1, Int((rate / 10).rounded()))
    }
    func reset() {
        for c in states.indices { states[c] = KWeighting.State() }
        cursor = 0; filled = 0; used = 0; power = 0
        momentary.store(-.infinity, ordering: .relaxed)
        shortTerm.store(-.infinity, ordering: .relaxed)
    }
    func observe(_ out: UnsafeBufferPointer<UnsafeMutablePointer<Float>>, offset: Int, count: Int) {
        var i = 0
        while i < count {
            let n = min(blockSize - used, count - i)
            for c in 0..<min(out.count, states.count) where weights[c] != 0 {
                var state = states[c], sum = 0.0
                let p = out[c] + offset + i
                for j in 0..<n { sum += state.square(Double(p[j]), filter) }
                states[c] = state
                power += weights[c] * sum
            }
            used += n; i += n
            if used == blockSize {
                blocks[cursor] = power / Double(blockSize)
                filled = min(30, filled + 1)
                if filled >= 4 {
                    var sum = 0.0
                    for j in 0..<4 { sum += blocks[(cursor + 30 - j) % 30] }
                    momentary.store(LoudnessMath.lufs(sum / 4), ordering: .relaxed)
                }
                if filled == 30 { shortTerm.store(LoudnessMath.lufs(blocks.reduce(0, +) / 30), ordering: .relaxed) }
                cursor = (cursor + 1) % 30; used = 0; power = 0
            }
        }
    }
    func read() -> MasterLoudnessLevels {
        MasterLoudnessLevels(momentary: momentary.load(ordering: .relaxed), shortTerm: shortTerm.load(ordering: .relaxed))
    }
}
