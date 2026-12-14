// OWNER: Timeline workstream. Which ticks the time ruler shows at a zoom: timecode-aligned steps in the
// sequence's frame rate, drop-frame aware (SMPTE ST 12-1: 29.97 and 59.94 skip timecode numbers 00 and
// 01 — or 00–03 at 59.94 — at the start of every minute except each tenth).
import CoreGraphics
import Foundation
import KinemaCore

public struct RulerTick: Hashable, Sendable {
    /// The timeline frame the tick is on.
    public var frame: Int
    public var isMajor: Bool
    /// Timecode text for major ticks.
    public var label: String?
}

public enum RulerScale {
    /// Major ticks are at least this far apart, so a full timecode label fits between them.
    public static let minMajorSpacing: CGFloat = 96
    public static let minMinorSpacing: CGFloat = 7

    /// The major step and its subdivision, in timecode frames (`rate.timecodeBase` per second).
    public static func steps(pointsPerSecond: Double, rate: FrameRate) -> (major: Int, minor: Int) {
        let base = max(rate.timecodeBase, 1)
        let pointsPerFrame = pointsPerSecond / Double(base)
        // Steps within a second divide it evenly, so every second boundary is a tick.
        var candidates = [1, 2, 3, 4, 5, 6, 10, 12, 15, 20, 30].filter { $0 < base && base % $0 == 0 }
        candidates += [1, 2, 5, 10, 15, 30].map { $0 * base }
        candidates += [1, 2, 5, 10, 15, 30].map { $0 * base * 60 }
        candidates += [1, 2, 3, 6, 12, 24, 48, 96].map { $0 * base * 3600 }
        candidates = Array(Set(candidates)).sorted()
        let major = candidates.first { CGFloat(Double($0) * pointsPerFrame) >= minMajorSpacing } ?? candidates[candidates.count - 1]
        var minor = major
        for parts in [10, 6, 5, 4, 3, 2] where major % parts == 0 {
            if CGFloat(Double(major / parts) * pointsPerFrame) >= minMinorSpacing { minor = major / parts; break }
        }
        return (major, minor)
    }

    /// Ticks over the frames `frames` (inclusive), major ticks labelled with timecode.
    public static func ticks(frames: ClosedRange<Int>, pointsPerSecond: Double, rate: FrameRate) -> [RulerTick] {
        let (major, minor) = steps(pointsPerSecond: pointsPerSecond, rate: rate)
        let firstNominal = nominal(forFrame: max(frames.lowerBound, 0), rate: rate)
        let lastNominal = nominal(forFrame: max(frames.upperBound, 0), rate: rate)
        var result: [RulerTick] = []
        var n = (firstNominal / minor) * minor
        // Bounded: at most one tick per `minMinorSpacing` points across any sane width.
        var guardCount = 0
        while n <= lastNominal + minor, guardCount < 4096 {
            let frame = frame(forNominal: n, rate: rate)
            if frame >= frames.lowerBound - 1, frame <= frames.upperBound + 1, result.last?.frame != frame {
                let isMajor = n % major == 0
                result.append(RulerTick(frame: frame, isMajor: isMajor,
                                        label: isMajor ? Timecode.string(forFrame: frame, rate: rate) : nil))
            }
            n += minor
            guardCount += 1
        }
        return result
    }

    /// The timecode count (`HH:MM:SS:FF` read as a number of frames at `timecodeBase`) of a frame.
    public static func nominal(forFrame frame: Int, rate: FrameRate) -> Int {
        guard rate.usesDropFrameTimecode, frame > 0 else { return frame }
        let base = rate.timecodeBase
        let dropped = base / 15
        let perMinute = base * 60 - dropped
        let perTenMinutes = perMinute * 10 + dropped
        let tens = frame / perTenMinutes
        let rest = frame % perTenMinutes
        var n = frame + dropped * 9 * tens
        if rest >= dropped { n += dropped * ((rest - dropped) / perMinute) }
        return n
    }

    /// The frame showing the timecode count `nominal`; a count drop-frame skips maps to the first frame
    /// of that minute (the one labelled `…;02`).
    public static func frame(forNominal nominal: Int, rate: FrameRate) -> Int {
        guard rate.usesDropFrameTimecode, nominal > 0 else { return nominal }
        let base = rate.timecodeBase
        let dropped = base / 15
        let minutes = nominal / (base * 60)
        var n = nominal
        let inMinute = nominal % (base * 60)
        if minutes % 10 != 0 && inMinute < dropped { n += dropped - inMinute }
        return n - dropped * (minutes - minutes / 10)
    }
}
