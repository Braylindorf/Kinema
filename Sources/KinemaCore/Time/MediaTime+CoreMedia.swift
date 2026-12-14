// OWNER: lead (contract)
import CoreMedia

extension MediaTime {
    /// The timescale Kinema uses for `CMTime`: every supported frame rate's frame boundaries are whole
    /// numbers at 600,000 units per second, and one unit is exactly 423,360 ticks.
    public static let cmTimescale: Int32 = 600_000
    private static let ticksPerCMUnit: Int64 = ticksPerSecond / Int64(cmTimescale)

    /// This time for AVFoundation and VideoToolbox, at `cmTimescale`. Exact for frame boundaries.
    public var cmTime: CMTime {
        CMTime(value: MediaTime.mulDiv(ticks, 1, Self.ticksPerCMUnit, rounding: .toNearestOrAwayFromZero), timescale: Self.cmTimescale)
    }

    /// A `CMTime` as ticks, rounded to the nearest. Invalid and indefinite times become zero.
    public init(_ time: CMTime) {
        guard time.isNumeric, time.timescale > 0 else { self.init(ticks: 0); return }
        self.init(value: time.value, timescale: time.timescale)
    }
}

extension TimeRange {
    public var cmTimeRange: CMTimeRange { CMTimeRange(start: start.cmTime, duration: duration.cmTime) }
}
