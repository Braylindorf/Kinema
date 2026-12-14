// OWNER: lead (contract)
import Foundation

/// Decoded sound the mixer can read at any position: planar 32-bit float, nominally ±1.0.
///
/// KinemaMedia conforms a file's audio to the timeline's sample rate once, into memory-mapped scratch
/// storage, and hands the mixer one of these. KinemaAudio reads it without knowing where it came from.
///
/// `read` is called on the realtime audio thread: it must not allocate, lock, or call into the Swift or
/// Objective-C runtime. Reading mapped memory is fine.
public protocol AudioSampleSource: AnyObject, Sendable {
    var sampleRate: Double { get }
    var channelCount: Int { get }
    var frameCount: Int64 { get }

    /// Copies `count` frames of `channel`, starting at `frame`, into `destination`. Frames outside
    /// `0..<frameCount` and channels that don't exist read as silence.
    func read(channel: Int, from frame: Int64, count: Int, into destination: UnsafeMutablePointer<Float>)
}

/// A column of a drawn waveform: the lowest and highest sample in the span that column covers.
public struct WaveformColumn: Hashable, Sendable {
    public var min: Float
    public var max: Float

    public init(min: Float, max: Float) {
        self.min = min
        self.max = max
    }
}

/// Sound held in memory. For tests, generated tones and short buffers.
public final class MemoryAudioSource: AudioSampleSource, @unchecked Sendable {
    public let sampleRate: Double
    public let channelCount: Int
    public let frameCount: Int64
    // Immutable after init.
    private let channels: [[Float]]

    /// `channels` must all have the same length.
    public init(sampleRate: Double, channels: [[Float]]) {
        self.sampleRate = sampleRate
        self.channels = channels
        channelCount = channels.count
        frameCount = Int64(channels.first?.count ?? 0)
    }

    public func read(channel: Int, from frame: Int64, count: Int, into destination: UnsafeMutablePointer<Float>) {
        guard count > 0 else { return }
        destination.update(repeating: 0, count: count)
        guard channel >= 0, channel < channelCount else { return }
        let first = max(frame, 0)
        let last = min(frame + Int64(count), frameCount)
        guard last > first else { return }
        channels[channel].withUnsafeBufferPointer { buffer in
            (destination + Int(first - frame)).update(from: buffer.baseAddress! + Int(first), count: Int(last - first))
        }
    }
}

public enum Decibels {
    /// Linear gain for a level in dB. Anything at or below −120 dB is silence.
    public static func toLinear(_ dB: Double) -> Double { dB <= -120 ? 0 : pow(10, dB / 20) }
    public static func fromLinear(_ gain: Double) -> Double { gain <= 0.000_001 ? -120 : 20 * log10(gain) }
}
