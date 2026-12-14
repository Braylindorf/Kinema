// OWNER: Timeline workstream. The one geometry every part of the timeline panel shares: time ↔ x and
// track ↔ y in the clip area's coordinates (origin top-left, y down, points). A pure value: the Metal
// clip view, the input layer, the ruler, the track headers and the tests all compute from it.
import CoreGraphics
import Foundation
import KinemaCore

/// Where everything sits in the clip area.
///
/// Video tracks stack upward from the divider (V1 just above it, like a pile of layers); audio tracks
/// stack downward from it. Each group scrolls on its own: `videoOffset` pushes the video stack down
/// (revealing higher tracks), `audioOffset` pulls the audio stack up.
public struct TimelineLayout: Hashable, Sendable {
    /// The clip area's size in points.
    public var size: CGSize
    /// Zoom: points per second of timeline time.
    public var pointsPerSecond: Double
    /// The timeline time at x = 0.
    public var start: MediaTime
    /// The divider's top edge.
    public var dividerY: CGFloat
    public var videoOffset: CGFloat
    public var audioOffset: CGFloat
    /// Row heights, index 0 = V1 / A1.
    public var videoHeights: [CGFloat]
    public var audioHeights: [CGFloat]

    public static let dividerHeight = Theme.Timeline.dividerHeight
    /// Zoom limits: a single frame can fill most of a wide window; a whole day fits in a few hundred points.
    public static let minPointsPerSecond = 0.002
    public static func maxPointsPerSecond(for rate: FrameRate) -> Double { 600 * max(rate.fps, 1) }

    public init(size: CGSize, pointsPerSecond: Double, start: MediaTime = .zero, dividerY: CGFloat,
                videoOffset: CGFloat = 0, audioOffset: CGFloat = 0, videoHeights: [CGFloat], audioHeights: [CGFloat]) {
        self.size = size
        self.pointsPerSecond = pointsPerSecond
        self.start = start
        self.dividerY = dividerY
        self.videoOffset = videoOffset
        self.audioOffset = audioOffset
        self.videoHeights = videoHeights
        self.audioHeights = audioHeights
    }

    /// A layout for `timeline` with its own track heights.
    public init(timeline: Timeline, size: CGSize, pointsPerSecond: Double, start: MediaTime = .zero, dividerY: CGFloat,
                videoOffset: CGFloat = 0, audioOffset: CGFloat = 0) {
        self.init(size: size, pointsPerSecond: pointsPerSecond, start: start, dividerY: dividerY,
                  videoOffset: videoOffset, audioOffset: audioOffset,
                  videoHeights: timeline.videoTracks.map { CGFloat($0.height) },
                  audioHeights: timeline.audioTracks.map { CGFloat($0.height) })
    }

    // MARK: Time ↔ x

    /// The x of `time`. Exact for the visible range at any zoom (the offset from `start` is small).
    public func x(for time: MediaTime) -> CGFloat {
        CGFloat(Double(time.ticks - start.ticks) / Double(MediaTime.ticksPerSecond) * pointsPerSecond)
    }

    /// The timeline time at `x` (not snapped to a frame).
    public func time(atX x: CGFloat) -> MediaTime {
        start + MediaTime(ticks: Int64((Double(x) / pointsPerSecond * Double(MediaTime.ticksPerSecond)).rounded()))
    }

    /// The frame boundary nearest `x`.
    public func frameTime(atX x: CGFloat, rate: FrameRate) -> MediaTime { rate.round(time(atX: x)) }

    public func width(of duration: MediaTime) -> CGFloat {
        CGFloat(duration.seconds * pointsPerSecond)
    }

    public func duration(ofWidth width: CGFloat) -> MediaTime {
        MediaTime(ticks: Int64((Double(width) / pointsPerSecond * Double(MediaTime.ticksPerSecond)).rounded()))
    }

    /// The time range the clip area shows.
    public var visibleRange: TimeRange { TimeRange(start: start, end: time(atX: size.width)) }

    /// A copy zoomed to `pointsPerSecond`, keeping the time under `anchorX` where it was.
    public func zoomed(to pointsPerSecond: Double, about anchorX: CGFloat) -> TimelineLayout {
        var result = self
        let anchor = time(atX: anchorX)
        result.pointsPerSecond = pointsPerSecond
        result.start = max(.zero, anchor - result.duration(ofWidth: anchorX))
        return result
    }

