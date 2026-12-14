// OWNER: lead (contract)
import Foundation

/// A point in time or a length of time, exact for every frame rate and sample rate Kinema supports.
///
/// Time is counted in ticks: 254,016,000,000 per second. That number divides evenly by 24, 25, 30, 50, 60,
/// their 1000/1001 NTSC variants, and by 44.1, 48, 88.2, 96 and 192 kHz, so a frame boundary or a sample
/// position is always a whole number of ticks and edits never drift. All timeline math is integer math.
public struct MediaTime: Hashable, Comparable, Sendable {
    public static let ticksPerSecond: Int64 = 254_016_000_000

    public var ticks: Int64

    public init(ticks: Int64) { self.ticks = ticks }

    /// The nearest tick to `seconds`. Use for values that come from outside (a file's duration, a typed number);
    /// timeline positions should come from frame or sample counts instead.
    public init(seconds: Double) {
        let value = (seconds * Double(Self.ticksPerSecond)).rounded()
        if !value.isFinite { ticks = 0 }
        else { ticks = Int64(max(min(value, Double(Int64.max / 2)), Double(Int64.min / 2))) }
    }

    /// `value / timescale` seconds (for example a CMTime), rounded to the nearest tick.
    public init(value: Int64, timescale: Int32) {
        guard timescale > 0 else { self.ticks = 0; return }
        self.ticks = MediaTime.mulDiv(value, Self.ticksPerSecond, Int64(timescale), rounding: .toNearestOrAwayFromZero)
    }

    public static let zero = MediaTime(ticks: 0)

    public var seconds: Double { Double(ticks) / Double(Self.ticksPerSecond) }

    public static func < (a: MediaTime, b: MediaTime) -> Bool { a.ticks < b.ticks }
    public static func + (a: MediaTime, b: MediaTime) -> MediaTime { MediaTime(ticks: a.ticks + b.ticks) }
    public static func - (a: MediaTime, b: MediaTime) -> MediaTime { MediaTime(ticks: a.ticks - b.ticks) }
    public static prefix func - (a: MediaTime) -> MediaTime { MediaTime(ticks: -a.ticks) }
    public static func += (a: inout MediaTime, b: MediaTime) { a.ticks += b.ticks }
    public static func -= (a: inout MediaTime, b: MediaTime) { a.ticks -= b.ticks }

    /// This time multiplied by `factor`, rounded to the nearest tick (speed changes).
    public func scaled(by factor: Double) -> MediaTime {
        MediaTime(ticks: Int64((Double(ticks) * factor).rounded()))
    }

    /// The position of this time in samples at `sampleRate`, rounded down.
    public func sampleIndex(at sampleRate: Double) -> Int64 {
        MediaTime.mulDiv(ticks, Int64(sampleRate.rounded()), Self.ticksPerSecond, rounding: .down)
    }

    /// The time of sample `index` at `sampleRate`.
    public init(sample index: Int64, sampleRate: Double) {
        ticks = MediaTime.mulDiv(index, Self.ticksPerSecond, Int64(sampleRate.rounded()), rounding: .down)
    }

    /// `a * b / c` without overflowing 64 bits in the product. `c` must be positive.
    public static func mulDiv(_ a: Int64, _ b: Int64, _ c: Int64, rounding: FloatingPointRoundingRule) -> Int64 {
        precondition(c > 0, "mulDiv divisor must be positive")
        let negative = (a < 0) != (b < 0)
        let product = a.magnitude.multipliedFullWidth(by: b.magnitude)
        let divisor = UInt64(c)
        // The quotient fits for every time Kinema can represent; saturate rather than trap if it doesn't.
        guard product.high < divisor else { return negative ? Int64.min / 2 : Int64.max / 2 }
        let (q, r) = divisor.dividingFullWidth(product)
        var quotient = q
        let hasRemainder = r != 0
        switch rounding {
        case .down: if negative && hasRemainder { quotient += 1 }
        case .up: if !negative && hasRemainder { quotient += 1 }
        case .towardZero: break
        case .awayFromZero: if hasRemainder { quotient += 1 }
        default: if r >= divisor - r { quotient += 1 } // to nearest, ties away from zero
        }
        let clamped = Int64(min(quotient, UInt64(Int64.max / 2)))
        return negative ? -clamped : clamped
    }
}

extension MediaTime: Codable {
    // Saved as a bare integer so project files stay small and readable.
    public init(from decoder: any Decoder) throws {
        ticks = try decoder.singleValueContainer().decode(Int64.self)
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(ticks)
    }
}

extension MediaTime: CustomStringConvertible {
    public var description: String { String(format: "%.4fs", seconds) }
}

/// A half-open span of time: `start ..< start + duration`.
public struct TimeRange: Hashable, Codable, Sendable {
    public var start: MediaTime
    public var duration: MediaTime

    public init(start: MediaTime, duration: MediaTime) {
        self.start = start
        self.duration = duration
    }

    public init(start: MediaTime, end: MediaTime) {
        self.start = start
        self.duration = end - start
    }

    public static let zero = TimeRange(start: .zero, duration: .zero)

    public var end: MediaTime { start + duration }
    public var isEmpty: Bool { duration.ticks <= 0 }

    public func contains(_ time: MediaTime) -> Bool { time >= start && time < end }

