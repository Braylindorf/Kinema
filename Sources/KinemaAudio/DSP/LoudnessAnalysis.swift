import Foundation
import KinemaCore

/// Gated integrated loudness in LUFS and four-times oversampled peak in linear amplitude.
public struct AudioLoudness: Sendable {
    public let integratedLUFS: Double
    public let truePeak: Double
    /// Gain to add to the clip's current dB setting. Silence and sub-400 ms ranges have no integrated reading.
    public func gainAdjustment(to targetLUFS: Double) -> Double? {
        guard integratedLUFS.isFinite, targetLUFS.isFinite else { return nil }
        return targetLUFS - integratedLUFS
    }
}

extension AudioEffects {
    /// Offline ITU-R BS.1770 analysis of a source range. Uses L,R,C,LFE,Ls,Rs for six-channel material.
    public static func analyzeLoudness(_ source: any AudioSampleSource, frames: Range<Int64>? = nil,
                                       context: WorkContext = WorkContext()) throws -> AudioLoudness {
        let rate = source.sampleRate, channels = source.channelCount
        guard rate.isFinite, (4000...768_000).contains(rate), channels > 0 else {
            throw KinemaError("The audio format cannot be measured.")
        }
        let first = max(0, frames?.lowerBound ?? 0), end = min(source.frameCount, frames?.upperBound ?? source.frameCount)
        let filter = KWeighting(rate: rate), weights = LoudnessMath.weights(channels, custom: nil)
        var states = Array(repeating: KWeighting.State(), count: channels)
        let probes = (0..<channels).map { _ in TruePeakProbe() }
        let window = Int((rate * 0.4).rounded())
        var ring = Array(repeating: 0.0, count: window), blocks: [Double] = []
        var index = 0, sum = 0.0, peak = 0.0, hop = 4, next = Int64(window)
        let scratch = Planes(channels, capacity: 1024)
        var frame = first
        try context.checkCancelled()
        while frame < end {
            try context.checkCancelled()
            let n = Int(min(Int64(scratch.capacity), end - frame))
            for c in 0..<channels { source.read(channel: c, from: frame, count: n, into: scratch[c]) }
            for i in 0..<n {
                var energy = 0.0
                for c in 0..<channels {
                    let x = Double(scratch[c][i])
                    energy += weights[c] * states[c].square(x, filter)
                    peak = max(peak, abs(x), probes[c].push(x))
                }
                sum += energy - ring[index]; ring[index] = energy
                index += 1
                if index == window { index = 0 }
                if frame - first + Int64(i + 1) == next {
                    blocks.append(max(0, sum) / Double(window))
                    hop += 1
                    next = Int64((Double(hop) * rate / 10).rounded())
                }
            }
            frame += Int64(n)
            context.progress(Double(frame - first) / Double(end - first))
        }
        for probe in probes {
            for _ in 0..<probe.latencyFrames { peak = max(peak, probe.push(0)) }
        }
        return AudioLoudness(integratedLUFS: LoudnessMath.integrated(blocks), truePeak: peak)
    }
}