    // MARK: Track ↔ y

    public var videoRegion: CGRect { CGRect(x: 0, y: 0, width: size.width, height: max(dividerY, 0)) }
    public var dividerRect: CGRect { CGRect(x: 0, y: dividerY, width: size.width, height: Self.dividerHeight) }
    public var audioRegion: CGRect {
        let top = dividerY + Self.dividerHeight
        return CGRect(x: 0, y: top, width: size.width, height: max(size.height - top, 0))
    }

    public func region(for kind: TrackKind) -> CGRect { kind == .video ? videoRegion : audioRegion }

    public func heights(_ kind: TrackKind) -> [CGFloat] { kind == .video ? videoHeights : audioHeights }

    public func contentHeight(_ kind: TrackKind) -> CGFloat { heights(kind).reduce(0, +) }

    /// How far a group can scroll.
    public func maxOffset(_ kind: TrackKind) -> CGFloat {
        max(contentHeight(kind) - region(for: kind).height, 0)
    }

    /// The row a track occupies (it may lie partly outside its group's region; draw clipped to it).
    public func rowRect(for address: TrackAddress) -> CGRect {
        let heights = heights(address.kind)
        guard heights.indices.contains(address.index) else { return .null }
        let before = heights[..<address.index].reduce(0, +)
        let height = heights[address.index]
        if address.kind == .video {
            let bottom = dividerY + videoOffset - before
            return CGRect(x: 0, y: bottom - height, width: size.width, height: height)
        }
        let top = dividerY + Self.dividerHeight - audioOffset + before
        return CGRect(x: 0, y: top, width: size.width, height: height)
    }

    /// The track whose visible row contains `y`, if any.
    public func address(atY y: CGFloat) -> TrackAddress? {
        for kind in [TrackKind.video, .audio] {
            let region = region(for: kind)
            guard y >= region.minY, y < region.maxY else { continue }
            for index in heights(kind).indices {
                let row = rowRect(for: TrackAddress(kind, index))
                if y >= row.minY && y < row.maxY { return TrackAddress(kind, index) }
            }
        }
        return nil
    }

    /// The track at `y`, or the nearest of `kind` when `y` is past either end of its stack. Nil when the
    /// group has no tracks. `aboveTop` is true when `y` is above the highest video track (a drop there
    /// makes a new track), or below the lowest audio track.
    public func nearestTrack(of kind: TrackKind, atY y: CGFloat) -> (address: TrackAddress, beyond: Bool)? {
        let count = heights(kind).count
        guard count > 0 else { return nil }
        for index in 0..<count {
            let row = rowRect(for: TrackAddress(kind, index))
            if y >= row.minY && y < row.maxY { return (TrackAddress(kind, index), false) }
        }
        if kind == .video {
            if y < rowRect(for: .video(count - 1)).minY { return (.video(count - 1), true) }
            return (.video(0), false)
        }
        if y >= rowRect(for: .audio(count - 1)).maxY { return (.audio(count - 1), true) }
        return (.audio(0), false)
    }

    /// The rectangle a clip body occupies (1 point of lane shows above and below it).
    public func clipRect(start: MediaTime, end: MediaTime, on address: TrackAddress) -> CGRect {
        let row = rowRect(for: address)
        let x0 = x(for: start)
        let x1 = x(for: end)
        return CGRect(x: x0, y: row.minY + 1, width: max(x1 - x0, 0), height: max(row.height - 2, 0))
    }

    /// The tolerance for grabbing an edge of something `width` points wide: the standard distance, but
    /// never more than a quarter of the width, so a short clip still has a body to grab.
    public static func edgeTolerance(forWidth width: CGFloat) -> CGFloat {
        min(Theme.Timeline.edgeTolerance, max(width / 4, 1))
    }

    /// The range of clip indices on `track` that overlap `range` (binary search).
    public static func visibleClipIndices(_ track: Track, in range: TimeRange) -> Range<Int> {
        let clips = track.clips
        var low = 0
        var high = clips.count
        // First clip whose end is after range.start.
        while low < high {
            let mid = (low + high) / 2
            if clips[mid].end <= range.start { low = mid + 1 } else { high = mid }
        }
        let first = low
        high = clips.count
        // First clip that starts at or after range.end.
        while low < high {
            let mid = (low + high) / 2
            if clips[mid].start < range.end { low = mid + 1 } else { high = mid }
        }
        return first..<max(first, low)
    }
}