    public func overlaps(_ other: TimeRange) -> Bool { start < other.end && other.start < end }

    /// The part both ranges cover, or nil when they don't overlap.
    public func intersection(_ other: TimeRange) -> TimeRange? {
        let s = max(start, other.start)
        let e = min(end, other.end)
        return e > s ? TimeRange(start: s, end: e) : nil
    }

    public func clamp(_ time: MediaTime) -> MediaTime { min(max(time, start), end) }
}

/// A frame rate as an exact fraction, so 23.976 is 24000/1001 and never a rounded decimal.
public struct FrameRate: Hashable, Codable, Sendable {
    public var numerator: Int
    public var denominator: Int

    public init(_ numerator: Int, _ denominator: Int = 1) {
        self.numerator = max(numerator, 1)
        self.denominator = max(denominator, 1)
    }

    public static let fps23_976 = FrameRate(24000, 1001)
    public static let fps24 = FrameRate(24)
    public static let fps25 = FrameRate(25)
    public static let fps29_97 = FrameRate(30000, 1001)
    public static let fps30 = FrameRate(30)
    public static let fps50 = FrameRate(50)
    public static let fps59_94 = FrameRate(60000, 1001)
    public static let fps60 = FrameRate(60)
    public static let common: [FrameRate] = [.fps23_976, .fps24, .fps25, .fps29_97, .fps30, .fps50, .fps59_94, .fps60]

    public var fps: Double { Double(numerator) / Double(denominator) }

    /// The nearest common rate to a measured value (files report rates like 29.97003), or an exact
    /// fraction in thousandths when none is close.
    public init(approximating fps: Double) {
        if let match = Self.common.first(where: { abs($0.fps - fps) < 0.005 }) { self = match; return }
        self.init(Int((max(fps, 1) * 1000).rounded()), 1000)
    }

    /// The length of one frame. Exact for every rate in `common`.
    public var frameDuration: MediaTime { time(ofFrame: 1) }

    /// The start time of frame `index` (frame 0 starts at zero).
    public func time(ofFrame index: Int) -> MediaTime {
        MediaTime(ticks: MediaTime.mulDiv(Int64(index), MediaTime.ticksPerSecond * Int64(denominator),
                                          Int64(numerator), rounding: .down))
    }

    /// The frame that contains `time`.
    public func frameIndex(at time: MediaTime) -> Int {
        // Frame boundaries can fall between ticks for unusual rates; the +1 tick makes the round trip
        // `frameIndex(at: time(ofFrame: n)) == n` hold for those too.
        let exact = MediaTime.mulDiv(time.ticks, Int64(numerator), MediaTime.ticksPerSecond * Int64(denominator), rounding: .down)
        let next = Int(exact) + 1
        return self.time(ofFrame: next) <= time ? next : Int(exact)
    }

    /// `time` moved to the start of the frame that contains it.
    public func floor(_ time: MediaTime) -> MediaTime { self.time(ofFrame: frameIndex(at: time)) }

    /// `time` moved to the nearest frame boundary.
    public func round(_ time: MediaTime) -> MediaTime {
        let lower = floor(time)
        let upper = self.time(ofFrame: frameIndex(at: time) + 1)
        return (time - lower) < (upper - time) ? lower : upper
    }

    /// True for the NTSC rates whose timecode is usually shown drop-frame (29.97, 59.94).
    public var usesDropFrameTimecode: Bool { denominator == 1001 && (numerator == 30000 || numerator == 60000) }

    /// Frames per second of the timecode display (30 for 29.97, 24 for 23.976).
    public var timecodeBase: Int { Int(fps.rounded()) }
}

/// SMPTE timecode text: `HH:MM:SS:FF`, or `HH:MM:SS;FF` for drop-frame.
public enum Timecode {
    public static func string(for time: MediaTime, rate: FrameRate, dropFrame: Bool? = nil) -> String {
        string(forFrame: rate.frameIndex(at: time), rate: rate, dropFrame: dropFrame)
    }

    public static func string(forFrame frameIndex: Int, rate: FrameRate, dropFrame: Bool? = nil) -> String {
        components(forFrame: frameIndex, rate: rate, dropFrame: dropFrame).description
    }

    /// Parses `HH:MM:SS:FF` (also `;` or `.` separators, and shorter forms like `SS:FF` or a bare frame count).
    /// Returns nil when the text isn't a timecode.
    public static func frameIndex(from text: String, rate: FrameRate) -> Int? {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return nil }
        let drop = trimmed.contains(";") && rate.usesDropFrameTimecode
        let parts = trimmed.split(whereSeparator: { ":;.".contains($0) }).map { Int($0) }
        guard !parts.isEmpty, parts.count <= 4, parts.allSatisfy({ $0 != nil && $0! >= 0 }) else { return nil }
        let values = Array(repeating: 0, count: 4 - parts.count) + parts.map { $0! }
        let base = rate.timecodeBase
        let (h, m, s, f) = (values[0], values[1], values[2], values[3])
        var frame = ((h * 60 + m) * 60 + s) * base + f
        if drop {
            let dropped = base / 15
            let totalMinutes = h * 60 + m
            frame -= dropped * (totalMinutes - totalMinutes / 10)
        }
        return frame
    }
}
